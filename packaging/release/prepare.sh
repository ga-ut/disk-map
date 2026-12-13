#!/bin/bash
# Run before loading any Apple credentials. Never execute the app on this runner.
set -euo pipefail
cd "$(dirname "$0")"
zip="$RUNNER_TEMP/in/$1.zip"
[[ "$EXPECTED_SHA" =~ ^[a-f0-9]{64}$ ]] || exit 1
[[ "$(shasum -a 256 "$zip" | cut -d ' ' -f1)" == "$EXPECTED_SHA" ]] || exit 1
python3 -IB check_bundle.py "$zip" "$RUNNER_TEMP/stage" "$TAG"
app="$RUNNER_TEMP/stage/Gaut Disk Map.app"
binary="$app/Contents/MacOS/GautDiskMap"
[[ -x "$binary" && "$(lipo -archs "$binary")" == arm64 ]] || exit 1
otool -L "$binary" | awk 'NR > 1 && $1 !~ /^\/(System\/Library|usr\/lib)\// { exit 1 }'
codesign --verify --strict --deep "$app"
info=$(codesign -dvvv "$app" 2>&1)
case "$1" in
    unsigned) grep -qx 'Signature=adhoc' <<< "$info" ;;
    signed)
        grep -q '^Authority=Developer ID Application:' <<< "$info"
        grep -q '^Timestamp=' <<< "$info"
        grep -q 'flags=.*(runtime)' <<< "$info"
        ;;
    *) exit 1 ;;
esac
