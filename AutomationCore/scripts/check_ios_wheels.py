#!/usr/bin/env python3
"""Verify every pinned iOS requirement still has an installable iPhone wheel.

The iOS runtime depends on ``pypi.flet.dev``, a third-party index. If a pinned
version is withdrawn there, ``resolve_ios_wheels.sh`` fails at build time with
an opaque ``ResolutionImpossible``; this guard turns that into a named
requirement before the build ever starts.

Pure-Python requirements are not checked: they always resolve from PyPI as
``py3-none-any``. Only projects that must ship a compiled extension are
inspected, plus psutil, which is expected to come from the local stand-in.

Usage:
    python check_ios_wheels.py [--requirements PATH]
Exit code 0 means every requirement is satisfiable, 1 means something is not.
"""

from __future__ import annotations

import argparse
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path

FLET_INDEX = "https://pypi.flet.dev/"

#: Requirements whose wheel must contain a CPython 3.14 iOS extension.
NATIVE_REQUIREMENTS = {
    "numpy",
    "opencv-python",
    "pillow",
    "pyclipper",
    "shapely",
    "pyyaml",
    "onnxruntime",
    "ncnn",
}

#: Requirements served by ios_wheel_overrides.py instead of the index.
STAND_IN_REQUIREMENTS = {"psutil"}

#: Wheel platform tag produced for iPhone device builds.
IOS_TAG = re.compile(r"cp314-cp314-ios_\d+_\d+_arm64_iphoneos\.whl$", re.IGNORECASE)


def normalise(name: str) -> str:
    """PEP 503 normalisation."""
    return re.sub(r"[-_.]+", "-", name).lower()


def parse_requirements(path: Path) -> list[tuple[str, str]]:
    pinned: list[tuple[str, str]] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line or "==" not in line:
            continue
        name, version = line.split("==", 1)
        pinned.append((name.strip(), version.strip()))
    return pinned


def fetch_index(name: str) -> str:
    # The index serves PEP 503 normalised paths, so ``Pillow`` must be requested
    # as ``pillow``; anything else returns 404.
    url = f"{FLET_INDEX}{normalise(name)}/"
    request = urllib.request.Request(url, headers={"User-Agent": "m7a-ios-guard/1"})
    with urllib.request.urlopen(request, timeout=30) as response:
        return response.read().decode("utf-8", "replace")


def has_iphone_wheel(name: str, version: str) -> tuple[bool, str]:
    try:
        page = fetch_index(name)
    except urllib.error.HTTPError as error:
        return False, f"index page for {name} returned HTTP {error.code}"
    except urllib.error.URLError as error:
        return False, f"index page for {name} unreachable: {error.reason}"

    files = re.findall(r"[A-Za-z0-9_.+\-]+\.whl", page)
    prefix = normalise(name).replace("-", "_") + "-" + version + "-"
    for filename in files:
        if not filename.lower().startswith(prefix.lower()):
            continue
        if IOS_TAG.search(filename):
            return True, filename
    available = sorted({f.split("-")[1] for f in files if IOS_TAG.search(f)})
    if available:
        return False, f"no iPhone wheel for {version}; index has {', '.join(available)}"
    return False, f"index publishes no iPhone wheel for {name} at all"


def main(argv: list[str] | None = None) -> int:
    root = Path(__file__).resolve().parents[2]
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--requirements",
        type=Path,
        default=root / "AutomationCore/scripts/ios-requirements.txt",
    )
    args = parser.parse_args(argv)

    pinned = parse_requirements(args.requirements)
    if not pinned:
        print(f"error: {args.requirements} pins no requirements", file=sys.stderr)
        return 1

    failures: list[str] = []
    print(f"{'requirement':28} {'source':10} result")
    print("-" * 78)
    for name, version in pinned:
        key = normalise(name)
        if key in STAND_IN_REQUIREMENTS:
            print(f"{name + '==' + version:28} {'stand-in':10} ok (ios_wheel_overrides.py)")
            continue
        if key not in NATIVE_REQUIREMENTS:
            print(f"{name + '==' + version:28} {'pure-python':10} ok (skipped)")
            continue
        ok, detail = has_iphone_wheel(name, version)
        if ok:
            print(f"{name + '==' + version:28} {'flet':10} ok {detail}")
        else:
            print(f"{name + '==' + version:28} {'flet':10} FAIL {detail}")
            failures.append(f"{name}=={version}: {detail}")

    if failures:
        print("\nUnresolvable iOS requirements:", file=sys.stderr)
        for failure in failures:
            print(f"  - {failure}", file=sys.stderr)
        print(
            "\nPin a version the index publishes, or add a builder to "
            "AutomationCore/scripts/ios_wheel_overrides.py.",
            file=sys.stderr,
        )
        return 1
    print(f"\nall {len(pinned)} requirements are satisfiable for iOS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
