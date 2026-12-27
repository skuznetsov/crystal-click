#!/usr/bin/env python3
"""Compare checked Wide numeric readers and upstream readRows on matched parts."""

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path

import benchmark_wide_rowbinary as wide
import mergetree_types as matrix
from build_wide_direct import BASELINE, BASELINE_SRC, FLAGS, PROBE, sources, verify
from report_mergetree_types import NUMERIC_KEYS, ROOT

ARMS = ("base", "owned", "into", "cpp")
# Each arm occupies each position and each ordered pair occurs once per block.
WILLIAMS = (0, 1, 3, 2)
CONTROLS = [f"{arm}.{check}" for arm in ARMS for check in ("checksum", "oracle")]


def order(index):
    return [ARMS[(i + index) % len(ARMS)] for i in WILLIAMS]


def source_fingerprint():
    paths = [Path(__file__).resolve(), ROOT / "scripts/benchmark_wide_rowbinary.py",
             ROOT / "scripts/build_wide_direct.py", ROOT / "scripts/build_wide_rowbinary.py",
             ROOT / "scripts/mergetree_types.py", ROOT / "scripts/report_mergetree_types.py",
             ROOT / "scripts/mergetree_rowbinary_server.py", PROBE]
    return matrix.fingerprint([matrix.benchmark_fingerprint(), *(matrix.digest(p) for p in paths)])


def measure(args, meta, rows, granularity):
    part, oracle = matrix.checked_inputs(args.fixtures, meta)
    inputs = (meta, part, oracle, rows, granularity)
    result = {k: meta[k] for k in ("key", "layout", "sql_type", "definition", "bytes", "oracle")}
    result.update(files_sha256=matrix.fingerprint(meta["files"]),
                  controls=CONTROLS, rounds=[])
    for index in range(args.rounds):
        sequence = order(index)
        group = {"order": sequence}
        for arm in sequence:
            if arm == "cpp":
                reader, samples = wide.native(args, *inputs)
                matrix.require(reader == "readRows", "unexpected native reader")
            else:
                args.crystal = getattr(args, arm)
                reader, samples = matrix.crystal(args, *inputs)
                expected = "wide_numeric_into" if arm == "into" else "wide_numeric"
                matrix.require(reader == expected, f"unexpected reader for {arm}")
            matrix.require(len(samples) == args.samples, f"incomplete {arm} samples")
            group[arm] = samples
        result["rounds"].append(group)
    for arm in ARMS:
        if arm != "cpp":
            args.crystal = getattr(args, arm)
        matrix.controls(args, *inputs, wide.native if arm == "cpp" else matrix.crystal)
    matrix.checked_inputs(args.fixtures, meta)
    return result


def run(args):
    machine = matrix.host()
    matrix.require(args.warmups >= 0 and args.warmups % 6 == 0 and args.samples > 0 and args.samples % 6 == 0
                   and args.rounds > 0 and args.rounds % 4 == 0,
                   "use multiples of six warmups and samples, and positive multiples of four rounds")
    args.fixtures = args.fixtures.resolve(strict=True)
    spec_path = args.fixtures / "manifest.json"
    spec = json.loads(spec_path.read_text())
    matrix.check_counts(spec["rows"], spec["granularity"])
    matrix.require(not spec["failures"], "incomplete fixture set")
    builds = json.loads((args.build_dir / "builds.json").read_text())
    for arm in FLAGS:
        setattr(args, arm, args.build_dir / arm)
    binaries = {arm: getattr(args, arm).resolve(strict=True) for arm in ARMS}
    for arm, path in binaries.items():
        matrix.check_binary(path, machine["platform"])
        setattr(args, arm, path)
    hashes = {arm: matrix.digest(path) for arm, path in binaries.items()}
    matrix.require(len(set(hashes.values())) == len(ARMS), "expected four distinct executables")
    candidate_src = sources(ROOT)
    verify(builds, machine["platform"], candidate_src, hashes)
    matrix.require(builds["probe_sha256"] == matrix.digest(PROBE), "different benchmark programs")
    fingerprint = source_fingerprint()
    manifest_hash = matrix.digest(spec_path)
    report = dict(format=1, builds=builds, source=args.source, revision=matrix.SOURCE_REVISIONS[args.source],
                  baseline=BASELINE, baseline_src=BASELINE_SRC, candidate_src=candidate_src,
                  benchmark_sha256=fingerprint, host=machine,
                  binaries=hashes, fixtures_sha256=manifest_hash, rows=spec["rows"],
                  granularity=spec["granularity"], generator=spec["generator"],
                  generator_sha256=spec["generator_sha256"], warmups=args.warmups,
                  samples=args.samples, rounds=args.rounds, started=datetime.now(timezone.utc).isoformat(),
                  results=[])
    args.work = None
    for key in NUMERIC_KEYS:
        matches = [item for item in spec["fixtures"] if item["layout"] == "wide" and item["key"] == key]
        matrix.require(len(matches) == 1, f"expected one Wide fixture for {key}")
        meta = matches[0]
        matrix.require(meta["sql_type"] == matrix.REGISTRY[key].sql_type, f"wrong type for {key}")
        report["results"].append(measure(args, meta, spec["rows"], spec["granularity"]))
        print("OK", machine["platform"], args.source, spec["rows"], key, flush=True)
    matrix.require(hashes == {arm: matrix.digest(path) for arm, path in binaries.items()}
                   and fingerprint == source_fingerprint() and manifest_hash == matrix.digest(spec_path)
                   and candidate_src == sources(ROOT),
                   "benchmark inputs changed during measurement")
    report["finished"] = datetime.now(timezone.utc).isoformat()
    with args.output.open("x") as out:
        json.dump(report, out, separators=(",", ":"), allow_nan=False)
        out.write("\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("fixtures", "build-dir", "cpp", "output"):
        parser.add_argument("--" + name, required=True, type=Path)
    parser.add_argument("--source", required=True, choices=matrix.SOURCE_REVISIONS)
    parser.add_argument("--warmups", type=int, default=6)
    parser.add_argument("--samples", type=int, default=24)
    parser.add_argument("--rounds", type=int, default=4)
    run(parser.parse_args())


if __name__ == "__main__":
    main()
