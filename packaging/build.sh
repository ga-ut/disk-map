#!/bin/bash
# Produce the Apple Silicon portable archive and a macOS installer from the same payload.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -sm)" == 'Darwin arm64' ]] || { echo 'Build on an Apple Silicon Mac.' >&2; exit 1; }
version=0.1.0
name="fsq-v${version}-macos-arm64"
out="$PWD/dist"
mkdir -p "$out"
stage=$(mktemp -d "${TMPDIR:-/tmp}/fsq-package.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
duck="$stage/duckdb"
payload="$stage/$name"
helper="$payload/libexec/gaut-fsq"
licenses="$payload/share/licenses/gaut-fsq"
mkdir -p "$duck/include" "$duck/lib" "$payload/bin" "$helper" "$licenses"

fetch() {
    curl --fail --silent --show-error --location --retry 2 "$1" --output "$stage/$2"
    (cd "$stage" && echo "$3  $2" | shasum -a 256 -c -)
}
fetch https://github.com/duckdb/duckdb/releases/download/v2.0.1/duckdb-shared-libs-osx-arm64.tar.gz duck.tar.gz d71e4800350f1135bc3f80a2e5cbcc01e199ca03759edf5a376db308b514b341
fetch https://github.com/BurntSushi/ripgrep/releases/download/15.1.0/ripgrep-15.1.0-aarch64-apple-darwin.tar.gz rg.tar.gz 378e973289176ca0c6054054ee7f631a065874a352bf43f0fa60ef079b6ba715
fetch https://raw.githubusercontent.com/duckdb/duckdb/v2.0.1/LICENSE DuckDB-LICENSE 075c33400ffcb0c586dd106a029d3e733e9da3693f8fcb9cebfc651c8a2f14e3
tar xzf "$stage/duck.tar.gz" -C "$duck/include" duckdb.h duckdb_v2.h
tar xzf "$stage/duck.tar.gz" -C "$duck/lib" libduckdb.dylib
tar xzf "$stage/rg.tar.gz" -C "$stage"
rgdir="$stage/ripgrep-15.1.0-aarch64-apple-darwin"
cp "$rgdir/rg" "$helper/rg"
cp "$duck/lib/libduckdb.dylib" "$helper/"
cp LICENSE "$licenses/fsq-LICENSE"
cp "$stage/DuckDB-LICENSE" packaging/PCRE2-LICENCE.md "$licenses/"
cp "$rgdir/LICENSE-MIT" "$licenses/ripgrep-LICENSE-MIT"
cp "$rgdir/UNLICENSE" "$licenses/ripgrep-UNLICENSE"

export FSQ_DUCKDB_PREFIX="$duck"
binopts=(--scratch-path "$stage/build" -c release -Xswiftc -DFSQ_STANDALONE)
swift build "${binopts[@]}" --product gaut-fsq
bin="$payload/bin/gaut-fsq"
cp "$(swift build "${binopts[@]}" --show-bin-path)/gaut-fsq" "$bin"
install_name_tool -change @rpath/libduckdb.dylib @executable_path/../libexec/gaut-fsq/libduckdb.dylib "$bin"
# SwiftPM may add builder-specific search paths. OS Swift is provided by macOS.
otool -l "$bin" | awk '/cmd LC_RPATH/{getline; getline; sub(/^ *path /,""); sub(/ \(offset [0-9]+\)$/,""); print}' > "$stage/rpaths"
while IFS= read -r path; do
    [[ "$path" == /usr/lib/swift ]] || install_name_tool -delete_rpath "$path" "$bin"
done < "$stage/rpaths"

identity=${FSQ_APPLICATION_IDENTITY:--}
sign_flags=(--force --options runtime --sign "$identity")
if [[ "$identity" != - ]]; then sign_flags+=(--timestamp); fi
for file in "$helper/libduckdb.dylib" "$helper/rg" "$bin"; do
    codesign "${sign_flags[@]}" "$file"
    codesign --verify --strict "$file"
done
version_string=$("$bin" --version)
[[ "$version_string" == "gaut-fsq $version" ]] || { echo "Unexpected version: $version_string" >&2; exit 1; }

COPYFILE_DISABLE=1 tar --uid 0 --gid 0 --uname root --gname wheel --no-mac-metadata --no-xattrs -C "$stage" -czf "$stage/$name.tar.gz" "$name"
pkgbuild --root "$payload" --install-location /usr/local --ownership recommended \
    --identifier com.ga-ut.fsq --version "$version" "$stage/component.pkg"
cat > "$stage/requirements.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>arch</key><array><string>arm64</string></array><key>os</key><array><string>13.0</string></array></dict></plist>
PLIST
productbuild --synthesize --product "$stage/requirements.plist" --package "$stage/component.pkg" "$stage/Distribution"
pkg_flags=()
if [[ -n "${FSQ_INSTALLER_IDENTITY:-}" ]]; then pkg_flags=(--sign "$FSQ_INSTALLER_IDENTITY" --timestamp); fi
productbuild --distribution "$stage/Distribution" --package-path "$stage" ${pkg_flags[@]+"${pkg_flags[@]}"} "$stage/$name.pkg"
mv "$stage/$name.tar.gz" "$stage/$name.pkg" "$out/"
