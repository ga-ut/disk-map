"""Regression checks against the installed command interface on a throwaway tree."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

BINARY = Path(sys.argv.pop(1)).resolve()


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name).resolve()
        self.root = self.folder / "root"
        self.root.mkdir()
        self.cache = self.folder / "cache"
        self.env = {"PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                    "FSQ_ROOTS": str(self.root), "FSQ_CACHE": str(self.cache)}

    def cmd(self, *args, check=True):
        return subprocess.run([BINARY, *args], env=self.env, capture_output=True, check=check)

    def rows(self, *args):
        return list(map(json.loads, self.cmd(*args, "--json").stdout.splitlines()))

    def snapshot(self):
        return self.rows("locate", "-s", "path", "--limit", "1000")

    def matches_full(self, *args):
        self.cmd("index", *args)
        partial = self.snapshot()
        self.cmd("index")
        self.assertEqual(partial, self.snapshot())

    def test_file_and_deleted_ancestor(self):
        sub = self.root / "sub"
        sub.mkdir()
        leaf = sub / "leaf"
        leaf.write_bytes(b"one")
        self.cmd("index")
        leaf.write_bytes(b"changed" * 8192)
        self.matches_full(leaf)
        leaf.unlink()
        sub.rmdir()
        self.matches_full(leaf)
        self.matches_full(self.root / "never" / "existed")

    def test_new_branches_and_overlapping_requests(self):
        self.cmd("index")
        top = self.root / "new"
        deep = top / "b" / "c"
        deep.mkdir(parents=True)
        (top / "sibling").write_text("sibling")
        (deep / "leaf").write_text("leaf")
        self.matches_full(deep, deep / "leaf", deep)
        self.matches_full(self.root, deep)

    def test_type_transitions(self):
        path = self.root / "entry"
        path.write_bytes(b"old")
        self.cmd("index")
        path.unlink()
        path.mkdir()
        leaf = path / "leaf"
        leaf.write_bytes(b"new")
        self.matches_full(leaf)
        leaf.unlink()
        path.rmdir()
        path.write_bytes(b"file again")
        self.matches_full(path)

    def test_symlink_entry(self):
        target = self.folder / "outside"
        target.write_text("outside")
        link = self.root / "link"
        link.symlink_to(target)
        self.cmd("index")
        self.matches_full(link)
        self.assertEqual(self.rows("locate", "-t", "l")[0]["path"], str(link))

    def test_multiple_roots(self):
        other = self.folder / "other"
        other.mkdir()
        (other / "unchanged").write_text("keep")
        self.cmd("index", "--full", self.root, other)
        leaf = self.root / "leaf"
        leaf.write_text("new")
        self.cmd("index", leaf)
        partial = self.snapshot()
        self.cmd("index", "--full", self.root, other)
        self.assertEqual(partial, self.snapshot())
        self.assertNotEqual(self.cmd("index", self.folder, check=False).returncode, 0)
        self.assertEqual(partial, self.snapshot())

    def test_cache_inside_root(self):
        cache = self.root / ".cache" / "fsq"
        self.env["FSQ_CACHE"] = str(cache)
        for _ in range(2):
            self.cmd("index")
            rows = self.snapshot()
            self.assertFalse(any(Path(r["path"]) == cache or cache in Path(r["path"]).parents for r in rows))
        self.assertNotEqual(self.cmd("index", cache / "index.json", check=False).returncode, 0)

    def test_filename_and_json(self):
        name = 'comma,"new\nline.txt'
        path = self.root / name
        path.write_text("needle")
        self.assertEqual(self.rows("find", ".", self.root, "--abs"), [{"kind": "f", "path": str(path)}])
        self.assertIn(name, [r["path"] for r in self.rows("tree", self.root)])
        rows = self.rows("du", self.root, "-F")
        self.assertTrue(rows[0]["total"])
        self.assertEqual(rows[1]["path"], str(path))

    def test_hard_link_metrics(self):
        first = self.root / "a"
        first.write_bytes(os.urandom(16384))
        os.link(first, self.root / "b")
        blocks = first.stat().st_blocks * 512
        self.assertGreater(blocks, 0)
        native = int(subprocess.check_output(["/usr/bin/du", "-sk", self.root]).split()[0]) * 1024
        self.assertEqual(self.rows("du", self.root, "-F")[0]["alloc"], native)
        self.assertEqual(native, blocks)
        self.assertEqual(self.rows("du", self.root, "--count-links")[0]["alloc"], 2 * blocks)
        self.cmd("index")
        self.assertEqual(self.rows("big", self.root)[0]["alloc"], 2 * blocks)

    def test_failed_installer_preserves_destination(self):
        tools = self.folder / "tools"
        tools.mkdir()
        swift = tools / "swift"
        swift.write_text("#!/bin/sh\nexit 23\n")
        swift.chmod(0o755)
        dest = self.folder / "prefix" / "bin"
        dest.mkdir(parents=True)
        existing = dest / "gaut-fsq"
        existing.write_text("previous release")
        env = dict(self.env, HOME=str(self.folder), PATH=str(tools) + ":" + self.env["PATH"])
        script = Path(__file__).resolve().parents[1] / "install.sh"
        proc = subprocess.run([script, "--no-deps", "--prefix", dest.parent], env=env, capture_output=True)
        self.assertEqual(proc.returncode, 23)
        self.assertEqual(existing.read_text(), "previous release")


if __name__ == "__main__":
    unittest.main(verbosity=2)
