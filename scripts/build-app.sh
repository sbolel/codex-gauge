#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version="${RELEASE_VERSION:-$(cat VERSION)}"
# Only stable SemVer is supported by the macOS bundle/release workflow.
if [[ ! "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    echo "Invalid stable release version; expected MAJOR.MINOR.PATCH" >&2
    exit 1
fi
# SwiftPM versions with the new debug-info option can avoid an unnecessary dSYM.
# Older toolchains (including some hosted macOS runners) build with their defaults.
build_args=(--disable-sandbox -c release)
if swift build --help 2>/dev/null | grep -- '-debug-info-format' >/dev/null; then
    build_args+=(-debug-info-format none)
fi
swift build "${build_args[@]}"
bin="$(swift build --disable-sandbox -c release --show-bin-path)/CodexQuota"
bundle="$PWD/.build/Codex Gauge.app"
mode="${1:-}"
archive="app.zip"
if [[ "$mode" == "--release-archive" ]]; then
    : "${RELEASE_VERSION:?Set the reviewed release version}"
    : "${2:?Specify an existing release output directory}"
    [[ -d "$2" && ! -L "$2" ]] || exit 1
    arch="$(uname -m)"
    [[ "$arch" == arm64 || "$arch" == x86_64 ]] || exit 1
    archive="CodexGauge-$version-macos-$arch-adhoc-test.zip"
fi
if [[ "$mode" == "--check-archive" || "$mode" == "--release-archive" ]]; then
    stage=$(mktemp -d "$PWD/.build/quota-archive.XXXXXXXX")
    trap 'rm -rf -- "$stage"' EXIT
    bundle="$stage/Codex Gauge.app"
fi
# Do not sign stale resources or follow links from a previous local build.
check_layout() {
    /usr/bin/python3 -I - "$1" <<'PY'
from pathlib import Path
import sys

root = Path(sys.argv[1])
directories = {"Contents", "Contents/MacOS", "Contents/_CodeSignature"}
files = {"Contents/Info.plist", "Contents/MacOS/CodexQuota", "Contents/_CodeSignature/CodeResources"}
if root.is_symlink() or (root.exists() and not root.is_dir()):
    sys.exit("Unsafe bundle path")
for entry in root.rglob("*"):
    name = entry.relative_to(root).as_posix()
    if entry.is_symlink() or not ((name in files and entry.is_file() and entry.stat().st_nlink == 1)
                                  or (name in directories and entry.is_dir())):
        sys.exit("Unexpected entry in app bundle. Review the local build directory before rebuilding.")
PY
}
check_layout "$bundle"
mkdir -p "$bundle/Contents/MacOS"
install -m 755 "$bin" "$bundle/Contents/MacOS/CodexQuota"
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleExecutable</key><string>CodexQuota</string>
    <key>CFBundleIdentifier</key><string>com.sinanbolel.codexquota</string>
    <key>CFBundleName</key><string>Codex Gauge</string>
    <key>CFBundleDisplayName</key><string>Codex Gauge</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleVersion</key><string>$version</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
plutil -lint "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle"
check_layout "$bundle"
codesign --verify --strict --verbose=1 "$bundle"
if [[ "$mode" == "--check-archive" || "$mode" == "--release-archive" ]]; then
    ditto -c -k --sequesterRsrc --keepParent "$bundle" "$stage/$archive"
    (cd "$stage" && shasum -a 256 "$archive" > "$archive.sha256" && shasum -a 256 -c "$archive.sha256")
    ditto -x -k "$stage/$archive" "$stage/extracted"
    extracted="$stage/extracted/Codex Gauge.app"
    check_layout "$extracted"
    diff -qr "$bundle" "$extracted"
    codesign --verify --strict --verbose=1 "$extracted"
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$extracted/Contents/Info.plist")" == "$version" ]]
    if [[ "$mode" == "--release-archive" ]]; then
        (set -o noclobber; cat "$stage/$archive" > "$2/$archive"; cat "$stage/$archive.sha256" > "$2/$archive.sha256")
    fi
    echo "Verified local ad-hoc bundle, ZIP checksum and extracted contents."
    exit 0
fi
printf 'Built: %s\n' "$bundle"
if [[ "${1:-}" == "--install" ]]; then
    target="$HOME/Applications/Codex Gauge.app"
    mkdir -p "$HOME/Applications"
    for existing in "$target" "$HOME/Applications/Codex Quota.app" "/Applications/Codex Gauge.app" "/Applications/Codex Quota.app"; do
        if [[ -e "$existing" || -L "$existing" ]]; then
            echo "An existing app bundle was found. Quit it and move it out of Applications before installing: $existing" >&2
            exit 1
        fi
    done
    ditto "$bundle" "$target"
    codesign --verify --strict "$target"
    printf 'Installed: %s\n' "$target"
fi
