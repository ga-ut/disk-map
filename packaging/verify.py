"""Verify an extracted macOS binary distribution without user configuration or network."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

prefix = Path(sys.argv[1]).resolve()
binary = prefix / "bin/gaut-fsq"
helpers = prefix / "libexec/gaut-fsq"
for file in (binary, helpers / "libduckdb.dylib", helpers / "rg"):
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", file], check=True)
    linked = subprocess.check_output(["/usr/bin/otool", "-L", file], text=True).splitlines()[1:]
    for line in linked:
        dep = line.strip().split(" (compatibility")[0]
        if dep in ("@rpath/libduckdb.dylib", "@executable_path/../libexec/gaut-fsq/libduckdb.dylib"):
            if file == helpers / "libduckdb.dylib" or (file == binary and dep.startswith("@executable_path/")):
                continue
        if not dep.startswith(("/usr/lib/", "/System/Library/")):
            raise RuntimeError(f"external dependency in {file.name}: {dep}")

profile = """(version 1)(allow default)(deny network*)
(deny file-read* (subpath "/opt/homebrew") (subpath "/usr/local/Cellar")
(subpath "/usr/local/opt") (subpath "/Applications/Xcode.app") (subpath "/Library/Developer"))
"""
with tempfile.TemporaryDirectory() as tmp:
    test = Path(tmp).resolve()
    root = test / "fixture"
    root.mkdir()
    (root / "example.txt").write_text("standalone-search\n")
    env = dict(PATH="/usr/bin:/bin", HOME=tmp, TMPDIR=tmp, FSQ_ROOTS=str(root), FSQ_CACHE=str(test / "cache"))

    def run(*args, data=None):
        proc = subprocess.run(["/usr/bin/sandbox-exec", "-p", profile, binary, *args], env=env,
                              input=data, capture_output=True, text=True)
        if proc.returncode:
            raise RuntimeError(f"{args}: {proc.stderr}")
        return proc.stdout

    assert run("--version").strip() == "gaut-fsq 0.1.0"
    assert Path(json.loads(run("status", "--json"))["ripgrep"]) == helpers / "rg"
    assert json.loads(run("index", "--json"))["entries"] == 2
    assert json.loads(run("locate", "example", "--json"))["path"] == str(root / "example.txt")
    assert "example.txt" in run("find", ".", str(root))
    assert "standalone-search" in run("grep", "standalone-search", str(root))
    request = {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
               "params": {"name": "fsq_grep", "arguments": {"pattern": "standalone-search", "path": str(root)}}}
    result = json.loads(run("mcp", data=json.dumps(request) + "\n"))["result"]
    assert not result["isError"] and "standalone-search" in result["content"][0]["text"]
print("Verified signatures, linkage, bundled rg, index, locate, find, grep and MCP offline.")
