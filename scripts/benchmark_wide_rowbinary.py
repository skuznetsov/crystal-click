#!/usr/bin/env python3
"""Compare two SDK builds and three RowBinary writers on the same numeric Wide parts."""
import argparse
from datetime import datetime, timezone
from itertools import permutations
import json
from pathlib import Path
import tempfile

import mergetree_types as matrix
from build_wide_rowbinary import BASELINE, BASELINE_SRC, PROBES, sources, probes, verify
from mergetree_types import check_native_revision, digest, fingerprint, numeric, require
from report_mergetree_types import NUMERIC_KEYS, ROOT

READERS = {"typed": "wide_numeric", "generic": "wide_binary_bulk"}
ARMS = [f"{name}_{build}" for name in READERS for build in ("before", "after")] + ["cpp"]
ORDERS = list(permutations(("typed", "generic", "cpp")))
WRITERS = list(permutations(("server", "per_value", "bulk")))
CONTROLS = [f"{arm}.{check}" for arm in ARMS for check in ("checksum", "oracle")]
SHAPES = ((8192, 2048), (65536, 65536))


def process_order(index):
    order = []
    permutation = index % len(ORDERS)
    # Even and odd permutations each place every group in every position once.
    reverse = permutation in (1, 2, 5)
    for arm in ORDERS[permutation]:
        if arm == "cpp":
            order.append(arm)
        else:
            builds = ("after", "before") if reverse else ("before", "after")
            order.extend(f"{arm}_{build}" for build in builds)
    return order


def measurement_source():
    paths = [Path(__file__).resolve(), ROOT / "scripts/build_wide_rowbinary.py", ROOT / "scripts/mergetree_rowbinary_server.py",
             ROOT / "scripts/compact_nested_read_rows.py", ROOT / "scripts/parallel_scan_benchmark.py",
             ROOT / "benchmarks/clickhouse_read_rows/register.cmake"]
    return fingerprint([matrix.benchmark_fingerprint(), probes(ROOT), *(digest(p) for p in paths)])


def check_writer(sample, index):
    numeric(sample, ("prepare_ns", "read_ns", "write_ns"))
    comparison = sample["write_comparison"]
    numeric(comparison, ("server_ns", "per_value_ns", "bulk_ns"))
    require(comparison["order"] == list(WRITERS[index % 6]) and
            comparison["per_value_ns"] == sample["write_ns"], "unbalanced or inconsistent writer sample")


def native(args, meta, part, oracle, rows, granularity, reject=None):
    marks = list(range(rows // granularity))
    count = 1 if reject else args.warmups + args.samples
    with tempfile.TemporaryDirectory() as tmp:
        cmd = [args.cpp, "--part", part, "--layout", "wide", "--schema", "matrix",
               "--type", meta["sql_type"], "--marks", ",".join(map(str, marks)),
               "--mark-rows", str(granularity), "--workers", "1", "--oracle", oracle,
               "--work-dir", tmp, "--matrix-write-compare", "1"]
        output = matrix.run_command(cmd, stdin=b"scan\n" * count + b"quit\n", reject=reject)
        if reject:
            return
        lines = output.splitlines()
        require(len(lines) == count + 1 and lines[0] == "READY", "incomplete writer process")
        require((Path(tmp) / "rowbinary.bin").read_bytes() == oracle.read_bytes(), "native export mismatch")
        samples = []
        for i, line in enumerate(lines[1:]):
            row = json.loads(line)
            check_native_revision(row, args.source)
            require(row["worker_marks"] == [marks] and row["effective_workers"] == 1 and row["rows"] == rows
                    and row["rowbinary_bytes"] == meta["bytes"] and row["checksum_on_read_policy"] == "enabled"
                    and "profile" not in row and "native_read_requested_bytes" not in row, "native scan mismatch")
            check_writer(row, i)
            samples.append({k: row[k] for k in ("prepare_ns", "read_ns", "write_ns", "write_comparison")})
    return "readRows", samples[args.warmups:]


def measure(args, meta, index, rows, granularity):
    part, oracle = matrix.checked_inputs(args.fixtures, meta)
    inputs = meta, part, oracle, rows, granularity
    result = {k: meta[k] for k in ("key", "sql_type", "definition", "bytes", "oracle")}
    result.update(files_sha256=fingerprint(meta["files"]), rounds=[])
    for i in range(len(ORDERS)):
        order = process_order(index + i)
        group = dict(order=order)
        for arm in order:
            if arm == "cpp":
                _, group[arm] = native(args, *inputs)
            else:
                args.crystal = getattr(args, arm)
                name, group[arm] = matrix.crystal(args, *inputs)
                require(name == READERS[arm.split("_")[0]], f"unexpected reader for {arm}")
        result["rounds"].append(group)
    for arm in ARMS:
        args.crystal = getattr(args, arm)
        matrix.controls(args, *inputs, native if arm == "cpp" else matrix.crystal)
    if index == 0:
        for sql_type in ("Bool", "Nullable(UInt8)", "Date"):
            native(args, dict(meta, sql_type=sql_type), part, oracle, rows, granularity,
                   "--matrix-write-compare requires a plain")
    matrix.checked_inputs(args.fixtures, meta)
    result["controls"] = CONTROLS
    return result


def run(args):
    machine = matrix.host()
    require(machine["platform"] == args.expect_host, "unexpected host")
    require(args.samples in range(6, 1001, 6) and args.warmups in range(6, 1001, 6),
            "use positive multiples of six for complete writer orders")
    require(probes(ROOT) == PROBES, "different Crystal benchmark programs")
    builds = json.loads((args.build_dir / "builds.json").read_text())
    for arm in ARMS:
        if arm != "cpp":
            setattr(args, arm, args.build_dir / arm)
    args.fixtures = args.fixtures.resolve(strict=True)
    spec = json.loads((args.fixtures / "manifest.json").read_text())
    shape = spec["rows"], spec["granularity"]
    require(not spec["failures"] and shape in SHAPES, "unexpected fixture shape")
    binaries = {arm: getattr(args, arm).resolve(strict=True) for arm in ARMS}
    for path in binaries.values():
        matrix.check_binary(path, args.expect_host)
    hashes = {arm: digest(p) for arm, p in binaries.items()}
    require(len(set(hashes.values())) == len(ARMS), "expected distinct executables")
    verify(builds, args.expect_host, sources(ROOT), hashes)
    report = dict(format=1, builds=builds, host=machine, source=args.source, revision=matrix.SOURCE_REVISIONS[args.source],
                  baseline=BASELINE, baseline_src=BASELINE_SRC, candidate_src=sources(ROOT),
                  measurement_sha256=measurement_source(), binaries=hashes,
                  started=datetime.now(timezone.utc).isoformat(), samples=args.samples, warmups=args.warmups,
                  rows=shape[0], granularity=shape[1], generator=spec["generator"],
                  generator_sha256=spec["generator_sha256"], results=[])
    args.work = None  # Negative controls use a fresh temporary directory for each reader.
    for i, key in enumerate(NUMERIC_KEYS):
        meta, = [f for f in spec["fixtures"] if f["layout"] == "wide" and f["key"] == key]
        require(meta["sql_type"] == matrix.REGISTRY[key].sql_type, "wrong type")
        report["results"].append(measure(args, meta, i, *shape))
        print("OK", machine["platform"], args.source, shape, key, flush=True)
    require(hashes == {arm: digest(p) for arm, p in binaries.items()}
            and report["measurement_sha256"] == measurement_source(), "inputs changed during measurement")
    report["finished"] = datetime.now(timezone.utc).isoformat()
    with args.output.open("x") as out:
        json.dump(report, out, separators=(",", ":"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("cpp", "fixtures", "output", "build_dir"):
        parser.add_argument("--" + name.replace("_", "-"), type=Path, required=True)
    parser.add_argument("--expect-host", choices=matrix.HOSTS.values(), required=True)
    parser.add_argument("--source", choices=matrix.SOURCE_REVISIONS, required=True)
    parser.add_argument("--samples", type=int, default=12)
    parser.add_argument("--warmups", type=int, default=6)
    run(parser.parse_args())


if __name__ == "__main__":
    main()
