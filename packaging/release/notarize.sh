#!/bin/bash
set -euo pipefail
umask 077
[[ -n "$APPLE_ID" && -n "$APPLE_APP_PASSWORD" && -n "$APPLE_TEAM_ID" ]] || exit 1
app="$RUNNER_TEMP/stage/Gaut Disk Map.app"
codesign -dvvv "$app" 2>&1 | grep -Fqx "TeamIdentifier=$APPLE_TEAM_ID"
result=$(mktemp "$RUNNER_TEMP/notary.XXXXXXXX")
trap 'rm -f "$result"' EXIT
xcrun notarytool submit "$RUNNER_TEMP/in/signed.zip" --apple-id "$APPLE_ID" \
    --password "$APPLE_APP_PASSWORD" --team-id "$APPLE_TEAM_ID" \
    --wait --timeout 30m --output-format json > "$result"
unset APPLE_APP_PASSWORD APPLE_ID APPLE_TEAM_ID
status=$(plutil -extract status raw -o - "$result")
echo "Notarization status: $status"
[[ "$status" == Accepted ]] || exit 1
