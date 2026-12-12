#!/bin/bash
# End-to-end checks against a throwaway tree. Usage: tests/smoke.sh [path/to/fsq]
set -u -o pipefail
FSQ="${1:-$(cd "$(dirname "$0")/.." && pwd)/.build/release/gaut-fsq}"
FSQ="$(cd "$(dirname "$FSQ")" && pwd)/$(basename "$FSQ")"
T="$(mktemp -d "${TMPDIR:-/tmp}/fsq-smoke.XXXXXX")"
trap 'rm -rf "$T"' EXIT
export FSQ_ROOTS="$T/root" FSQ_CACHE="$T/cache"
R="$(cd "$T" && pwd -P)/root"   # realpath (/var → /private/var)
pass=0; fail=0
ok()   { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad()  { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }
has()  { if printf '%s' "$2" | grep -qE -- "$3"; then ok "$1"; else bad "$1" "expected /$3/ in: $(printf '%s' "$2" | head -5)"; fi; }
hasnt(){ if printf '%s' "$2" | grep -qE -- "$3"; then bad "$1" "unexpected /$3/"; else ok "$1"; fi; }
total_alloc() { "$FSQ" big "$1" --json --limit 0 | /usr/bin/python3 -c 'import json,sys; print(next(json.loads(l)["alloc"] for l in sys.stdin if "total" in l))'; }

# fixture: a git repo with an ignored dir, a hidden file, nested dirs, known sizes
mkdir -p "$R"/src/deep/er "$R"/ignored "$R"/sub/a
head -c 300000 /dev/zero > "$R/src/big.bin"
printf 'class FooService {}\nfn bar() {}\n' > "$R/src/FooService.kt"
printf 'needle here\n' > "$R/src/deep/er/notes.txt"
printf 'x\n' > "$R/ignored/skip.txt"
printf 'secret\n' > "$R/.env"
printf 'ignored/\n' > "$R/.gitignore"
printf 'odd\n' > "$R/src/"$'odd,"na\nme.txt'   # comma, quote and newline in a file name
git -C "$R" init -q

echo "index"
out=$("$FSQ" index 2>&1); has "full index builds" "$out" "index has [0-9,]+ entries"
want=$(( $(find "$R" -mindepth 1 -print0 | tr -cd '\0' | wc -c) + 1 ))   # NUL-separated: names may contain newlines
got=$("$FSQ" status --json | /usr/bin/python3 -c 'import json,sys; print(json.load(sys.stdin)["meta"]["entries"])')
[ "$got" = "$want" ] && ok "entry count matches find ($got)" || bad "entry count" "fsq=$got find=$want"
du_bytes=$(( $(du -sk "$R" | cut -f1) * 1024 ))
[ "$(total_alloc "$R")" = "$du_bytes" ] && ok "root total equals du ($du_bytes)" || bad "root total vs du" "fsq=$(total_alloc "$R") du=$du_bytes"

echo "locate / big"
has   "locate by name regex" "$("$FSQ" locate 'FooService\.kt$')" "src/FooService.kt"
has   "locate finds hidden + ignored" "$("$FSQ" locate -n '^(\.env|skip\.txt)$')" "skip.txt"
has   "odd file name (comma/quote/newline) indexed" "$("$FSQ" locate --json 'odd,"na' | head -1)" 'odd,\\"na\\nme'
has   "locate --min" "$("$FSQ" locate --min 200K -t f)" "big.bin"
hasnt "locate --min excludes small" "$("$FSQ" locate --min 200K -t f)" "notes.txt"
has   "smart case (lowercase = insensitive)" "$("$FSQ" locate fooservice)" "FooService"
has   "smart case (uppercase = sensitive)" "$("$FSQ" locate FOOSERVICE)" "no results"
has   "big lists children" "$("$FSQ" big "$R")" "src/ \("
has   "big -f" "$("$FSQ" big "$R" -f --limit 1)" "big.bin"

echo "partial refresh"
before=$(total_alloc "$R")
head -c 1048576 /dev/urandom > "$R/sub/a/new.bin"
"$FSQ" index "$R/sub/a" >/dev/null 2>&1
has "new file visible after subtree refresh" "$("$FSQ" locate 'new\.bin$')" "sub/a/new.bin"
after=$(total_alloc "$R")
[ "$after" -gt "$before" ] && ok "root total grew ($before → $after)" || bad "root total did not grow" "$before → $after"
rm -rf "$R/sub/a"
"$FSQ" index "$R/sub/a" >/dev/null 2>&1
has "deleted subtree gone" "$("$FSQ" locate 'sub/a')" "no results"
[ "$(total_alloc "$R")" = "$before" ] && ok "root total back to original" || bad "root total after delete" "$(total_alloc "$R") != $before"
mkdir -p "$R/x/y/z"; printf 'hi\n' > "$R/x/y/z/w.txt"
"$FSQ" index "$R/x/y/z" >/dev/null 2>&1
has "never-indexed ancestors added" "$("$FSQ" locate '/x(/y)?$' -t d -s path)" "/x/y"
has "ancestor totals include new file" "$("$FSQ" big "$R/x")" "y/ \(1 files\)"
has "refresh outside roots is refused" "$("$FSQ" index /private/tmp 2>&1)" "refreshes a subtree"

echo "live: tree / find / grep / du"
cd "$R"
out=$("$FSQ" tree . -L 5); has "tree shows nested file" "$out" "notes.txt"; hasnt "tree hides gitignored" "$out" "skip.txt"
hasnt "tree default depth 3 stops early" "$("$FSQ" tree .)" "notes.txt"
has   "tree --all shows ignored" "$("$FSQ" tree . --all)" "skip.txt"
has   "tree -p keeps ancestors" "$("$FSQ" tree . -p notes)" "deep/"
has   "find by regex" "$("$FSQ" find service)" "src/FooService.kt"
hasnt "find respects .gitignore" "$("$FSQ" find skip)" "skip.txt"
has   "find --all includes ignored" "$("$FSQ" find skip . --all)" "ignored/skip.txt"
has   "find -t d" "$("$FSQ" find deep -t d)" "src/deep/"
has   "grep content" "$("$FSQ" grep needle)" "notes.txt:1:needle"
has   "grep -l" "$("$FSQ" grep 'class \w+' -l)" "FooService.kt"
has   "grep bad regex reports error" "$("$FSQ" grep '(' 2>&1)" "regex parse error"
has   "du shows biggest child" "$("$FSQ" du .)" "src/"
has   "limit note" "$("$FSQ" find . --all --limit 1)" "more matches"

echo "json"
"$FSQ" locate --json | /usr/bin/python3 -c 'import json,sys; rows = [json.loads(l) for l in sys.stdin]; assert rows and any("path" in r for r in rows)' && ok "locate --json is valid JSON lines" || bad "locate --json"
"$FSQ" du . --json | /usr/bin/python3 -c 'import json,sys; rows = [json.loads(l) for l in sys.stdin]; assert rows and any("path" in r for r in rows)' && ok "du --json is valid JSON lines" || bad "du --json"

echo "mcp"
resp=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"0"}}}' \
  '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"fsq_locate\",\"arguments\":{\"pattern\":\"notes\"}}}" \
  "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"fsq_grep\",\"arguments\":{\"pattern\":\"needle\",\"path\":\"$R\"}}}" \
  '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"fsq_find","arguments":{"pattern":"("}}}' \
  | "$FSQ" mcp)
printf '%s\n' "$resp" | /usr/bin/python3 -c '
import json,sys
r={m["id"]:m for m in map(json.loads, sys.stdin)}
assert r[1]["result"]["serverInfo"]["name"]=="fsq"
names=[t["name"] for t in r[2]["result"]["tools"]]
assert len(names)==8, names
assert "notes.txt" in r[3]["result"]["content"][0]["text"] and not r[3]["result"]["isError"]
assert "needle" in r[4]["result"]["content"][0]["text"]
assert r[5]["result"]["isError"]
' && ok "mcp: initialize, tools/list (8), tools/call, errors flagged" || bad "mcp" "$resp"

echo
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
