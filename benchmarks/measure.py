#!/usr/bin/env python3
"""Local macOS benchmark. stdout contains only aggregate statistics."""
import argparse
import json
import os
from pathlib import Path
import re
import statistics
import subprocess
import tempfile
import time


def summary(samples):
    return {"n": len(samples), "median_ms": round(statistics.median(samples), 2),
            "min_ms": round(min(samples), 2), "max_ms": round(max(samples), 2)}


def timed(command, env, memory=False):
    if memory:
        command = ["/usr/bin/time", "-l", *command]
    start = time.perf_counter_ns()
    proc = subprocess.run(command, env=env, capture_output=True)
    elapsed = (time.perf_counter_ns() - start) / 1_000_000
    if proc.returncode:
        raise RuntimeError(f"benchmark command failed (exit {proc.returncode})")
    peak = None
    if memory:
        peak = int(re.search(rb"(\d+)\s+maximum resident set size", proc.stderr)[1])
    return proc.stdout, elapsed, peak


def fixture(root):
    demo = root / "demo"
    demo.mkdir(parents=True)
    (demo / "single.txt").write_bytes(b"A" * 8192)
    os.link(demo / "single.txt", demo / "alias.txt")
    (demo / "two\nlines.txt").write_text("two lines")
    for i in range(120):
        shard = root / f"shard-{i:03}"
        shard.mkdir()
        for j in range(200):
            (shard / f"sample-{j:03}.txt").touch()


def measure(binary, root, cache, is_home, subtree=None):
    env = {"PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
           "FSQ_CACHE": str(cache), "FSQ_ROOTS": str(root),
           "FSQ_MEMORY_LIMIT": "1GB", "FSQ_BUILD_THREADS": "4"}

    def run(args, memory=False):
        return timed([str(binary), *args], env, memory)

    def repeat(args):
        run(args)
        return summary([run(args)[1] for _ in range(7)])

    if subtree is not None:
        run(["index", "--json"])
        index = cache / "index.parquet"
        subtree_entries = len(list(subtree.rglob("*"))) + 1
        index_bytes = index.stat().st_size
        return {"mode": "home-partial", "subtree_entries": subtree_entries,
                "index_bytes": index_bytes,
                "partial": repeat(["index", str(subtree), "--json"])}

    builds, peaks, counts, errors = [], [], [], []
    for _ in range(3):
        output, ms, rss = run(["index", "--json"], True)
        meta = json.loads(output)
        builds.append(ms)
        peaks.append(rss)
        counts.append(meta["entries"])
        errors.append(meta["unreadable"])

    result = {"mode": "home" if is_home else "fixture", "entries": counts,
              "unreadable": errors, "full": summary(builds),
              "full_runs_ms": [round(v, 2) for v in builds], "peak_rss_bytes": max(peaks)}
    result["big"] = repeat(["big", str(root), "--json", "--limit", "5"])
    if is_home:
        result["locate"] = repeat(["locate", "-n", r"^Package\.swift$", "-t", "f", "--json", "--limit", "5"])
        return result

    result["partial"] = repeat(["index", str(root / "shard-000"), "--json"])
    query = ["locate", "-n", r"^sample-007\.txt$", "-t", "f", "-s", "path", "--json", "--limit", "200"]
    native = ["/usr/bin/find", str(root), "-type", "f", "-name", "sample-007.txt", "-print0"]

    def indexed(data):
        return sorted(row["path"] for row in map(json.loads, data.splitlines()))

    def direct(data):
        return sorted(map(os.fsdecode, filter(None, data.split(b"\0"))))

    expected = direct(timed(native, env)[0])
    if len(expected) != 120 or indexed(run(query)[0]) != expected:
        raise RuntimeError("query paths differ")
    fsq_times, find_times = [], []
    for i in range(7):
        for name in (("fsq", "find") if i % 2 == 0 else ("find", "fsq")):
            if name == "fsq":
                data, ms, _ = run(query)
                paths = indexed(data)
                fsq_times.append(ms)
            else:
                data, ms, _ = timed(native, env)
                paths = direct(data)
                find_times.append(ms)
            if paths != expected:
                raise RuntimeError("query paths changed")
    result.update(locate=summary(fsq_times), find=summary(find_times), matched=len(expected))
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--home", action="store_true", help="measure readable home metadata")
    parser.add_argument("--subtree", type=Path, help="with --home, seed once and time updates of this directory")
    args = parser.parse_args()
    subtree = args.subtree.resolve() if args.subtree else None
    if subtree and (not args.home or not subtree.is_dir() or Path.home().resolve() not in subtree.parents):
        parser.error("--subtree requires --home and an existing directory below the home root")
    with tempfile.TemporaryDirectory(prefix="gaut-fsq-bench-", dir="/private/tmp") as scratch:
        workspace = Path(scratch)
        root = Path.home().resolve() if args.home else workspace / "fixture"
        if not args.home:
            fixture(root)
        result = measure(args.binary.resolve(), root, workspace / "cache", args.home, subtree)
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
