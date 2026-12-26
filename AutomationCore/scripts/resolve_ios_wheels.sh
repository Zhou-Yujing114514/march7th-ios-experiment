#!/bin/bash
# Resolve the complete iOS runtime wheel set plus Python.xcframework.
#
# Every native dependency is taken from pypi.flet.dev, which publishes
# cp314 ios_13_0_arm64_iphoneos builds of the exact versions Android pins.
# Nothing here is cross-compiled: the previous revision of this script tried to
# resolve against PyPI alone, where none of those projects ship an iPhone
# artifact, so the run died with ResolutionImpossible.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$ROOT/.build/ios-runtime"
TOOLS="$WORK/tools"
DEVICE="$WORK/device"
DIST="$WORK/dist"
CACHE="$WORK/cache"

# The cache survives between runs on purpose: it holds the downloaded CPython
# 3.14 iOS support package, which is the slowest single fetch here. Only the
# per-run outputs are cleared.
rm -rf "$TOOLS" "$DEVICE" "$DIST/wheelhouse" "$DIST/standin" "$DIST/Python.xcframework"
mkdir -p "$DIST/wheelhouse" "$DIST/standin" "$CACHE"

python3 -m venv "$TOOLS"
source "$TOOLS/bin/activate"
python -m pip install --upgrade pip
python -m pip install "xbuild==0.5.1"

# xvenv materialises the CPython 3.14 iOS build and leaves Python.xcframework
# in the shared cache; the packaging step at the bottom copies it into dist.
python -m venv "$DEVICE"
xvenv --platform ios --arch arm64-iphoneos --cache "$CACHE" "$DEVICE"
source "$DEVICE/bin/activate"

export PIP_ONLY_BINARY=":all:"
FLET_INDEX="https://pypi.flet.dev/"
# pip matches ios_13_0 wheels when asked for 13_0/14_0/15_0, but it does not
# synthesise the older tags on its own, so all three are declared explicitly.
IOS_PLATFORMS=(
  --platform ios_15_0_arm64_iphoneos
  --platform ios_14_0_arm64_iphoneos
  --platform ios_13_0_arm64_iphoneos
)

# psutil has no iPhone build and never will: its OSX backend needs libproc,
# /proc and kvm, none of which the iOS sandbox exposes. Build the pure-Python
# stand-in first so the resolver can satisfy the pinned requirement.
# It lives in its own directory so that pip never tries to write its own
# output over a file it is reading through --find-links.
mkdir -p "$DIST/standin"
python "$ROOT/AutomationCore/scripts/ios_wheel_overrides.py" \
  --package psutil \
  --out-dir "$DIST/standin"

# One recursive pass resolves the whole graph against the stand-in wheelhouse.
# flet_libgeos and flet_libyaml arrive automatically as shapely/PyYAML runtime
# dependencies, so no manual system-library step is needed.
python -m pip download "${IOS_PLATFORMS[@]}" \
  --dest "$DIST/wheelhouse" \
  --find-links "$DIST/standin" \
  --index-url "$FLET_INDEX" \
  --extra-index-url "https://pypi.org/simple" \
  -r "$ROOT/AutomationCore/scripts/ios-requirements.txt"

# repack_pure_wheel.py is not used above because every requirement now has a
# real iPhone wheel. It stays in the tree as the fallback for a future
# requirement that only publishes an sdist.

python - "$CACHE" "$DIST" "$ROOT/AutomationCore/scripts/ios-requirements.txt" <<'PY'
import hashlib
import json
import re
import shutil
import sys
from pathlib import Path

cache, dist, requirements_path = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
frameworks = list(cache.rglob("Python.xcframework"))
if not frameworks:
    raise RuntimeError("xvenv completed but Python.xcframework was not found in the local cache")
shutil.copytree(frameworks[0], dist / "Python.xcframework")

# standin/ is a pip --find-links source, so a wheel may legitimately appear in
# both directories; key by filename to keep the manifest free of duplicates.
by_name = {
    path.name: path
    for path in [*(dist / "wheelhouse").glob("*.whl"), *(dist / "standin").glob("*.whl")]
}
wheels = [
    {
        "file": name,
        "sha256": hashlib.sha256(by_name[name].read_bytes()).hexdigest(),
        "standIn": name.startswith("psutil-"),
    }
    for name in sorted(by_name)
]

def normalise(name):
    """PEP 503 project-name normalisation: dots, dashes and runs collapse."""
    return re.sub(r"[-_.]+", "_", name).lower()


required = {
    normalise(line.split("==")[0].strip())
    for line in requirements_path.read_text().splitlines()
    if line.strip() and not line.startswith("#")
}
present = {normalise(w["file"].split("-")[0]) for w in wheels}
missing = sorted(name for name in required if name not in present)
if missing:
    raise RuntimeError(f"wheelhouse is missing requirements: {missing}")

manifest = {
    "schemaVersion": 2,
    "complete": True,
    "python": "3.14.11",
    "platform": "ios_13_0_arm64_iphoneos",
    "wheelIndex": "https://pypi.flet.dev/",
    "requirements": "AutomationCore/scripts/ios-requirements.txt",
    "wheelCount": len(wheels),
    "wheels": wheels,
    "standInWheels": [w["file"] for w in wheels if w["standIn"]],
    "missingNativeRequirements": [],
    "notes": [
        "Versions are aligned with Android/app/requirements.txt at the locked upstream revision.",
        "Native wheels come from pypi.flet.dev (cp314 ios_13_0_arm64_iphoneos); nothing is cross-compiled here.",
        "psutil is a pure-Python stand-in: iOS cannot expose other processes, so only the current PID is visible.",
        "flet_libgeos and flet_libyaml ship as dependencies of shapely and PyYAML and must be embedded in the app bundle.",
        "This artifact is a complete dependency set plus Python.xcframework; the Xcode target links it from Frameworks/Python.xcframework.",
    ],
}
(dist / "manifest.json").write_text(
    json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
)
print(json.dumps({
    "pythonXCFramework": str(frameworks[0]),
    "wheelCount": len(wheels),
    "complete": True,
}))
PY

# The Xcode target references Frameworks/Python.xcframework directly, so the
# resolved framework has to land there. It stays out of git: it is a build
# artifact and far too large to review.
FRAMEWORKS="$ROOT/Frameworks"
rm -rf "$FRAMEWORKS/Python.xcframework"
mkdir -p "$FRAMEWORKS"
cp -R "$DIST/Python.xcframework" "$FRAMEWORKS/Python.xcframework"
echo "Python.xcframework staged at $FRAMEWORKS/Python.xcframework"
