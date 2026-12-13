#!/usr/bin/env python3
import json
import os
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "packaging" / "release"))
import policy  # noqa: E402


SHA = "a" * 40
REPO = {"id": 1234, "full_name": "ga-ut/disk-map"}


def workflow_run(tag="v1.2.3", **overrides):
    run = {
        "path": ".github/workflows/release-tag.yml",
        "name": "Disk Map release request",
        "event": "push",
        "conclusion": "success",
        "head_repository": {"id": 1234, "full_name": "ga-ut/disk-map"},
        "head_sha": SHA,
        "head_branch": tag,
    }
    run.update(overrides)
    return {"repository": REPO, "workflow_run": run}


def base_env(event="workflow_run"):
    return {
        "GITHUB_EVENT_NAME": event,
        "GITHUB_REPOSITORY": "ga-ut/disk-map",
        "GITHUB_REF": "refs/heads/main",
        "GITHUB_SHA": SHA,
    }


class FakeGitHub:
    def __init__(self, releases=(), annotated=False, main_sha=SHA):
        self.releases = list(releases)
        self.annotated = annotated
        self.main_sha = main_sha
        self.calls = []

    def __call__(self, path, *args):
        self.calls.append((path, args))
        if path == "repos/ga-ut/disk-map/commits/main":
            return json.dumps({"sha": self.main_sha})
        if path == "repos/ga-ut/disk-map/git/ref/tags/v1.2.3":
            if self.annotated:
                return json.dumps({"object": {"type": "tag", "sha": "t" * 40}})
            return json.dumps({"object": {"type": "commit", "sha": SHA}})
        if path == f"repos/ga-ut/disk-map/git/tags/{'t' * 40}":
            return json.dumps({"object": {"type": "commit", "sha": SHA}})
        if path == "repos/ga-ut/disk-map/releases":
            return "".join(f"{tag}\t{str(draft).lower()}\t{str(pre).lower()}\n" for tag, draft, pre in self.releases)
        raise AssertionError(f"unexpected API request: {path} {args}")


class ReleasePolicyTests(unittest.TestCase):
    def test_valid_release_enables_sign_and_publish_for_lightweight_tag(self):
        api = FakeGitHub([("v1.2.2", False, False)])
        result = policy.evaluate(base_env(), workflow_run(), api)
        self.assertEqual(result, {"tag": "v1.2.3", "sign": True, "publish": True})

    def test_resolves_annotated_tag_and_checks_current_main(self):
        api = FakeGitHub(annotated=True)
        self.assertTrue(policy.evaluate(base_env(), workflow_run(), api)["publish"])
        self.assertIn((f"repos/ga-ut/disk-map/git/tags/{'t' * 40}", ()), api.calls)
        api = FakeGitHub(main_sha="b" * 40)
        with self.assertRaisesRegex(policy.PolicyError, "current live main"):
            policy.evaluate(base_env(), workflow_run(), api)

    def test_rejects_non_upstream_wrong_workflow_failure_or_tag_mismatch(self):
        cases = [
            workflow_run(**{"path": ".github/workflows/other.yml"}),
            workflow_run(**{"name": "other"}),
            workflow_run(**{"conclusion": "failure"}),
            workflow_run(**{"event": "pull_request"}),
            workflow_run(**{"head_repository": {"id": 9}}),
            workflow_run(**{"head_sha": "b" * 40}),
            workflow_run(**{"head_repository": {}}),
            workflow_run("v01.2.3"),
        ]
        for event in cases:
            with self.subTest(event=event), self.assertRaises(policy.PolicyError):
                policy.evaluate(base_env(), event, FakeGitHub())

    def test_rejects_existing_release_or_draft_and_nonincreasing_version(self):
        for releases, message in [
            ([("v1.2.3", False, False)], "already exists"),
            ([("v1.2.3", True, False)], "already exists"),
            ([("v1.2.4", False, False)], "higher"),
        ]:
            with self.subTest(releases=releases), self.assertRaisesRegex(policy.PolicyError, message):
                policy.evaluate(base_env(), workflow_run(), FakeGitHub(releases))

    def test_dispatch_is_rehearsal_only_and_notarize_defaults_false(self):
        event = {"inputs": {}}
        self.assertEqual(policy.evaluate(base_env("workflow_dispatch"), event, FakeGitHub()),
                         {"tag": "v0.0.1", "sign": False, "publish": False})
        event = {"inputs": {"tag": "v2.3.4", "sign": "true", "notarize": "false"}}
        self.assertEqual(policy.evaluate(base_env("workflow_dispatch"), event, FakeGitHub()),
                         {"tag": "v2.3.4", "sign": True, "publish": False})
        event = {"inputs": {"tag": "v2.3.4", "notarize": "true"}}
        self.assertEqual(policy.evaluate(base_env("workflow_dispatch"), event, FakeGitHub()),
                         {"tag": "v2.3.4", "sign": True, "publish": False})
        with self.assertRaisesRegex(policy.PolicyError, "true or false"):
            policy.evaluate(base_env("workflow_dispatch"), {"inputs": {"notarize": "yes"}}, FakeGitHub())

    def test_fail_closed_on_repo_ref_and_bad_event(self):
        for key, value, message in [
            ("GITHUB_REPOSITORY", "other/repo", "only in"),
            ("GITHUB_REF", "refs/tags/v1.2.3", "refs/heads/main"),
        ]:
            env = base_env()
            env[key] = value
            with self.subTest(key=key), self.assertRaisesRegex(policy.PolicyError, message):
                policy.evaluate(env, workflow_run(), FakeGitHub())
        with self.assertRaisesRegex(policy.PolicyError, "only workflow_run"):
            policy.evaluate(base_env("push"), {}, FakeGitHub())

    def test_filename_is_arm64_and_versioned(self):
        self.assertEqual(policy._filename("v1.2.3"), "Gaut-Disk-Map-1.2.3-macOS-arm64.zip")

    def test_main_writes_four_github_outputs(self):
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / "output"
            env = {"GITHUB_OUTPUT": str(output)}
            with mock.patch.dict(os.environ, env, clear=True), \
                    mock.patch.object(policy, "_read_event", return_value={}), \
                    mock.patch.object(policy, "evaluate", return_value={
                        "tag": "v1.2.3", "sign": True, "publish": False,
                    }):
                self.assertEqual(policy.main(), 0)
            self.assertEqual(output.read_text().splitlines(), [
                "tag=v1.2.3", "sign=true", "publish=false",
                "filename=Gaut-Disk-Map-1.2.3-macOS-arm64.zip",
            ])


if __name__ == "__main__":
    unittest.main()
