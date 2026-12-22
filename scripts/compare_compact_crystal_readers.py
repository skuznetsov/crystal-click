#!/usr/bin/env python3
"""Compare two release readers on the pinned parts without a local C++ build."""
import argparse
import json
import platform
from pathlib import Path

import compact_nested_read_rows as bench


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for field in ("baseline-crystal", "crystal", "fixtures", "scratch", "output"):
        parser.add_argument("--" + field, type=Path, required=True)
    parser.add_argument("--pairs", type=int, default=24)
    parser.add_argument("--samples", type=int, default=20)
    parser.add_argument("--reverse-layouts", action="store_true")
    args = parser.parse_args()
    bench.require(args.pairs >= 2 and args.pairs % 2 == 0 and 20 <= args.samples <= 10000,
                  "use an even number of process pairs and 20..10000 samples")
    bench.require(not args.output.exists(), "output already exists")
    binaries = {"baseline": args.baseline_crystal.resolve(), "crystal": args.crystal.resolve()}
    options = {name: argparse.Namespace(crystal=path, samples=args.samples, profile=False, scratch=args.scratch)
               for name, path in binaries.items()}
    hashes = {name: bench.digest(path) for name, path in binaries.items()}
    bench.require(hashes["baseline"] != hashes["crystal"], "expected two different reader binaries")
    orders = [list(options), list(reversed(options))]
    if args.reverse_layouts:
        orders.reverse()
    result = dict(driver_machine=platform.machine(), binary_sha256=hashes, orders=orders,
                  pairs=args.pairs, samples=args.samples, warmups=bench.WARMUPS, layouts={})
    for name, count in (reversed(bench.LAYOUTS.items()) if args.reverse_layouts else bench.LAYOUTS.items()):
        part, oracle, fingerprints = bench.layout_files(args.fixtures, name)
        for reader in options.values():
            bench.controls(reader, part, oracle, count, (bench.crystal,))
        series = {arm: [] for arm in options}
        for pair in range(args.pairs):
            for arm in orders[pair % 2]:
                series[arm].extend(bench.crystal(options[arm], part, oracle, count))
        bench.require(bench.layout_files(args.fixtures, name) == (part, oracle, fingerprints), "fixture changed")
        summary = {arm: bench.summarize(rows) for arm, rows in series.items()}
        print(name, "read_ms p50/p95", {arm: stats["read_ms"] for arm, stats in summary.items()}, flush=True)
        result["layouts"][name] = dict(sha256=fingerprints, samples=series, summary=summary)
    bench.require(hashes == {name: bench.digest(path) for name, path in binaries.items()}, "reader changed")
    with args.output.open("x") as output:
        json.dump(result, output, indent=2)
        output.write("\n")


if __name__ == "__main__":
    main()
