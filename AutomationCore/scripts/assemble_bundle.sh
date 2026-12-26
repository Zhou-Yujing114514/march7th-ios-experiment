#!/bin/bash
# Assembles the app bundle for the embedded CPython interpreter.
#
# This used to live inline in project.pbxproj. A build phase string in an
# OpenStep plist has to escape every quote and backslash, and a shell escape
# such as \( reached Xcode as a literal backslash-paren, which its project
# reader rejects: the project then reports itself as damaged. Keeping the
# script in a real file means it can be shellchecked, diffed and edited
# without touching the project file at all.
# Assembles everything the embedded interpreter needs at runtime into the app
# bundle: the pinned official core, the iOS shim, the gameplay assets the core
# actually reads, and the unpacked wheelhouse.
CORE="${SRCROOT}/AutomationCore/upstream"
DEST="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/March7thCore"

if [ ! -d "${CORE}/module" ]; then
  echo "error: 官方核心未初始化，请先执行 git submodule update --init --recursive AutomationCore/upstream" >&2
  exit 1
fi

# The slice directories inside Python.xcframework are an implementation detail
# of the BeeWare support package and move between releases, so the compiler is
# pointed at a stable copy this phase publishes instead of at a guessed path.
want="device"
if [ "${PLATFORM_NAME:-iphoneos}" = "iphonesimulator" ]; then want="simulator"; fi
slice=""
for candidate in "${SRCROOT}"/Frameworks/Python.xcframework/*/Python.framework/Headers/Python.h; do
  [ -f "$candidate" ] || continue
  case "$candidate" in
    *simulator*) [ "$want" = "simulator" ] || continue ;;
    *) [ "$want" = "device" ] || continue ;;
  esac
  slice="$(cd "$(dirname "$candidate")/../.." && pwd)"
  break
done
if [ -z "$slice" ]; then
  echo "error: Frameworks/Python.xcframework 缺少 ${want} 切片，请先运行 AutomationCore/scripts/resolve_ios_wheels.sh" >&2
  find "${SRCROOT}/Frameworks/Python.xcframework" -maxdepth 3 >&2 2>/dev/null || true
  exit 1
fi
rm -rf "${DERIVED_FILE_DIR}/PythonHeaders" "${DERIVED_FILE_DIR}/PythonSlice"
mkdir -p "${DERIVED_FILE_DIR}/PythonHeaders"
cp -R "${slice}/Python.framework/Headers/." "${DERIVED_FILE_DIR}/PythonHeaders/"
ln -s "${slice}" "${DERIVED_FILE_DIR}/PythonSlice"
echo "python slice: $(basename "$slice")"

rm -rf "${DEST}"
mkdir -p "${DEST}/Android/app/src/main/python" "${DEST}/ios" "${DEST}/assets" "${DEST}/site-packages"

for name in module tasks utils 3rdparty; do
  if [ -d "${CORE}/${name}" ]; then
    cp -R "${CORE}/${name}" "${DEST}/${name}"
  fi
done
cp "${CORE}/Android/app/src/main/python/android_task.py" "${DEST}/Android/app/src/main/python/android_task.py"
cp "${SRCROOT}/AutomationCore/ios/ios_task.py" "${DEST}/ios/ios_task.py"

# Copy every asset tree the core can read at runtime and skip only the ones that
# are desktop-only, so a resource added upstream is not silently dropped by a
# hard-coded list. binary/ ships adb and platform-tools, docs/ and docsify/ are
# documentation, app/ is the desktop front end: together they would add tens of
# megabytes to the IPA for nothing.
for src in "${CORE}/assets"/*; do
  [ -d "$src" ] || continue
  case "$(basename "$src")" in
    binary|docs|docsify|app) continue ;;
  esac
  cp -R "$src" "${DEST}/assets/"
done

WHEELS="${SRCROOT}/.build/ios-runtime/dist"
if compgen -G "${WHEELS}/wheelhouse/*.whl" > /dev/null 2>&1; then
  for whl in "${WHEELS}"/wheelhouse/*.whl "${WHEELS}"/standin/*.whl; do
    [ -f "${whl}" ] || continue
    unzip -q -o "${whl}" -d "${DEST}/site-packages"
  done
  # Some wheels keep their payload under <name>.data/{purelib,platlib}; those
  # files have to land at the site-packages root to be importable.
  for data in "${DEST}"/site-packages/*.data; do
    [ -d "${data}" ] || continue
    for kind in purelib platlib; do
      if [ -d "${data}/${kind}" ]; then
        cp -R "${data}/${kind}/." "${DEST}/site-packages/"
      fi
    done
    rm -rf "${data}"
  done
  echo "site-packages: $(find "${DEST}/site-packages" -maxdepth 1 -mindepth 1 | wc -l | tr -d ' ') entries"
else
  echo "warning: 未找到 wheelhouse（先运行 AutomationCore/scripts/resolve_ios_wheels.sh），App 会以「运行库未打包」状态启动" >&2
fi

# iOS refuses to load a Mach-O that carries no signature, and Xcode only signs
# the main binary, embedded frameworks and CodeSignOnCopy outputs. The wheel
# extensions under site-packages are none of those, so they are signed here
# whenever a real identity is in play. Unsigned CI builds skip this entirely.
if [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ] && [ "${CODE_SIGNING_ALLOWED:-YES}" != "NO" ]; then
  signed=0
  while IFS= read -r -d '' binary; do
    if ! /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY}" "$binary" > /dev/null 2>&1; then
      echo "error: 无法签名 ${binary}" >&2
      exit 1
    fi
    signed=$((signed + 1))
  done < <(find "${DEST}/site-packages" -type f \( -name "*.so" -o -name "*.dylib" \) -print0)
  echo "signed ${signed} wheel extensions"
fi
