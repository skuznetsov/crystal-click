#!/usr/bin/env python3
"""Build and label the checked Wide readers from pinned baseline and current sources."""
import argparse
import json
import os
from pathlib import Path
import subprocess

from build_wide_rowbinary import ROOT, sources
from mergetree_types import check_binary, digest, host, require, run_command

BASELINE = "86c52fa56e0342cf6bfd3a13db8156ce0a77c8e1"
BASELINE_SRC = "03c23112f1d8253d110311669ac7672568132bd91c24f0a0b0980e5a15f912a7"
PROBE = ROOT / "benchmarks/mergetree_wide_direct.cr"
FLAGS = {"base": ["--release"], "owned": ["--release"], "into": ["--release", "-Dwide_numeric_into"]}


def verify(record, platform, candidate, hashes):
    require(record["flags"] == FLAGS and record["platform"] == platform
            and record["compiler"].startswith("Crystal ") and record["baseline"] == BASELINE
            and set(record["builds"]) == set(FLAGS), "unexpected Wide build settings")
    for arm in FLAGS:
        sdk = BASELINE_SRC if arm == "base" else candidate
        require(record["builds"][arm] == dict(sdk=sdk, sha256=hashes[arm]),
                f"binary or source mismatch for {arm}")


def build(baseline, output):
    probe_hash = digest(PROBE)
    candidate = sources(ROOT)
    output.mkdir(parents=True, exist_ok=False)
    record = dict(flags=FLAGS, compiler=run_command(["crystal", "--version"]).strip(),
                  baseline=BASELINE, platform=host()["platform"], probe_sha256=probe_hash, builds={})
    for arm in FLAGS:
        root, sdk = (baseline, BASELINE_SRC) if arm == "base" else (ROOT, candidate)
        binary = output / arm
        require(sources(root) == sdk and digest(PROBE) == probe_hash,
                f"unexpected source tree for {arm}")
        print(f"Building {arm}", flush=True)
        # Resolve the same probe against exactly one SDK tree in each build.
        path = run_command(["crystal", "env", "CRYSTAL_PATH"], cwd=root).strip()
        env = dict(os.environ, CRYSTAL_PATH=str(root / "src") + os.pathsep + path)
        subprocess.run(["crystal", "build", *FLAGS[arm], PROBE, "-o", binary], env=env, check=True, cwd=root)
        check_binary(binary, record["platform"])
        require(sources(root) == sdk and digest(PROBE) == probe_hash,
                "sources changed during build")
        record["builds"][arm] = dict(sdk=sdk, sha256=digest(binary))
    (output / "builds.json").write_text(json.dumps(record, indent=2, sort_keys=True) + "\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline-root", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    args = parser.parse_args()
    build(args.baseline_root.resolve(strict=True), args.output.resolve())
