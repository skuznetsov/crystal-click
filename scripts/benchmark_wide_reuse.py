#!/usr/bin/env python3
"""Paired benchmark for fresh and retained checked Wide numeric readers."""

import argparse
from datetime import datetime, timezone
import json
import math
import os
from pathlib import Path
import statistics
import subprocess

import mergetree_types as matrix
from build_wide_rowbinary import sources
from mergetree_types import digest, fingerprint, require
from report_mergetree_types import NUMERIC_KEYS, ROOT

PROBE = ROOT / "benchmarks/mergetree_wide_reuse.cr"
ARMS = ("fresh", "retained")
CONTROLS = [f"{arm}.{check}" for arm in ARMS for check in ("checksum", "oracle")]
ROWS = 65536
DEFAULT_ROUNDS, DEFAULT_WARMUPS, DEFAULT_SAMPLES = 12, 12, 48

BASELINE = {
    "arm": "fresh",
    "api": "CrystalClick::WidePart.open_primitive_numeric_columns",
    "open_cadence": "once per scan",
    "checksums": "verify_data_checksums=true on each open",
}
CANDIDATE = {
    "arm": "retained",
    "api": "CrystalClick::WidePart.open_reusable_numeric",
    "open_cadence": "once per process",
    "checksums": "source stat guard and touched-frame checks on each read",
}


def order(index):
    return list(ARMS if index % 2 == 0 else reversed(ARMS))


def source_fingerprint():
    paths = [
        PROBE,
        Path(__file__).resolve(),
        ROOT / "scripts/build_wide_rowbinary.py",
        ROOT / "scripts/mergetree_types.py",
        ROOT / "scripts/report_mergetree_types.py",
    ]
    return fingerprint([matrix.benchmark_fingerprint(), *(digest(path) for path in paths)])


def build(build_dir):
    build_dir = build_dir.resolve()
    build_dir.mkdir(parents=True, exist_ok=False)
    sdk_sha256 = sources(ROOT)
    benchmark_sha256 = source_fingerprint()
    probe_sha256 = digest(PROBE)
    platform = matrix.host()["platform"]
    binary = build_dir / "probe"
    library_path = matrix.run_command(["crystal", "env", "CRYSTAL_PATH"], cwd=ROOT).strip()
    env = dict(os.environ)
    env["CRYSTAL_PATH"] = str(ROOT / "src") + os.pathsep + library_path
    subprocess.run(["crystal", "build", "--release", PROBE, "-o", binary], cwd=ROOT, env=env, check=True)
    matrix.check_binary(binary, platform)
    require(sources(ROOT) == sdk_sha256 and source_fingerprint() == benchmark_sha256
            and digest(PROBE) == probe_sha256, "sources changed during build")
    record = {
        "compiler": matrix.run_command(["crystal", "--version"]).strip(),
        "platform": platform,
        "flags": ["--release"],
        "sdk_sha256": sdk_sha256,
        "benchmark_sha256": benchmark_sha256,
        "probe_sha256": probe_sha256,
        "binary_sha256": digest(binary),
        "baseline": BASELINE,
        "candidate": CANDIDATE,
    }
    (build_dir / "build.json").write_text(json.dumps(record, indent=2) + "\n")


def check_sample(sample, arm):
    matrix.numeric(
        sample,
        ("read_ns", "iteration_ns", "heap_bytes"),
        ("open_ns", "verify_ns", "allocated_bytes", "gc_cycles", "iteration_bytes", "iteration_gc"),
    )
    require(sample["iteration_ns"] >= sample["open_ns"] + sample["read_ns"] + sample["verify_ns"],
            "iteration interval does not contain open, read, and verification")
    require(sample["iteration_bytes"] >= sample["allocated_bytes"]
            and sample["iteration_gc"] >= sample["gc_cycles"], "inconsistent iteration counters")
    if arm == "fresh":
        require(sample["open_ns"] > 0, "fresh reader did not report a positive open interval")
    else:
        require(sample["open_ns"] == 0, "retained reader reopened during a scan")


def check_run(run, arm, meta, sample_count):
    require(run["reader"] == arm and run["sink"] == "preallocated_exact_slice"
            and run["rows"] == ROWS and run["bytes"] == meta["bytes"] and run["marks"] == 1
            and run["type_id"] == meta["key"] and run["sql_type"] == meta["sql_type"]
            and run["marks"] > 0, "reader signature mismatch")
    matrix.numeric(run, ("cpu_ns", "process_wall_ns", "initial_heap"),
                   ("setup_ns", "setup_allocated_bytes", "setup_gc_cycles"))
    require(len(run["samples"]) == sample_count, "incomplete timed scan set")
    if arm == "fresh":
        require(run["setup_ns"] == run["setup_allocated_bytes"] == run["setup_gc_cycles"] == 0,
                "fresh reader reports one-shot setup")
    else:
        require(run["setup_ns"] > 0, "retained setup interval must be positive")
    for sample in run["samples"]:
        check_sample(sample, arm)
    require(run["process_wall_ns"] >= sum(sample["iteration_ns"] for sample in run["samples"]),
            "process wall time is shorter than its measured scan intervals")


def amortization(fresh, retained):
    fresh_p50 = statistics.median(sample["open_ns"] + sample["read_ns"] for sample in fresh["samples"])
    retained_p50 = statistics.median(sample["read_ns"] for sample in retained["samples"])
    saved = fresh_p50 - retained_p50
    break_even = math.ceil(retained["setup_ns"] / saved) if saved > 0 else None
    return {
        "model": "retained_setup_ns + scans * p50_read_ns; fresh p50 includes open_ns",
        "fresh_p50_open_read_ns": fresh_p50,
        "retained_p50_read_ns": retained_p50,
        "retained_setup_ns": retained["setup_ns"],
        "p50_saved_per_scan_ns": saved,
        "break_even_scans": break_even,
    }


def check_cell(cell, rounds, samples):
    require(cell["controls"] == CONTROLS and len(cell["rounds"]) == rounds,
            "missing controls or paired rounds")
    for index, group in enumerate(cell["rounds"]):
        require(group["order"] == order(index)
                and set(group) == {"order", *ARMS, "amortization"}, "wrong paired order")
        for arm in ARMS:
            check_run(group[arm], arm, cell, samples)
        require(group["amortization"] == amortization(group["fresh"], group["retained"]),
                "inconsistent amortization estimate")


def crystal(args, meta, part, oracle, arm, warmups=None, samples=None, reject=None):
    warmups = 0 if reject else args.warmups if warmups is None else warmups
    samples = 1 if reject else args.samples if samples is None else samples
    command = [str(args.crystal), str(part), "v", str(oracle), str(ROWS), str(warmups),
               str(samples), meta["key"], arm]
    output = matrix.run_command(command, reject=reject)
    if reject:
        return
    result = json.loads(output)
    require(result["reader"] == arm and result["sink"] == "preallocated_exact_slice"
            and result["rows"] == ROWS and result["bytes"] == meta["bytes"]
            and result["type_id"] == meta["key"] and result["sql_type"] == meta["sql_type"]
            and len(result["samples"]) == samples, "Crystal reader signature mismatch")
    for sample in result["samples"]:
        check_sample(sample, arm)
    return result


def control_reader(arm):
    def reject_control(args, meta, part, oracle, rows, granularity, reject):
        require(rows == ROWS and granularity == ROWS, "unexpected control fixture shape")
        return crystal(args, meta, part, oracle, arm, reject=reject)

    return reject_control


def measure(args, meta):
    part, oracle = matrix.checked_inputs(args.fixtures, meta)
    cell = {key: meta[key] for key in ("key", "layout", "sql_type", "definition", "bytes", "oracle")}
    cell.update(files_sha256=fingerprint(meta["files"]), controls=[], rounds=[])
    for index in range(args.rounds):
        group = {"order": order(index)}
        for arm in group["order"]:
            group[arm] = crystal(args, meta, part, oracle, arm)
        for arm in ARMS:
            check_run(group[arm], arm, cell, args.samples)
        group["amortization"] = amortization(group["fresh"], group["retained"])
        cell["rounds"].append(group)
    for arm in ARMS:
        matrix.controls(args, meta, part, oracle, ROWS, ROWS, control_reader(arm))
    matrix.checked_inputs(args.fixtures, meta)
    cell["controls"] = list(CONTROLS)
    check_cell(cell, args.rounds, args.samples)
    return cell


def run(args):
    require(args.rounds > 0 and args.warmups >= 0 and args.samples > 0,
            "rounds and samples must be positive; warmups must be nonnegative")
    machine = matrix.host()
    require(machine["platform"] == args.expect_host and not args.output.exists(), "wrong host or output exists")
    args.fixtures = args.fixtures.resolve(strict=True)
    args.build_dir = args.build_dir.resolve(strict=True)
    args.work = args.build_dir
    manifest = args.fixtures / "manifest.json"
    manifest_sha256 = digest(manifest)
    spec = json.loads(manifest.read_text())
    require(not spec["failures"] and spec["rows"] == spec["granularity"] == ROWS,
            "expected one complete Wide mark")
    wide = [item for item in spec["fixtures"] if item["layout"] == "wide"]
    require(len(wide) == len(NUMERIC_KEYS) and {item["key"] for item in wide} == set(NUMERIC_KEYS),
            "expected all ten Wide numeric fixtures")
    by_key = {item["key"]: item for item in wide}
    require(len(by_key) == len(wide), "duplicate Wide numeric fixture")

    args.crystal = (args.build_dir / "probe").resolve(strict=True)
    build_record = json.loads((args.build_dir / "build.json").read_text())
    matrix.check_binary(args.crystal, args.expect_host)
    binary_sha256 = digest(args.crystal)
    sdk_sha256, benchmark_sha256 = sources(ROOT), source_fingerprint()
    require(build_record["platform"] == args.expect_host and build_record["flags"] == ["--release"]
            and build_record["compiler"].startswith("Crystal ") and build_record["sdk_sha256"] == sdk_sha256
            and build_record["benchmark_sha256"] == benchmark_sha256
            and build_record["baseline"] == BASELINE and build_record["candidate"] == CANDIDATE
            and build_record["probe_sha256"] == digest(PROBE) and build_record["binary_sha256"] == binary_sha256,
            "wrong or stale Crystal build")

    report = {
        "format": 1,
        "benchmark": "mergetree_wide_reuse",
        "host": machine,
        "compiler": build_record["compiler"],
        "baseline": BASELINE,
        "candidate": CANDIDATE,
        "build": build_record,
        "sdk_sha256": sdk_sha256,
        "benchmark_sha256": benchmark_sha256,
        "binaries": {"crystal": binary_sha256},
        "fixtures_sha256": manifest_sha256,
        "rows": spec["rows"],
        "granularity": spec["granularity"],
        "rounds": args.rounds,
        "warmups": args.warmups,
        "samples": args.samples,
        "generator": spec["generator"],
        "generator_sha256": spec["generator_sha256"],
        "started": datetime.now(timezone.utc).isoformat(),
        "results": [],
    }
    for key in NUMERIC_KEYS:
        meta = by_key[key]
        require(meta["sql_type"] == matrix.REGISTRY[key].sql_type, f"unexpected type for {key}")
        report["results"].append(measure(args, meta))
        print("OK", args.expect_host, key, flush=True)
    require(digest(manifest) == manifest_sha256 and sources(ROOT) == sdk_sha256
            and source_fingerprint() == benchmark_sha256 and digest(args.crystal) == binary_sha256,
            "benchmark inputs changed during measurement")
    report["finished"] = datetime.now(timezone.utc).isoformat()
    with args.output.open("x") as stream:
        json.dump(report, stream, separators=(",", ":"), allow_nan=False)
        stream.write("\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    build_command = commands.add_parser("build")
    build_command.add_argument("--build-dir", required=True, type=Path)
    scan = commands.add_parser("run")
    for name in ("fixtures", "build-dir", "output"):
        scan.add_argument("--" + name, required=True, type=Path)
    scan.add_argument("--expect-host", required=True, choices=matrix.HOSTS.values())
    scan.add_argument("--rounds", type=int, default=DEFAULT_ROUNDS)
    scan.add_argument("--warmups", type=int, default=DEFAULT_WARMUPS)
    scan.add_argument("--samples", type=int, default=DEFAULT_SAMPLES)
    args = parser.parse_args()
    if args.action == "build":
        build(args.build_dir)
    else:
        run(args)


if __name__ == "__main__":
    main()
