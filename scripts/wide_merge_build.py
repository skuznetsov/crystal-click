#!/usr/bin/env python3
"""Build a native ClickHouse 27.1 MergeTree merge and concurrent-reader probe."""

import argparse
import json
from pathlib import Path
import subprocess

import mergetree_types as matrix
from wide_phase_build import compile_one, link_command, run


ROOT = Path(__file__).resolve().parents[1]
HARNESS = ROOT / "benchmarks/clickhouse_read_rows/wide_merge.cpp"


def build(ch: Path, build_dir: Path, out: Path):
    revision = matrix.SOURCE_REVISIONS["27.1"]
    matrix.require(run(ch, "git", "rev-parse", "HEAD").strip() == revision,
                   "wrong ClickHouse 27.1 source revision")
    matrix.require(not run(ch, "git", "status", "--porcelain", "--untracked-files=no", "--ignore-submodules=none").strip(),
                   "use a clean pinned ClickHouse checkout")
    cache = (build_dir / "CMakeCache.txt").read_text().splitlines()
    source_root = next(line.split("=", 1)[1] for line in cache if line.startswith("CMAKE_HOME_DIRECTORY:"))
    matrix.require(Path(source_root).resolve() == ch and "CMAKE_BUILD_TYPE:STRING=Release" in cache,
                   "wrong ClickHouse 27.1 Release build tree")
    commands = run(build_dir, "ninja", "-t", "commands", "clickhouse-read-rows").splitlines()
    matrix.require(not any("CLICKHOUSE_READ_ROWS_PROFILE=1" in line for line in commands),
                   "use unprofiled ClickHouse objects")
    out.mkdir(parents=True, exist_ok=False)
    source = HARNESS.read_text()
    obj = compile_one(commands, build_dir, out, "read_rows.cpp", source)
    subprocess.run(link_command(commands, out, [obj]), cwd=build_dir, check=True)
    binary = out / "clickhouse-read-rows"
    target = out / "clickhouse-wide-merge"
    binary.rename(target)
    record = dict(revision=revision, harness=matrix.fingerprint(source), binary=matrix.digest(target),
                  measurements="StorageMergeTree::optimize(final=true), exact native merge output, and concurrent readRows scans")
    (out / "build.json").write_text(json.dumps(record, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", type=Path, required=True)
    parser.add_argument("--build-dir", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    build(args.clickhouse.resolve(strict=True), args.build_dir.resolve(strict=True), args.output.resolve())


if __name__ == "__main__":
    main()
