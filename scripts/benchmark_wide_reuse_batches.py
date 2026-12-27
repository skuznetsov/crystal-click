#!/usr/bin/env python3
"""Measure complete UInt64 batches in a warm Crystal process."""

import argparse
import json
from pathlib import Path

import benchmark_wide_reuse as bench
import mergetree_types as matrix
from mergetree_types import digest, require

PROBE = bench.ROOT / "benchmarks/mergetree_wide_reuse_batches.cr"
SIZES = (1, 2, 4, 8, 16)


def validate(run, direct, check_source):
    cell = next(c for c in direct["results"] if c["key"] == "uint64")
    require(run["host"] == direct["host"] and run["compiler"] == direct["compiler"]
            and run["sdk_sha256"] == direct["sdk_sha256"] and run["oracle"] == cell["oracle"]
            and run["files_sha256"] == cell["files_sha256"] and run["flags"] == ["--release"],
            "different batch inputs")
    for field in ("probe_sha256", "binary_sha256"):
        value = run[field]
        require(isinstance(value, str) and len(value) == 64 and all(c in "0123456789abcdef" for c in value),
                "invalid batch fingerprint")
    if check_source:
        require(run["probe_sha256"] == digest(PROBE), "different batch probe")
    require([item["scans"] for item in run["results"]] == list(SIZES), "incomplete batch sizes")
    for item in run["results"]:
        require(item["warmups"] == 12 and len(item["pairs"]) == 60, "incomplete batch samples")
        for index, pair in enumerate(item["pairs"]):
            require(pair["first"] == bench.order(index)[0], "incorrect batch order")
            matrix.numeric(pair, ("fresh_ns", "retained_ns"), ())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("fixtures", "build-dir", "results"):
        parser.add_argument("--" + name, required=True, type=Path)
    args = parser.parse_args()
    machine = matrix.host()
    host = machine["platform"]
    direct = json.loads((args.results / f"reuse-{host}.json").read_text())
    root = args.fixtures.resolve(strict=True)
    require(digest(root / "manifest.json") == direct["fixtures_sha256"], "different batch manifest")
    spec = json.loads((root / "manifest.json").read_text())
    meta = next(f for f in spec["fixtures"] if f["key"] == "uint64" and f["layout"] == "wide")
    part, oracle = matrix.checked_inputs(root, meta)
    binary = args.build_dir / "batches"
    matrix.check_binary(binary, host)
    run = dict(host=machine, compiler=matrix.run_command(["crystal", "--version"]).strip(),
               sdk_sha256=bench.sources(bench.ROOT), flags=["--release"], probe_sha256=digest(PROBE),
               binary_sha256=digest(binary), files_sha256=matrix.fingerprint(meta["files"]), oracle=meta["oracle"])
    run["results"] = json.loads(matrix.run_command([binary, part, oracle]))
    validate(run, direct, True)
    matrix.checked_inputs(root, meta)
    require(digest(binary) == run["binary_sha256"], "batch binary changed")
    with (args.results / f"batches-{host}.json").open("x") as output:
        json.dump(run, output, separators=(",", ":"), allow_nan=False)
        output.write("\n")


if __name__ == "__main__":
    main()
