#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product GautDiskMap
bin="$(swift build -c release --show-bin-path)/GautDiskMap"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
app="$stage/Gaut Disk Map.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$stage/Map.iconset" dist
cp "$bin" "$app/Contents/MacOS/GautDiskMap"
cp LICENSE "$app/Contents/Resources/LICENSE"
swift packaging/gui-icon.swift "$stage/Map.iconset"
iconutil -c icns "$stage/Map.iconset" -o "$app/Contents/Resources/Map.icns"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Gaut Disk Map</string>
<key>CFBundleDisplayName</key><string>Gaut Disk Map</string>
<key>CFBundleIdentifier</key><string>com.ga-ut.fsq.diskmap</string>
<key>CFBundleExecutable</key><string>GautDiskMap</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleIconFile</key><string>Map.icns</string>
<key>CFBundleShortVersionString</key><string>0.3.0</string>
<key>CFBundleVersion</key><string>5</string>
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
mv "$stage/gui.zip" "${FSQ_GUI_OUTPUT:-dist/Gaut-Disk-Map-0.3.0-macOS-$arch.zip}"
