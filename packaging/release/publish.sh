#!/bin/bash
# Only a successful tag request can publish. No personal GitHub tokens.
set -euo pipefail
[[ "$GITHUB_EVENT_NAME" == workflow_run && "$GITHUB_REF" == refs/heads/main ]] || exit 1
[[ "$GITHUB_REPOSITORY" == ga-ut/disk-map && "$FILENAME" == "Gaut-Disk-Map-${TAG#v}-macOS-arm64.zip" ]] || exit 1
cd "$RUNNER_TEMP/in"
sha256sum "$FILENAME" > "$FILENAME.sha256"
[[ "$(cut -d ' ' -f1 "$FILENAME.sha256")" == "$EXPECTED_SHA" ]] || exit 1
checksum=$(sha256sum "$FILENAME.sha256" | cut -d ' ' -f1)
base="https://github.com/$GITHUB_REPOSITORY"
cat > "$RUNNER_TEMP/notes.md" <<NOTES
**[Mac용 앱 다운로드]($base/releases/download/$TAG/$FILENAME)** · Apple Silicon · macOS 13 이상 · 한국어 UI

ZIP을 풀고 **Gaut Disk Map.app**을 응용 프로그램 폴더로 옮겨 여세요.
Developer ID 서명과 Apple 공증을 마쳤습니다. Homebrew, DuckDB 설치가 필요 없습니다.

[사용법과 소스 코드]($base/tree/$TAG#readme) · [문제 신고]($base/issues)

The notarized app runs on Apple Silicon Macs with macOS 13 or later.
Unzip it and move **Gaut Disk Map.app** to Applications.

SHA-256 $EXPECTED_SHA
NOTES
gh release create "$TAG" "$FILENAME" "$FILENAME.sha256" --repo "$GITHUB_REPOSITORY" \
    --verify-tag --draft --title "Gaut Disk Map ${TAG#v}" --notes-file "$RUNNER_TEMP/notes.md"
id=$(gh release view "$TAG" --repo "$GITHUB_REPOSITORY" --json databaseId --jq '.databaseId')
[[ "$id" =~ ^[0-9]+$ ]] || exit 1
endpoint="repos/$GITHUB_REPOSITORY/releases/$id"

verify_release() {
    jq -e --arg bot 'github-actions[bot]' --arg tag "$TAG" --arg file "$FILENAME" \
        --arg zip "sha256:$EXPECTED_SHA" --arg sum "sha256:$checksum" --argjson draft "$1" '
        .tag_name == $tag and .draft == $draft and .author.login == $bot and
        (.draft or .immutable) and (.assets | length == 2) and
        (all(.assets[]; .uploader.login == $bot and .state == "uploaded")) and
        (any(.assets[]; .name == $file and .digest == $zip)) and
        (any(.assets[]; .name == ($file + ".sha256") and .digest == $sum))
    ' >/dev/null
}
gh api "$endpoint" | verify_release true
gh api --method PATCH "$endpoint" -F draft=false -f make_latest=true --silent
gh api "$endpoint" | verify_release false
echo "Published $base/releases/tag/$TAG" >> "$GITHUB_STEP_SUMMARY"
