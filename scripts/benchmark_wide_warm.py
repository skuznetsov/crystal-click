#!/usr/bin/env python3
"""Compare repeated checked WidePart reads with native ClickHouse 27.1 readRows."""
import argparse
from datetime import datetime, timezone
from functools import partial
import json
import os
from pathlib import Path
import tempfile

import benchmark_wide_first_use as cache
import benchmark_wide_ownership as ownership
import benchmark_wide_reuse as reuse
import mergetree_types as matrix
from mergetree_types import digest, fingerprint, numeric, require
from report_mergetree_types import NUMERIC_KEYS, ROOT
import wide_warm_build as cpp

ARMS = ("retained", "warm", "same_reader", "writers")
CONTROLS = [f"{arm}.{check}" for arm in ARMS for check in ("checksum", "oracle")]
ROWS, ROUNDS, WARMUPS, SAMPLES = reuse.ROWS, 12, 12, 48
GENERATORS = ("27.1.1.2425", "26.12.3.7")
REVISION = matrix.SOURCE_REVISIONS["27.1"]
# Make per-process invariants explicit and keep every counter, including warmup misses.
COMMON = ("version", "source_revision", "rows", "worker_marks", "effective_workers", "rowbinary_bytes",
          "rowbinary_file", "checksum_on_read_policy", "matrix_reuse", "mark_cache_mode", "verify_bytes")


def order(index):
    # Three Williams blocks balance position and immediate predecessors.
    return [ARMS[(index + offset) % 4] for offset in (0, 1, 3, 2)]


def measurement():
    return fingerprint([reuse.source_fingerprint(), cache.measurement("cache"), digest(Path(__file__)),
                        digest(Path(cpp.__file__)), digest(ROOT / "scripts/benchmark_wide_rowbinary.py"),
                        digest(ROOT / "scripts/compact_nested_read_rows.py")])


def check_native(run, arm, size):
    common = run["common"]
    matrix.check_native_revision(common, "27.1")
    require(set(common) == set(COMMON) and common["verify_bytes"] is (arm != "writers")
            and common["worker_marks"] == [[0]] and common["effective_workers"] == 1
            and common["rows"] == ROWS and common["rowbinary_bytes"] == size
            and common["rowbinary_file"] == "rowbinary.bin" and common["checksum_on_read_policy"] == "enabled"
            and common["mark_cache_mode"] == "warm", "wrong native read contract")
    ownership.check_reuse(common["matrix_reuse"], size)
    require(len(run["scans"]) == WARMUPS + SAMPLES, "incomplete native process")
    for i, scan in enumerate(run["scans"]):
        require(not set(common).intersection(scan) and not {"profile", "wide_phases", "native_read_requested_bytes"}
                .intersection(scan), "unexpected override or profiling")
        numeric(scan, ("read_ns",), ("prepare_ns", "write_ns", "blocks", "decoded_bytes", "fd_reads"))
        reused = arm == "same_reader" and i > 0
        require(scan["reader_reused"] is reused and (scan["prepare_ns"] == 0) == reused,
                "wrong reader lifetime")
        if reused:
            fields = ("mark_cache_hits", "mark_cache_misses", "mark_cache_files")
            numeric(scan, (), fields)
            require(not any(scan[k] for k in fields), "retained C++ reader visited MarkCache")
        else:
            cache.cache_events({**common, **scan}, "warm", i)
        # The one-frame part can stay fully decoded in the same reader.
        decoded = 0 if reused and size == 65536 else size
        require(scan["decoded_bytes"] == decoded and scan["blocks"] * 65536 == decoded,
                "unexpected decoded volume")
        if arm == "writers":
            ownership.wide.check_writer(scan, i)
        else:
            require(scan["write_ns"] == 0 and "write_comparison" not in scan, "unexpected serialization")


def native(args, meta, part, oracle, rows, granularity, reject=None, *, arm):
    count = 1 if reject else WARMUPS + SAMPLES
    with tempfile.TemporaryDirectory() as work:
        cmd = [args.cpp, "--mark-cache", "warm", "--part", part, "--layout", "wide", "--schema", "matrix",
               "--type", meta["sql_type"], "--marks", "0", "--mark-rows", str(granularity), "--workers", "1",
               "--oracle", oracle, "--work-dir", work, "--matrix-write-compare", "1", "--matrix-reuse-column", "1"]
        if arm != "writers":
            cmd.extend(["--verify-bytes", "1"])
        if arm == "same_reader":
            cmd.extend(["--keep-reader", "1"])
        output = matrix.run_command(cmd, stdin=b"scan\n" * count + b"quit\n", reject=reject)
        if reject:
            return
        lines = output.splitlines()
        require(len(lines) == count + 1 and lines[0] == "READY", "incomplete native output")
        require((Path(work) / "rowbinary.bin").read_bytes() == oracle.read_bytes(), "bad C++ export")
        scans = [json.loads(line) for line in lines[1:]]
        common = {k: scans[0][k] for k in COMMON}
        for scan in scans:
            require({k: scan.pop(k) for k in COMMON} == common, "native signature or output storage changed")
        run = dict(common=common, scans=scans)
        check_native(run, arm, meta["bytes"])
        return run


def check_cell(cell):
    require(cell["controls"] == CONTROLS and len(cell["rounds"]) == ROUNDS, "missing controls or rounds")
    for i, group in enumerate(cell["rounds"]):
        require(set(group) == {"order", *ARMS} and group["order"] == order(i), "wrong arm order")
        reuse.check_run(group["retained"], "retained", cell, SAMPLES)
        for arm in ARMS[1:]:
            check_native(group[arm], arm, cell["bytes"])


def measure(args, meta):
    part, oracle = matrix.checked_inputs(args.fixtures, meta)
    call = args, meta, part, oracle, ROWS, ROWS
    cell = {k: meta[k] for k in ("key", "layout", "sql_type", "definition", "bytes", "oracle")}
    cell.update(files_sha256=fingerprint(meta["files"]), rounds=[], controls=[])
    for i in range(ROUNDS):
        group = {"order": order(i)}
        for arm in group["order"]:
            if arm == "retained":
                group[arm] = reuse.crystal(args, meta, part, oracle, arm, WARMUPS, SAMPLES)
            else:
                group[arm] = native(*call, arm=arm)
        cell["rounds"].append(group)
    for arm in ARMS:
        reader = reuse.control_reader(arm) if arm == "retained" else partial(native, arm=arm)
        matrix.controls(*call, reader)
    matrix.checked_inputs(args.fixtures, meta)
    cell["controls"] = list(CONTROLS)
    check_cell(cell)
    return cell


def run(args):
    args.work = None
    machine = matrix.host()
    host = machine["platform"]
    cpus = sorted(os.sched_getaffinity(0)) if host == "linux-x86_64" else None
    require(host == args.expect_host and (cpus is None or len(cpus) == 1) and not args.output.exists(),
            "check native host, Linux affinity and output path")
    args.crystal = (args.sdk_dir / "probe").resolve(strict=True)
    args.cpp = (args.cpp_dir / "clickhouse-read-rows").resolve(strict=True)
    for path in (args.crystal, args.cpp):
        matrix.check_binary(path, host)
    sdk, native_build = [json.loads((p / "build.json").read_text()) for p in (args.sdk_dir, args.cpp_dir)]
    require(sdk["platform"] == host and sdk["flags"] == ["--release"] and sdk["candidate"] == reuse.CANDIDATE
            and sdk["sdk_sha256"] == reuse.sources(ROOT) and sdk["benchmark_sha256"] == reuse.source_fingerprint()
            and sdk["probe_sha256"] == digest(reuse.PROBE) and sdk["binary_sha256"] == digest(args.crystal),
            "stale SDK build")
    require(native_build == dict(revision=REVISION, harness=fingerprint(cpp.harness_source()), binary=digest(args.cpp)),
            "stale C++ build")
    args.fixtures = args.fixtures.resolve(strict=True)
    manifest = args.fixtures / "manifest.json"
    spec = json.loads(manifest.read_text())
    wide = [m for m in spec["fixtures"] if m["layout"] == "wide"]
    require(not spec["failures"] and spec["rows"] == spec["granularity"] == ROWS
            and spec["generator"] in GENERATORS and len(wide) == len(NUMERIC_KEYS)
            and {m["key"] for m in wide} == set(NUMERIC_KEYS), "expected ten full-mark Wide fixtures")
    report = dict(host=machine, cpus=cpus, sdk=sdk, cpp=native_build, measurement=measurement(),
                  fixtures_sha256=digest(manifest), generator=spec["generator"], generator_sha256=spec["generator_sha256"],
                  rows=ROWS, granularity=ROWS, rounds=ROUNDS, warmups=WARMUPS, samples=SAMPLES,
                  started=datetime.now(timezone.utc).isoformat(), results=[])
    for key in NUMERIC_KEYS:
        meta, = [m for m in wide if m["key"] == key]
        require(meta["sql_type"] == matrix.REGISTRY[key].sql_type, "wrong type")
        report["results"].append(measure(args, meta))
        print("OK", host, report["generator"], key, flush=True)
    require(report["measurement"] == measurement() and report["fixtures_sha256"] == digest(manifest)
            and digest(args.crystal) == sdk["binary_sha256"] and digest(args.cpp) == native_build["binary"],
            "measurement inputs changed")
    report["finished"] = datetime.now(timezone.utc).isoformat()
    with args.output.open("x") as out:
        json.dump(report, out, separators=(",", ":"), allow_nan=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for option in ("fixtures", "sdk-dir", "cpp-dir", "output"):
        parser.add_argument("--" + option, type=Path, required=True)
    parser.add_argument("--expect-host", required=True, choices=matrix.HOSTS.values())
    run(parser.parse_args())
