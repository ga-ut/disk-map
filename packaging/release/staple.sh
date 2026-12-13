#!/bin/bash
set -euo pipefail
app="$RUNNER_TEMP/stage/Gaut Disk Map.app"
xcrun stapler staple "$app"
mkdir "$RUNNER_TEMP/final" "$RUNNER_TEMP/verify"
zip="$RUNNER_TEMP/final/$FILENAME"
ditto -c -k --keepParent "$app" "$zip"
python3 -IB packaging/release/check_bundle.py --verify-only --stapled "$zip" "$TAG"
ditto -x -k "$zip" "$RUNNER_TEMP/verify"
final="$RUNNER_TEMP/verify/Gaut Disk Map.app"
codesign --verify --strict --deep "$final"
xcrun stapler validate "$final"
spctl --assess --type execute "$final"
echo "sha=$(shasum -a 256 "$zip" | cut -d ' ' -f1)" >> "$GITHUB_OUTPUT"
