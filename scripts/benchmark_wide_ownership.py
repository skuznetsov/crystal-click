#!/usr/bin/env python3
"""Measure independent typed output, sink and heap policies on one checked Wide mark."""

import argparse
from datetime import datetime, timezone
from functools import partial
import json
import os
from pathlib import Path
import subprocess
import tempfile

import benchmark_wide_rowbinary as wide
import mergetree_types as matrix
from build_wide_rowbinary import sources
from mergetree_types import digest, numeric, require
from report_mergetree_types import NUMERIC_KEYS, ROOT

PROBE = ROOT / "benchmarks/mergetree_wide_ownership.cr"
ARMS = ("owned", "owned_sink", "owned_heap", "owned_sink_heap", "into", "into_sink", "cpp", "cpp_reuse")
CONTROLS = [f"{arm}.{check}" for arm in ARMS for check in ("checksum", "oracle")]
ROWS = 65536
HEAP = 16 * 1024 * 1024
ROUNDS, WARMUPS, SAMPLES = 8, 12, 48


def order(index):
    # One Williams block balances position and every ordered pair of neighbors.
    return [ARMS[(i + index) % len(ARMS)] for i in (0, 1, 7, 2, 6, 3, 5, 4)]


def source_fingerprint():
    paths = [PROBE, Path(__file__).resolve(), ROOT / "benchmarks/clickhouse_read_rows/register.cmake"]
    paths.extend(ROOT / "scripts" / (module + ".py") for module in (
        "benchmark_wide_rowbinary", "build_wide_rowbinary", "compact_nested_read_rows",
        "parallel_scan_benchmark", "report_mergetree_types", "mergetree_rowbinary_server"))
    return matrix.fingerprint([matrix.benchmark_fingerprint(), *(digest(p) for p in paths)])


def build(directory):
    directory = directory.resolve()
    directory.mkdir(parents=True, exist_ok=False)
    sdk, program = sources(ROOT), digest(PROBE)
    platform = matrix.host()["platform"]
    binary = directory / "probe"
    path = matrix.run_command(["crystal", "env", "CRYSTAL_PATH"], cwd=ROOT).strip()
    env = dict(os.environ, CRYSTAL_PATH=str(ROOT / "src") + os.pathsep + path)
    subprocess.run(["crystal", "build", "--release", PROBE, "-o", binary], cwd=ROOT, env=env, check=True)
    matrix.check_binary(binary, platform)
    require(sources(ROOT) == sdk and digest(PROBE) == program, "sources changed during build")
    record = dict(compiler=matrix.run_command(["crystal", "--version"]).strip(), platform=platform,
                  flags=["--release"], sdk_sha256=sdk, probe_sha256=program, binary_sha256=digest(binary))
    (directory / "build.json").write_text(json.dumps(record, indent=2) + "\n")


def check_reuse(record, size):
    require(record["version"] == 1 and record["mode"] == "preallocated_unique_column"
            and all(record[k] is True for k in ("validated", "reused", "identity_preserved", "unique_before",
                                                "unique_after", "data_preserved")), "unverified column reuse")
    numeric(record, ("version", "row_count", "logical_size_after"), ("logical_size_before",))
    require(record["logical_size_before"] == 0 and record["logical_size_after"] == record["row_count"] == ROWS,
            "unexpected reused column length")
    for field in ("capacity_elements", "capacity_bytes", "allocated_bytes"):
        before, after = field + "_before", field + "_after"
        numeric(record, (before, after))
        require(record[before] == record[after], "column storage changed")
    require(size in (ROWS, ROWS * 2, ROWS * 4, ROWS * 8) and record["capacity_elements_before"] >= ROWS
            and record["allocated_bytes_before"] >= record["capacity_bytes_before"]
            == record["capacity_elements_before"] * (size // ROWS), "invalid column capacity")


def check_group(group, index, size):
    require(set(group) == {"order", *ARMS} and group["order"] == order(index), "wrong process order")
    for arm in ARMS:
        run = group[arm]
        require(len(run["samples"]) == SAMPLES, "missing scans")
        if arm.startswith("cpp"):
            if arm == "cpp_reuse":
                check_reuse(run["reuse"], size)
            else:
                require("reuse" not in run, "unexpected reuse in fresh control")
            for i, sample in enumerate(run["samples"]):
                wide.check_writer(sample, i)
            continue
        numeric(run, ("cpu_ns", "initial_heap"))
        require((run["initial_heap"] >= HEAP) == arm.endswith("_heap"), "unexpected initial heap")
        for sample in run["samples"]:
            numeric(sample, ("open_ns", "read_ns", "write_ns", "scan_ns", "iteration_ns", "heap_bytes"),
                    ("allocated_bytes", "gc_cycles", "iteration_bytes", "iteration_gc"))
            require(sample["scan_ns"] == sample["read_ns"] + sample["write_ns"]
                    and sample["iteration_ns"] >= sample["open_ns"] + sample["scan_ns"]
                    and sample["iteration_bytes"] >= sample["allocated_bytes"]
                    and sample["iteration_gc"] >= sample["gc_cycles"], "inconsistent nested measurements")


def crystal(args, meta, part, oracle, rows, granularity, reject=None, *, arm):
    mode = arm.removesuffix("_heap")
    cmd = ["env", "-u", "GC_INITIAL_HEAP_SIZE"]
    if arm.endswith("_heap"):
        cmd.append(f"GC_INITIAL_HEAP_SIZE={HEAP}")
    cmd.extend([args.crystal, part, "v", oracle, str(rows), str(0 if reject else WARMUPS),
                str(1 if reject else SAMPLES), meta["key"], mode])
    output = matrix.run_command(cmd, reject=reject)
    if reject:
        return
    row = json.loads(output)
    require(row["rows"] == rows and row["bytes"] == meta["bytes"] and row["type_id"] == meta["key"]
            and row["sql_type"] == meta["sql_type"] and row["reader"] == mode, "Crystal reader mismatch")
    return {k: row[k] for k in ("samples", "initial_heap", "cpu_ns")}


def native(args, meta, part, oracle, rows, granularity, reject=None, *, arm):
    reuse = arm == "cpp_reuse"
    count = 1 if reject else WARMUPS + SAMPLES
    with tempfile.TemporaryDirectory() as tmp:
        cmd = [args.cpp, "--part", part, "--layout", "wide", "--schema", "matrix", "--type", meta["sql_type"],
               "--marks", "0", "--mark-rows", str(granularity), "--workers", "1", "--oracle", oracle,
               "--work-dir", tmp, "--matrix-write-compare", "1"]
        if reuse:
            cmd.extend(["--matrix-reuse-column", "1"])
        output = matrix.run_command(cmd, stdin=b"scan\n" * count + b"quit\n", reject=reject)
        if reject:
            return
        lines = output.splitlines()
        require(len(lines) == count + 1 and lines[0] == "READY", "incomplete native process")
        require((Path(tmp) / "rowbinary.bin").read_bytes() == oracle.read_bytes(), "native export mismatch")
        run = {"samples": []}
        for i, line in enumerate(lines[1:]):
            row = json.loads(line)
            matrix.check_native_revision(row, args.source)
            require(row["worker_marks"] == [[0]] and row["effective_workers"] == 1 and row["rows"] == rows
                    and row["rowbinary_bytes"] == meta["bytes"] and row["checksum_on_read_policy"] == "enabled"
                    and "profile" not in row and "native_read_requested_bytes" not in row
                    and ("matrix_reuse" in row) == reuse, "native scan mismatch")
            if reuse:
                witness = row["matrix_reuse"]
                check_reuse(witness, meta["bytes"])
                require(run.setdefault("reuse", witness) == witness, "column witness changed between scans")
            wide.check_writer(row, i)
            if i >= WARMUPS:
                run["samples"].append({k: row[k] for k in ("prepare_ns", "read_ns", "write_ns", "write_comparison")})
        return run


def measure(args, meta):
    part, oracle = matrix.checked_inputs(args.fixtures, meta)
    inputs = args, meta, part, oracle, ROWS, ROWS
    cell = {k: meta[k] for k in ("key", "layout", "sql_type", "definition", "bytes", "oracle")}
    cell.update(files_sha256=matrix.fingerprint(meta["files"]), rounds=[])
    readers = {arm: partial(native if arm.startswith("cpp") else crystal, arm=arm) for arm in ARMS}
    for i in range(ROUNDS):
        group = {"order": order(i)}
        for arm in group["order"]:
            group[arm] = readers[arm](*inputs)
        check_group(group, i, cell["bytes"])
        cell["rounds"].append(group)
    for reader in readers.values():
        matrix.controls(*inputs, reader)
    matrix.checked_inputs(args.fixtures, meta)
    cell["controls"] = CONTROLS
    return cell


def run(args):
    machine = matrix.host()
    require(machine["platform"] == args.expect_host, "unexpected host")
    require(not args.output.exists(), "output already exists")
    args.work = None
    args.fixtures = args.fixtures.resolve(strict=True)
    manifest = args.fixtures / "manifest.json"
    fixture_hash = digest(manifest)
    spec = json.loads(manifest.read_text())
    require(not spec["failures"] and spec["rows"] == spec["granularity"] == ROWS, "expected one complete mark")
    args.crystal = (args.build_dir / "probe").resolve(strict=True)
    args.cpp = args.cpp.resolve(strict=True)
    builds = json.loads((args.build_dir / "build.json").read_text())
    binaries = {"cpp": args.cpp, "crystal": args.crystal}
    for path in binaries.values():
        matrix.check_binary(path, args.expect_host)
    hashes = {k: digest(p) for k, p in binaries.items()}
    sdk, fingerprint = sources(ROOT), source_fingerprint()
    require(builds["platform"] == args.expect_host and builds["compiler"].startswith("Crystal ")
            and builds["flags"] == ["--release"] and builds["sdk_sha256"] == sdk
            and builds["probe_sha256"] == digest(PROBE) and builds["binary_sha256"] == hashes["crystal"],
            "wrong Crystal build")
    report = dict(format=1, host=machine, source=args.source, revision=matrix.SOURCE_REVISIONS[args.source],
                  rows=ROWS, granularity=ROWS, rounds=ROUNDS, samples=SAMPLES, warmups=WARMUPS, heap_bytes=HEAP,
                  generator=spec["generator"], generator_sha256=spec["generator_sha256"], fixtures_sha256=fixture_hash,
                  sdk_sha256=sdk, benchmark_sha256=fingerprint, binaries=hashes, compiler=builds["compiler"],
                  started=datetime.now(timezone.utc).isoformat(), results=[])
    for key in NUMERIC_KEYS:
        matches = [f for f in spec["fixtures"] if f["layout"] == "wide" and f["key"] == key]
        require(len(matches) == 1 and matches[0]["sql_type"] == matrix.REGISTRY[key].sql_type,
                f"expected one Wide fixture for {key}")
        report["results"].append(measure(args, matches[0]))
        print("OK", args.expect_host, args.source, key, flush=True)
    require(hashes == {k: digest(p) for k, p in binaries.items()} and fixture_hash == digest(manifest)
            and sdk == sources(ROOT) and fingerprint == source_fingerprint(), "benchmark inputs changed")
    report["finished"] = datetime.now(timezone.utc).isoformat()
    with args.output.open("x") as out:
        json.dump(report, out, separators=(",", ":"), allow_nan=False)
        out.write("\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("build").add_argument("--build-dir", type=Path, required=True)
    scan = commands.add_parser("run")
    for name in ("fixtures", "build-dir", "cpp", "output"):
        scan.add_argument("--" + name, required=True, type=Path)
    scan.add_argument("--source", required=True, choices=matrix.SOURCE_REVISIONS)
    scan.add_argument("--expect-host", required=True, choices=matrix.HOSTS.values())
    args = parser.parse_args()
    if args.action == "build":
        build(args.build_dir)
    else:
        run(args)


if __name__ == "__main__":
    main()
