#!/usr/bin/env python3
"""Subprocess tests for publish.sh using a temporary fake gh executable."""

import hashlib
import json
import os
import subprocess
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PUBLISH = ROOT / "packaging/release/publish.sh"
TAG = "v1.2.3"
FILENAME = "Gaut-Disk-Map-1.2.3-macOS-arm64.zip"

FAKE_GH = r'''#!/usr/bin/env python3
import hashlib, json, os, pathlib, sys
args = sys.argv[1:]
with open(os.environ["GH_LOG"], "a") as log:
    log.write(" ".join(args) + "\n")
state = pathlib.Path(os.environ["GH_STATE"])
mode = os.environ.get("GH_MODE", "ok")
if args[:2] == ["release", "create"]:
    state.write_text("created")
elif args[:2] == ["release", "view"]:
    print("12345")
elif args[:1] == ["api"]:
    if "--method" in args and args[args.index("--method") + 1] == "PATCH":
        state.write_text("published")
        sys.exit(0)
    published = state.read_text() == "published"
    folder = pathlib.Path(os.environ["RUNNER_TEMP"]) / "in"
    zip_name = os.environ["FILENAME"]
    zip_digest = hashlib.sha256((folder / zip_name).read_bytes()).hexdigest()
    sum_name = zip_name + ".sha256"
    sum_digest = hashlib.sha256((folder / sum_name).read_bytes()).hexdigest()
    author = "someone-else" if mode == "wrong-author" else "github-actions[bot]"
    zip_asset_digest = "sha256:bad" if mode == "wrong-digest" else "sha256:" + zip_digest
    assets = [
        {"name": zip_name, "digest": zip_asset_digest, "uploader": {"login": "github-actions[bot]"}, "state": "uploaded"},
        {"name": sum_name, "digest": "sha256:" + sum_digest, "uploader": {"login": "github-actions[bot]"}, "state": "uploaded"},
    ]
    if mode == "extra-assets":
        assets.append({"name": "unexpected.txt", "digest": "sha256:extra", "uploader": {"login": "github-actions[bot]"}, "state": "uploaded"})
    print(json.dumps({"tag_name": "v1.2.3", "draft": not published, "immutable": published,
        "author": {"login": author}, "assets": assets}))
else:
    print("unexpected gh invocation: " + repr(args), file=sys.stderr)
    sys.exit(2)
'''


class PublishScriptTests(unittest.TestCase):
    def setUp(self):
        self.temp_context = tempfile.TemporaryDirectory()
        self.temp = Path(self.temp_context.name)
        self.runner = self.temp / "runner"
        incoming = self.runner / "in"
        incoming.mkdir(parents=True)
        with zipfile.ZipFile(incoming / FILENAME, "w") as archive:
            archive.writestr("Gaut Disk Map.app/Contents/Info.plist", b"synthetic")
        bin_dir = self.temp / "bin"
        bin_dir.mkdir()
        gh = bin_dir / "gh"
        gh.write_text(FAKE_GH)
        gh.chmod(0o755)
        self.log = self.temp / "gh.log"
        self.state = self.temp / "gh-state"
        self.summary = self.temp / "summary.md"
        self.env = {
            **os.environ,
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "RUNNER_TEMP": str(self.runner),
            "GH_LOG": str(self.log),
            "GH_STATE": str(self.state),
            "GITHUB_EVENT_NAME": "workflow_run",
            "GITHUB_REF": "refs/heads/main",
            "GITHUB_REPOSITORY": "ga-ut/disk-map",
            "GITHUB_STEP_SUMMARY": str(self.summary),
            "TAG": TAG,
            "FILENAME": FILENAME,
            "EXPECTED_SHA": hashlib.sha256((incoming / FILENAME).read_bytes()).hexdigest(),
        }

    def tearDown(self):
        self.temp_context.cleanup()

    def run_publish(self, **env):
        return subprocess.run(["bash", str(PUBLISH)], cwd=ROOT, env={**self.env, **env},
                              text=True, capture_output=True)

    def test_draft_is_verified_then_published_by_bot(self):
        result = self.run_publish()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.state.read_text(), "published")
        self.assertIn("Published https://github.com/ga-ut/disk-map/releases/tag/v1.2.3", self.summary.read_text())
        calls = self.log.read_text()
        self.assertIn("release create v1.2.3", calls)
        self.assertIn("--method PATCH", calls)

    def test_rejects_wrong_author_digest_and_extra_assets(self):
        for mode in ("wrong-author", "wrong-digest", "extra-assets"):
            with self.subTest(mode=mode):
                result = self.run_publish(GH_MODE=mode)
                self.assertNotEqual(result.returncode, 0)
                calls = self.log.read_text()
                self.assertIn("release create", calls)
                self.assertNotIn("--method PATCH", calls)
                self.tearDown()
                self.setUp()

    def test_refuses_manual_dispatch_before_calling_gh(self):
        result = self.run_publish(GITHUB_EVENT_NAME="workflow_dispatch")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.log.exists())


if __name__ == "__main__":
    unittest.main()
