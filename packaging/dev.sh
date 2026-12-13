#!/bin/bash
# Run the incremental debug build in its own app bundle and preferences domain.
set -euo pipefail
cd "$(dirname "$0")/.."
folder=${FOLDER:-Sources}
if [[ ! -d "$folder" ]]; then
    echo "폴더를 찾을 수 없습니다: $folder" >&2
    exit 2
fi
folder=$(cd -- "$folder" && pwd -P)

export FSQ_GUI_ONLY=1
swift build -c debug --product GautDiskMap
bin="$(swift build -c debug --show-bin-path)/GautDiskMap"
app="$PWD/.build/dev/Gaut Disk Map Dev.app"
mkdir -p "$app/Contents/MacOS"
install -m 755 "$bin" "$app/Contents/MacOS/GautDiskMapDev"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Gaut Disk Map Dev</string>
<key>CFBundleIdentifier</key><string>com.ga-ut.fsq.diskmap.dev</string>
<key>CFBundleExecutable</key><string>GautDiskMapDev</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
PLIST
codesign --force --sign - "$app"
exec "$app/Contents/MacOS/GautDiskMapDev" "$folder"
