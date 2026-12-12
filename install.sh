#!/bin/bash
# Gaut fsq installer: builds from source on this Mac and installs the binary.
#   ./install.sh                 # → ~/.local/bin/gaut-fsq
#   ./install.sh --prefix /opt/homebrew   # → /opt/homebrew/bin/gaut-fsq
#   ./install.sh --no-deps       # don't run brew install
set -euo pipefail
cd "$(dirname "$0")"

PREFIX="$HOME/.local"
DEPS=1
while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) PREFIX="$2"; shift 2 ;;
    --no-deps) DEPS=0; shift ;;
    -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

say() { printf '\033[1m==>\033[0m %s\n' "$*"; }
die() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = Darwin ] || die "fsq is macOS-only (it uses getattrlistbulk)."
xcode-select -p >/dev/null 2>&1 || die "Swift toolchain missing. Run: xcode-select --install   (then re-run this script)"
command -v swift >/dev/null || die "swift not found. Run: xcode-select --install"

if [ "$DEPS" = 1 ]; then
  command -v brew >/dev/null || die "Homebrew not found. Install it from https://brew.sh (or use --no-deps with DuckDB and ripgrep installed another way)."
  missing=()
  brew list --formula duckdb >/dev/null 2>&1 || missing+=(duckdb)
  command -v rg >/dev/null || brew list --formula ripgrep >/dev/null 2>&1 || missing+=(ripgrep)
  if [ ${#missing[@]} -gt 0 ]; then say "brew install ${missing[*]}"; brew install "${missing[@]}"; fi
fi

say "building (release)…"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/gaut-fsq"
[ -x "$BIN" ] || die "build failed — run 'swift build -c release' to see the full output"

mkdir -p "$PREFIX/bin"
install -m 0755 "$BIN" "$PREFIX/bin/gaut-fsq"
say "installed $PREFIX/bin/gaut-fsq ($("$PREFIX/bin/gaut-fsq" --version))"

case ":$PATH:" in
  *":$PREFIX/bin:"*) ;;
  *) echo
     echo "  $PREFIX/bin is not on your PATH. Add it, e.g.:"
     echo "    echo 'export PATH=\"$PREFIX/bin:\$PATH\"' >> ~/.zshrc && source ~/.zshrc" ;;
esac

cat <<EOF

Next steps
  1. Build the index:
       gaut-fsq index
  2. Keep it fresh automatically (launchd, user-level):
       gaut-fsq schedule install --every 3h
  3. Let your coding agents use it (MCP):
       claude mcp add --scope user gaut-fsq -- "$PREFIX/bin/gaut-fsq" mcp      # Claude Code
     Codex, Cursor and others: see README.md → "에이전트 연결".
EOF
