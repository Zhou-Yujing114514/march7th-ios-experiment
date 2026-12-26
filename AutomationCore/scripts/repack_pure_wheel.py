#!/usr/bin/env python3
"""Repack a pure-Python wheel from a source distribution for CPython-on-iOS.

Why this exists
---------------
CPython 3.14 on iOS has no wheel for PyYAML's C accelerator, and the iOS
dependency resolver only accepts wheels (``PIP_ONLY_BINARY=:all:``). PyYAML's
pure-Python implementation is complete, so the sdist is enough: this script
takes the sdist and re-emits its ``yaml`` package as a ``py3-none-any`` wheel.

Consequences for callers
------------------------
``yaml.__with_libyaml__`` is ``False`` and ``yaml.CLoader`` / ``yaml.CSafeLoader``
do not exist. Everything must go through ``SafeLoader`` / ``safe_load``.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from pathlib import Path

WHEEL_TEMPLATE = """Wheel-Version: 1.0
Generator: repack_pure_wheel.py (March7thAssistant iOS)
Root-Is-Purelib: true
Tag: py3-none-any
"""


def run_pip(args: list[str], python: str, allow_binary: bool) -> None:
    env = dict(os.environ)
    if allow_binary:
        env.pop("PIP_ONLY_BINARY", None)
        env.pop("PIP_NO_BINARY", None)
    cmd = [python, "-m", "pip", *args]
    print("+", " ".join(cmd), file=sys.stderr)
    subprocess.run(cmd, check=True, env=env)


def download_sdist(package: str, version: str | None, dest: Path, python: str) -> Path:
    dest.mkdir(parents=True, exist_ok=True)
    spec = f"{package}=={version}" if version else package
    run_pip(
        ["download", "--no-deps", "--no-binary", ":all:", "--dest", str(dest), spec],
        python,
        allow_binary=True,
    )
    archives = sorted(dest.glob("*.tar.gz")) + sorted(dest.glob("*.zip"))
    if not archives:
        raise RuntimeError(f"pip download produced no source archive for {spec}")
    return archives[-1]


def extract(archive: Path, dest: Path) -> Path:
    dest.mkdir(parents=True, exist_ok=True)
    if archive.suffixes[-2:] == [".tar", ".gz"]:
        with tarfile.open(archive) as tar:
            tar.extractall(dest, filter="data")
    elif archive.suffix == ".zip":
        with zipfile.ZipFile(archive) as zf:
            zf.extractall(dest)
    else:
        raise RuntimeError(f"unsupported source archive: {archive}")
    roots = [p for p in dest.iterdir() if p.is_dir()]
    if len(roots) != 1:
        raise RuntimeError(f"expected one source root in {archive}, got {roots}")
    return roots[0]


def find_package_dir(root: Path, package_dir: str) -> Path:
    """Locate the importable package directory inside an extracted sdist."""
    candidates = [
        root / package_dir,
        root / "lib" / package_dir,
        root / "lib3" / package_dir,
        root / "src" / package_dir,
    ]
    for candidate in candidates:
        if candidate.is_dir() and (candidate / "__init__.py").is_file():
            return candidate

    # Distribution name and import name often differ (PyYAML -> yaml,
    # ruamel.yaml -> ruamel). Fall back to the unique package directory that
    # the sdist actually ships.
    discovered: list[Path] = []
    for base in (root, root / "lib", root / "lib3", root / "src"):
        if not base.is_dir():
            continue
        for child in sorted(base.iterdir()):
            if child.is_dir() and (child / "__init__.py").is_file():
                # Leading-underscore directories are conventionally C-extension
                # shims (PyYAML ships lib/_yaml next to lib/yaml); the wheel
                # must carry the pure-Python package, not the accelerator stub.
                if child.name.startswith("_"):
                    continue
                if child.name not in {"tests", "test", "docs", "examples"}:
                    discovered.append(child)
    if len(discovered) == 1:
        print(f"note: using discovered package directory {discovered[0]}", file=sys.stderr)
        return discovered[0]
    raise RuntimeError(
        f"could not locate package directory {package_dir!r} under {root}; "
        f"looked at: {[str(c) for c in candidates]}, discovered: {[str(c) for c in discovered]}"
    )


def read_metadata(root: Path, package: str, version: str | None) -> tuple[str, str, str]:
    """Return (name, version, metadata_body) from PKG-INFO when available."""
    for name in ("PKG-INFO", "METADATA"):
        candidate = root / name
        if not candidate.is_file():
            continue
        text = candidate.read_text(encoding="utf-8", errors="replace")
        headers = {}
        body_lines: list[str] = []
        in_body = False
        for line in text.splitlines():
            if in_body:
                body_lines.append(line)
                continue
            if not line.strip():
                in_body = True
                continue
            match = re.match(r"^([A-Za-z0-9-]+):\s*(.*)$", line)
            if match:
                headers[match.group(1).lower()] = match.group(2).strip()
        resolved_name = headers.get("name", package)
        resolved_version = headers.get("version") or version
        if not resolved_version:
            raise RuntimeError("sdist metadata carries no version and none was given")
        kept = []
        for key in ("summary", "home-page", "author", "author-email", "license",
                    "requires-python", "classifier", "project-url", "description-content-type"):
            if key in headers:
                canonical = "-".join(part.capitalize() for part in key.split("-"))
                kept.append(f"{canonical}: {headers[key]}")
        body = "\n".join(kept)
        if body_lines:
            body += "\n\n" + "\n".join(body_lines).strip() + "\n"
        return resolved_name, resolved_version, body
    if not version:
        raise RuntimeError(f"{package}: no PKG-INFO in sdist and no --version given")
    return package, version, ""


def build_metadata(name: str, version: str, extra: str) -> str:
    header = f"Metadata-Version: 2.1\nName: {name}\nVersion: {version}\n"
    if not extra.strip():
        return header
    return header + extra.rstrip() + "\n"


def record_entry(arcname: str, data: bytes) -> str:
    digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode()
    return f"{arcname},sha256={digest},{len(data)}"


def write_wheel(package_dir: Path, out_dir: Path, name: str, version: str,
                metadata: str, exclude_suffixes: tuple[str, ...]) -> Path:
    dist = f"{name.replace('-', '_')}-{version}"
    dist_info = f"{dist}.dist-info"
    out_dir.mkdir(parents=True, exist_ok=True)
    wheel_path = out_dir / f"{dist}-py3-none-any.whl"
    record: list[str] = []

    with zipfile.ZipFile(wheel_path, "w", zipfile.ZIP_DEFLATED) as zf:
        for path in sorted(package_dir.rglob("*")):
            if path.is_dir():
                continue
            if path.suffix in exclude_suffixes:
                continue
            arcname = str(Path(package_dir.name) / path.relative_to(package_dir))
            data = path.read_bytes()
            zf.writestr(arcname, data)
            record.append(record_entry(arcname, data))

        for filename, content in (
            ("METADATA", metadata),
            ("WHEEL", WHEEL_TEMPLATE),
        ):
            arcname = f"{dist_info}/{filename}"
            data = content.encode("utf-8")
            zf.writestr(arcname, data)
            record.append(record_entry(arcname, data))

        record_name = f"{dist_info}/RECORD"
        record.append(f"{record_name},,")
        zf.writestr(record_name, "\n".join(record) + "\n")

    return wheel_path


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--package", required=True,
                        help="distribution name, e.g. PyYAML")
    parser.add_argument("--version", default=None,
                        help="exact version; omit to take whatever pip resolves")
    parser.add_argument("--package-dir", default=None,
                        help="importable directory name inside the sdist "
                             "(default: lowercased package name)")
    parser.add_argument("--out-dir", required=True,
                        help="directory the finished wheel is written to")
    parser.add_argument("--python", default=sys.executable,
                        help="interpreter used to drive pip download")
    parser.add_argument("--exclude-suffix", action="append", default=None,
                        help="drop files with this suffix (repeatable)")
    args = parser.parse_args()

    package_dir = args.package_dir or args.package.lower()
    exclude = tuple(args.exclude_suffix) if args.exclude_suffix else (".c", ".h", ".pyx", ".pxd")
    out_dir = Path(args.out_dir).resolve()

    with tempfile.TemporaryDirectory(prefix="repack-pure-") as tmp:
        tmp_path = Path(tmp)
        archive = download_sdist(args.package, args.version, tmp_path / "download", args.python)
        root = extract(archive, tmp_path / "src")
        package_path = find_package_dir(root, package_dir)
        name, version, extra = read_metadata(root, args.package, args.version)
        metadata = build_metadata(name, version, extra)
        wheel = write_wheel(package_path, out_dir, name, version, metadata, exclude)

    size = wheel.stat().st_size
    digest = hashlib.sha256(wheel.read_bytes()).hexdigest()
    print(f"{wheel.name} {size} bytes sha256={digest}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
