#!/usr/bin/env bash
set -euo pipefail
if [[ "$(uname -s)" != Darwin ]]; then
  echo 'This desktop prototype currently targets macOS only.' >&2
  exit 1
fi
root="$(cd "$(dirname "$0")/.." && pwd)"
export VJSX_DIR="${VJSX_DIR:-$root/.deps/vjsx}"
bash "$root/scripts/ensure-vjsx.sh" >/dev/null
version="$(python3 "$root/desktop/workbench_version.py" --field version)"
bundle_version="$(python3 "$root/desktop/workbench_version.py" --field bundle_version)"
archive_name="vhttpd-workbench-macos-arm64-$version.zip"
target_app="$root/desktop/bin/vhttpd-workbench.app"
release_date="$(python3 "$root/desktop/workbench_version.py" --field release_date)"
mkdir -p "$root/desktop/bin"
build_dir="$(mktemp -d "$root/desktop/bin/.build.XXXXXX")"
trap 'rm -rf "$build_dir"' EXIT
bash "$root/desktop/prepare-ui.sh" "$build_dir/modules/ui" >/dev/null
python3 "$root/desktop/macos_dependencies.py"
export MACOSX_DEPLOYMENT_TARGET=15.0
export VHTTPD_MACOS_DEPS="$root/.deps/macos-sequoia"
export PKG_CONFIG_LIBDIR="$VHTTPD_MACOS_DEPS/opt/mysql-client/lib/pkgconfig:$VHTTPD_MACOS_DEPS/opt/libpq/lib/pkgconfig:$VHTTPD_MACOS_DEPS/opt/openssl@4/lib/pkgconfig"
export PKG_CONFIG_PATH="$PKG_CONFIG_LIBDIR"
# Only the pre-package GC probe needs the bottles' unrelocated libraries.
# Packaging rewrites their install names, then checks the archive in isolation.
export VHTTPD_GC_PROBE_LIBRARY_PATH="$(python3 -c 'import os,pathlib; print(":".join(str(p) for p in pathlib.Path(os.environ["VHTTPD_MACOS_DEPS"]).glob("opt/*/lib")))')"
cat > "$build_dir/clang-compatible" <<EOF
#!/bin/sh
exec python3 "$root/desktop/macos_dependencies.py" --cc "\$@"
EOF
chmod +x "$build_dir/clang-compatible"
# A debug V executable may reload $embed_file from the developer checkout.
# Build both deliverable executables with -prod, using isolated staging paths.
if [[ -n "${VHTTPD_PACKAGE_RUNTIME:-}" ]]; then
  if [[ ! -x "$VHTTPD_PACKAGE_RUNTIME" ]]; then
    echo '指定的交付运行程序不可执行。' >&2
    exit 1
  fi
else
  cp "$root/v.mod" "$build_dir/v.mod"
  make -C "$root" prod BUILD_STAGE_ROOT="$build_dir/src" \
    BUILD_STAGE_DIR="$build_dir/src" VHTTPD_BIN="$build_dir/vhttpd" \
    V_CC="$build_dir/clang-compatible" VPHP_V_GC=boehm \
    V_FLAGS="-w -d use_openssl -d use_bundled_libgc -enable-globals"
  export VHTTPD_PACKAGE_RUNTIME="$build_dir/vhttpd"
fi
python3 "$root/scripts/ci/verify_gc_runtime.py" "$VHTTPD_PACKAGE_RUNTIME"
app="$build_dir/vhttpd-workbench.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$root/desktop/assets/vhttpd-macos.icns" "$app/Contents/Resources/vhttpd-macos.icns"
cp "$root/desktop/assets/vhttpd-mark.png" "$app/Contents/Resources/vhttpd-mark.png"
cp "$root/desktop/assets/vhttpd-logo.png" "$app/Contents/Resources/vhttpd-logo.png"
cp "$root/desktop/assets/vhttpd-logo-light.png" "$app/Contents/Resources/vhttpd-logo-light.png"
# The Relay probe imports the current relay protocol module and its vjsx types.
# Compile that dependency using the same pinned QuickJS source as the runtime.
if [[ -z "${VJS_QUICKJS_PATH:-}" ]]; then
  vjsx_source="${VJSX_DIR:-$HOME/.vmodules/vjsx}"
  export VJS_QUICKJS_PATH="$(VJS_QUICKJS_WORK_ROOT="$root" "$vjsx_source/scripts/ensure-quickjs.sh")"
fi
build_workbench() {
  local executable="$1"
  shift
  v -prod -nocache -gc boehm -cc "$build_dir/clang-compatible" -d build_quickjs \
    -d "vhttpd_desktop_version=$version" -d "vhttpd_desktop_release_date=$release_date" \
    -d use_bundled_libgc -w -enable-globals \
    -path "$root/desktop|$root/src|$build_dir/modules|$(dirname "$VJSX_DIR")|$root/.deps|@vlib|@vmodules" \
    "$@" -o "$executable" "$root/desktop"
}
build_workbench "$build_dir/vhttpd-workbench"
if [[ -n "${VHTTPD_LOG_REGRESSION_OUTPUT:-}" ]]; then
  build_workbench "$app/Contents/MacOS/vhttpd-workbench" -d workbench_log_regression
  DYLD_LIBRARY_PATH="$VHTTPD_GC_PROBE_LIBRARY_PATH" \
    python3 "$root/desktop/ci/verify_log_resources.py" "$app/Contents/MacOS/vhttpd-workbench" "$VHTTPD_LOG_REGRESSION_OUTPUT"
fi
unset VHTTPD_GC_PROBE_LIBRARY_PATH
# Replace the directory entry atomically; never truncate the executable that
# a running workbench has mapped into memory.
mv -f "$build_dir/vhttpd-workbench" "$app/Contents/MacOS/vhttpd-workbench"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>vhttpd-workbench</string>
<key>CFBundleIdentifier</key><string>io.vhttpd.workbench.prototype</string>
<key>CFBundleName</key><string>vhttpd workbench</string>
<key>CFBundleDisplayName</key><string>vhttpd workbench</string>
<key>CFBundleIconFile</key><string>vhttpd-macos.icns</string>
<key>CFBundleShortVersionString</key><string>$bundle_version</string>
<key>CFBundleVersion</key><string>$bundle_version</string>
<key>VHTTPDReleaseVersion</key><string>$version</string>
<key>VHTTPDReleaseDate</key><string>$release_date</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
python3 "$root/desktop/package_macos.py" "$root" "$app"
archive="$build_dir/$archive_name"
python3 "$root/desktop/package_macos.py" --archive "$app" "$archive"
# Validate the archive before replacing the previous deliverables.
python3 "$root/desktop/verify_macos_release.py" "$archive"
# Never overwrite a running executable in place. Retain the previous bundle
# until the complete replacement is assembled and signed.
if [[ -d "$target_app" ]]; then mv "$target_app" "$build_dir/previous.app"; fi
if ! mv "$app" "$target_app"; then
  if [[ -d "$build_dir/previous.app" ]]; then mv "$build_dir/previous.app" "$target_app"; fi
  exit 1
fi
mv -f "$archive" "$root/desktop/bin/$archive_name"
echo "$target_app"
