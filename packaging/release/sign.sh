#!/bin/bash
set -euo pipefail
[[ "$DEVELOPER_ID_SHA1" =~ ^[A-F0-9]{40}$ && "$APPLE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || exit 1
jq -e --arg expected "$DEVELOPER_ID_SHA1" '
  length == 1 and .[0].hash == $expected and
  (.[0].name | startswith("Developer ID Application: "))
' <<< "$SIGNING_IDENTITIES" > /dev/null
app="$RUNNER_TEMP/stage/Gaut Disk Map.app"
codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID_SHA1" "$app"
codesign --verify --deep --strict "$app"
codesign -dvvv "$app" 2>&1 | grep -Fqx "TeamIdentifier=$APPLE_TEAM_ID"
ditto -c -k --keepParent "$app" "$RUNNER_TEMP/signed.zip"
echo "sha=$(shasum -a 256 "$RUNNER_TEMP/signed.zip" | cut -d ' ' -f1)" >> "$GITHUB_OUTPUT"
