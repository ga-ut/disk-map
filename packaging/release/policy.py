#!/usr/bin/env python3
"""Fail-closed release request policy for the Gaut Disk Map workflow."""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from check_bundle import BundleError, parse_tag


REPOSITORY = "ga-ut/disk-map"
API = f"repos/{REPOSITORY}"


class PolicyError(Exception):
    pass


def _api(path: str, *args: str) -> str:
    try:
        result = subprocess.run(
            ["gh", "api", *args, path], check=True, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
    except (OSError, subprocess.CalledProcessError) as exc:
        detail = getattr(exc, "stderr", "") or str(exc)
        raise PolicyError(f"GitHub API request failed: {detail.strip()}") from exc
    return result.stdout


def _tag_sha(tag: str, api) -> str:
    """Resolve lightweight or annotated tag refs, including nested annotated tags."""
    name = tag.removeprefix("refs/tags/")
    if name != tag:
        raise PolicyError("tag must be a short tag name")
    try:
        ref = json.loads(api(f"{API}/git/ref/tags/{name}"))
        obj = ref["object"]
        for _ in range(8):
            if obj["type"] == "commit":
                return obj["sha"]
            if obj["type"] != "tag":
                break
            annotated = json.loads(api(f"{API}/git/tags/{obj['sha']}"))
            obj = annotated["object"]
    except (KeyError, TypeError, ValueError) as exc:
        raise PolicyError(f"cannot resolve live tag {tag}") from exc
    raise PolicyError(f"tag {tag} does not resolve to a commit")


def _releases(api) -> list[tuple[str, bool, bool]]:
    # gh --paginate emits one TSV row per release; authenticated reads include drafts.
    raw = api(
        f"{API}/releases",
        "--paginate",
        "--jq",
        ".[] | [.tag_name, (.draft|tostring), (.prerelease|tostring)] | @tsv",
    )
    rows: list[tuple[str, bool, bool]] = []
    for line in raw.splitlines():
        fields = line.split("\t")
        if len(fields) != 3 or fields[1] not in ("true", "false") or fields[2] not in ("true", "false"):
            raise PolicyError("GitHub releases API returned an invalid row")
        rows.append((fields[0], fields[1] == "true", fields[2] == "true"))
    return rows


def _read_event() -> dict:
    path = os.environ.get("GITHUB_EVENT_PATH")
    if not path:
        raise PolicyError("GITHUB_EVENT_PATH is required")
    try:
        with open(path, encoding="utf-8") as file:
            event = json.load(file)
    except (OSError, json.JSONDecodeError) as exc:
        raise PolicyError(f"cannot read GitHub event payload: {exc}") from exc
    if not isinstance(event, dict):
        raise PolicyError("GitHub event payload must be an object")
    return event


def _bool_input(value: object, name: str, default: bool = False) -> bool:
    if value is None or value == "":
        return default
    if value is True or value == "true":
        return True
    if value is False or value == "false":
        return False
    raise PolicyError(f"workflow_dispatch input {name} must be true or false")


def evaluate(env: dict[str, str], event: dict, api=_api) -> dict[str, object]:
    if env.get("GITHUB_REPOSITORY") != REPOSITORY:
        raise PolicyError(f"workflow must run only in {REPOSITORY}")
    if env.get("GITHUB_REF") != "refs/heads/main":
        raise PolicyError("workflow must run from refs/heads/main")
    sha = env.get("GITHUB_SHA", "")
    if not sha:
        raise PolicyError("GITHUB_SHA is required")
    live_main = json.loads(api(f"{API}/commits/main"))["sha"]
    if live_main != sha:
        raise PolicyError("GITHUB_SHA is not the current live main commit")

    event_name = env.get("GITHUB_EVENT_NAME")
    if event_name == "workflow_dispatch":
        inputs = event.get("inputs") or {}
        if not isinstance(inputs, dict):
            raise PolicyError("workflow_dispatch inputs must be an object")
        tag = inputs.get("tag") or "v0.0.1"  # predictable rehearsal version; no tag is required
        try:
            parse_tag(tag)
        except (BundleError, TypeError) as exc:
            raise PolicyError(f"invalid rehearsal tag: {tag!r}") from exc
        notarize = _bool_input(inputs.get("notarize"), "notarize", False)
        sign = _bool_input(inputs.get("sign"), "sign", False)
        return {"tag": tag, "sign": sign or notarize, "publish": False}

    if event_name != "workflow_run":
        raise PolicyError("only workflow_run and workflow_dispatch events are accepted")
    run = event.get("workflow_run")
    repository = event.get("repository")
    if not isinstance(run, dict) or not isinstance(repository, dict):
        raise PolicyError("workflow_run payload is incomplete")
    if run.get("path") != ".github/workflows/release-tag.yml":
        raise PolicyError("request must come from release-tag.yml")
    if run.get("name") != "Disk Map release request":
        raise PolicyError("release request workflow name does not match")
    if run.get("event") != "push" or run.get("conclusion") != "success":
        raise PolicyError("release request must be a successful push workflow")
    upstream = run.get("head_repository")
    repository_id = repository.get("id")
    upstream_id = upstream.get("id") if isinstance(upstream, dict) else None
    if not repository_id or upstream_id != repository_id:
        raise PolicyError("release request must come from the upstream repository")
    if run.get("head_sha") != sha:
        raise PolicyError("release request head SHA must equal current main SHA")
    tag = run.get("head_branch")
    try:
        parse_tag(tag)
    except (BundleError, TypeError) as exc:
        raise PolicyError("release request head_branch must be a valid vMAJOR.MINOR.PATCH tag") from exc
    if _tag_sha(tag, api) != sha:
        raise PolicyError("live release tag does not point to current main SHA")

    releases = _releases(api)
    for existing, _draft, _prerelease in releases:
        if existing == tag:
            raise PolicyError(f"release or draft already exists for {tag}")
    stable_versions = []
    for existing, draft, prerelease in releases:
        if not draft and not prerelease:
            try:
                stable_versions.append(parse_tag(existing))
            except BundleError as exc:
                raise PolicyError(f"published stable release has invalid tag {existing!r}") from exc
    if stable_versions and parse_tag(tag) <= max(stable_versions):
        raise PolicyError("release version must be higher than the latest stable release")
    return {"tag": tag, "sign": True, "publish": True}


def _filename(tag: str) -> str:
    major, minor, patch = parse_tag(tag)
    return f"Gaut-Disk-Map-{major}.{minor}.{patch}-macOS-arm64.zip"


def main() -> int:
    try:
        result = evaluate(dict(os.environ), _read_event())
        lines = [
            f"tag={result['tag']}",
            f"sign={str(result['sign']).lower()}",
            f"publish={str(result['publish']).lower()}",
            f"filename={_filename(str(result['tag']))}",
        ]
        output = os.environ.get("GITHUB_OUTPUT")
        if not output:
            raise PolicyError("GITHUB_OUTPUT is required")
        with open(output, "a", encoding="utf-8") as file:
            file.write("\n".join(lines) + "\n")
        return 0
    except (PolicyError, KeyError, ValueError, TypeError) as exc:
        print(f"release policy: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
