#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for invalid in v01.2.3 v1.02.3 v1.2.03 1.2.3 v1.2 v1.2.3-rc.1 v10000.0.0 v999999999999999999.0.0 v1.100.0 v1.0.100 v0.0.0; do
    output="$tmp/invalid.out"
    if FSQ_RELEASE_TAG="$invalid" FSQ_GUI_OUTPUT="$tmp/invalid.zip" packaging/gui.sh >"$output" 2>&1; then
        echo "expected invalid tag to fail: $invalid" >&2
        exit 1
    fi
    if ! grep -q 'invalid FSQ_RELEASE_TAG' "$output"; then
        echo "invalid tag did not fail during input validation: $invalid" >&2
        cat "$output" >&2
        exit 1
    fi
done

out="$tmp/Gaut-Disk-Map-1.2.3-macOS-test.zip"
FSQ_GUI_FORCE_ARM64=1 FSQ_RELEASE_TAG=v1.2.3 FSQ_GUI_OUTPUT="$out" packaging/gui.sh
[[ -f "$out" ]]
mkdir "$tmp/extracted"
ditto -x -k "$out" "$tmp/extracted"
app="$tmp/extracted/Gaut Disk Map.app"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")" == 1.2.3 ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app/Contents/Info.plist")" == 10203 ]]
[[ "$(lipo -archs "$app/Contents/MacOS/GautDiskMap")" == arm64 ]]
codesign --verify --strict "$app"

echo "GUI package versioning checks passed"
