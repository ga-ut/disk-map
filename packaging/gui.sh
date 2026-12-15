#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tag=${FSQ_RELEASE_TAG:-v0.10.1}
if [[ ! "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    echo "invalid FSQ_RELEASE_TAG '$tag' (expected vMAJOR.MINOR.PATCH with numeric components and no leading zeros)" >&2
    exit 2
fi
major=${BASH_REMATCH[1]}
minor=${BASH_REMATCH[2]}
patch=${BASH_REMATCH[3]}
if (( ${#major} > 4 || ${#minor} > 2 || ${#patch} > 2 )) || \
   (( major > 9999 || minor > 99 || patch > 99 )) || [[ "$major.$minor.$patch" == 0.0.0 ]]; then
    echo "invalid FSQ_RELEASE_TAG '$tag' (major must be 0..9999, minor/patch 0..99, and version cannot be 0.0.0)" >&2
    exit 2
fi
short_version="$major.$minor.$patch"
build_version=$((major * 10000 + minor * 100 + patch))
build=(swift build -c release)
if [[ "${FSQ_GUI_FORCE_ARM64:-0}" == 1 ]]; then
    build+=(--arch arm64)
fi
FSQ_GUI_ONLY=1 "${build[@]}" --product GautDiskMap
bin="$(FSQ_GUI_ONLY=1 "${build[@]}" --show-bin-path)/GautDiskMap"
if [[ "${FSQ_GUI_FORCE_ARM64:-0}" == 1 && "$(lipo -archs "$bin")" != arm64 ]]; then
    echo "expected an arm64 executable" >&2
    exit 1
fi
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
app="$stage/Gaut Disk Map.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$stage/Map.iconset" dist
cp "$bin" "$app/Contents/MacOS/GautDiskMap"
cp LICENSE "$app/Contents/Resources/LICENSE"
swift packaging/gui-icon.swift "$stage/Map.iconset"
iconutil -c icns "$stage/Map.iconset" -o "$app/Contents/Resources/Map.icns"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Gaut Disk Map</string>
<key>CFBundleDisplayName</key><string>Gaut Disk Map</string>
<key>CFBundleIdentifier</key><string>com.ga-ut.fsq.diskmap</string>
<key>CFBundleExecutable</key><string>GautDiskMap</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>Map.icns</string>
<key>CFBundleShortVersionString</key><string>$short_version</string>
<key>CFBundleVersion</key><string>$build_version</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>NSDocumentsFolderUsageDescription</key><string>선택한 문서 폴더의 파일 크기를 용량 지도에 표시합니다.</string>
<key>NSDownloadsFolderUsageDescription</key><string>선택한 다운로드 폴더의 파일 크기를 용량 지도에 표시합니다.</string>
<key>NSDesktopFolderUsageDescription</key><string>선택한 데스크탑 폴더의 파일 크기를 용량 지도에 표시합니다.</string>
</dict></plist>
PLIST
identity=${FSQ_APPLICATION_IDENTITY:--}
if [[ "$identity" == - ]]; then
    codesign --force --sign - "$app"
else
    codesign --force --options runtime --timestamp --sign "$identity" "$app"
fi
codesign --verify --strict "$app"
ditto -c -k --keepParent "$app" "$stage/gui.zip"
arch="$(lipo -archs "$bin" | tr " " "-")"
mv "$stage/gui.zip" "${FSQ_GUI_OUTPUT:-dist/Gaut-Disk-Map-$short_version-macOS-$arch.zip}"
