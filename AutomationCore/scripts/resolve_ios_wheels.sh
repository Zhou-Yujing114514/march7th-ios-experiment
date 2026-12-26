#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$ROOT/.build/ios-runtime"
TOOLS="$WORK/tools"
DEVICE="$WORK/device"
DIST="$WORK/dist"
CACHE="$WORK/cache"
rm -rf "$WORK"
mkdir -p "$DIST/wheelhouse" "$CACHE"

python3 -m venv "$TOOLS"
source "$TOOLS/bin/activate"
python -m pip install --upgrade pip
python -m pip install "xbuild==0.5.1"
python -m venv "$DEVICE"
xvenv --platform ios --arch arm64-iphoneos --cache "$CACHE" "$DEVICE"
source "$DEVICE/bin/activate"
export PIP_EXTRA_INDEX_URL="https://pypi.anaconda.org/beeware/simple"
export PIP_ONLY_BINARY=":all:"
IOS_PLATFORMS=(
  --platform ios_15_0_arm64_iphoneos
  --platform ios_14_0_arm64_iphoneos
  --platform ios_13_0_arm64_iphoneos
)

# These versions have been checked against CPython 3.14 arm64_iphoneos wheels.
python -m pip download "${IOS_PLATFORMS[@]}" --dest "$DIST/wheelhouse" --no-deps \
  "numpy==2.5.2.post1" \
  "Pillow==12.3.0" \
  "ncnn==1.0.20261020"

# Pure-Python wheels. Native-only requirements are deliberately not resolved
# through desktop wheels and are listed as missing in the generated manifest.
python -m pip download "${IOS_PLATFORMS[@]}" --dest "$DIST/wheelhouse" --no-deps \
  "rapidocr==3.8.1" \
  "ruamel.yaml==0.19.1" \
  "requests==2.34.2" \
  "six>=1.15.0" \
  "tqdm" \
  "omegaconf!=2.2.1" \
  "colorlog"
python -m pip download "${IOS_PLATFORMS[@]}" --dest "$DIST/wheelhouse" \
  "requests==2.34.2" \
  "tqdm" \
  "omegaconf!=2.2.1" \
  "colorlog"

python - "$CACHE" "$DIST" <<'PY'
import hashlib
import json
from pathlib import Path
import shutil
import sys

cache, dist = map(Path, sys.argv[1:])
frameworks = list(cache.rglob("Python.xcframework"))
if not frameworks:
    raise RuntimeError("xvenv completed but Python.xcframework was not found in the local cache")
shutil.copytree(frameworks[0], dist / "Python.xcframework")
wheels = []
for path in sorted((dist / "wheelhouse").glob("*.whl")):
    wheels.append({"file": path.name, "sha256": hashlib.sha256(path.read_bytes()).hexdigest()})
manifest = {
    "schemaVersion": 1,
    "complete": False,
    "python": "3.14.11",
    "platform": "ios_14_0_arm64_iphoneos",
    "wheelIndex": "https://pypi.anaconda.org/beeware/simple",
    "wheels": wheels,
    "missingNativeRequirements": [
        "opencv-python-headless>=4.5.1.48",
        "pyclipper>=1.2.0",
        "Shapely>=1.7.1,!=2.0.4",
        "PyYAML (native accelerator; pure-Python fallback not yet packaged)",
        "psutil==7.2.2",
    ],
    "backend": "NCNN; ONNXRuntime is not required by this backend",
    "notes": [
        "NumPy uses the BeeWare iOS build 2.5.2.post1; Android pins 2.4.6.",
        "This artifact is a dependency-resolution milestone, not an embeddable complete runtime.",
    ],
}
(dist / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
print(json.dumps({"pythonXCFramework": str(frameworks[0]), "wheelCount": len(wheels), "complete": False}))
PY
