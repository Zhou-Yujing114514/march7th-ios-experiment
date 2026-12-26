#!/bin/bash
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <package> <version>" >&2
  exit 2
fi
PACKAGE="$1"
VERSION="$2"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$ROOT/.build/ios-binary-$PACKAGE"
TOOLS="$ROOT/.build/ios-wheel-tools"
DIST="$WORK/dist"
rm -rf "$WORK"
mkdir -p "$WORK/sources" "$DIST"
if [ ! -x "$TOOLS/bin/python" ]; then
  python3 -m venv "$TOOLS"
  "$TOOLS/bin/python" -m pip install --upgrade pip
  "$TOOLS/bin/python" -m pip install "cibuildwheel==4.4.0"
fi
"$TOOLS/bin/python" -m pip download --no-deps --no-binary=:all: \
  --dest "$WORK/sources" "$PACKAGE==$VERSION"
SOURCE="$("$TOOLS/bin/python" - "$WORK" "$PACKAGE" <<'PY'
from pathlib import Path
import sys
import tarfile
work = Path(sys.argv[1])
package = sys.argv[2]
archives = list((work / "sources").glob("*.tar.gz"))
if len(archives) != 1:
    raise RuntimeError(f"Expected one source archive for {package}, got {archives}")
with tarfile.open(archives[0]) as archive:
    archive.extractall(work / "source", filter="data")
children = [p for p in (work / "source").iterdir() if p.is_dir()]
if len(children) != 1:
    raise RuntimeError(f"Expected one source directory, got {children}")
print(children[0])
PY
)"
export CIBW_PLATFORM=ios
export CIBW_ARCHS=arm64_iphoneos
export CIBW_BUILD='cp314-*'
export CIBW_BUILD_VERBOSITY=1
export CIBW_TEST_COMMAND=''
export CIBW_XBUILD_TOOLS_IOS=''
export IPHONEOS_DEPLOYMENT_TARGET=15.0
export PIP_EXTRA_INDEX_URL='https://pypi.anaconda.org/beeware/simple'
"$TOOLS/bin/python" -m cibuildwheel --platform ios --archs arm64_iphoneos \
  --output-dir "$DIST" "$SOURCE"
"$TOOLS/bin/python" - "$DIST" "$PACKAGE" "$VERSION" <<'PY'
import hashlib
import json
from pathlib import Path
import sys
dist = Path(sys.argv[1])
wheels = []
for path in sorted(dist.glob("*.whl")):
    wheels.append({"file": path.name, "sha256": hashlib.sha256(path.read_bytes()).hexdigest()})
if not wheels:
    raise RuntimeError("cibuildwheel returned without producing an iPhone wheel")
manifest = {"package": sys.argv[2], "version": sys.argv[3], "python": "3.14", "wheels": wheels}
(dist / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
print(json.dumps(manifest))
PY
