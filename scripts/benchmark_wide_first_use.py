#!/usr/bin/env python3
"""Compare a checked SDK open before/after and the effect of MarkCache on readRows."""
import argparse
from functools import partial
import json
from pathlib import Path
import tempfile

import benchmark_wide_ownership as ownership
import benchmark_wide_phases as phases
import mergetree_types as matrix
from build_wide_rowbinary import sources
from mergetree_types import digest, fingerprint, numeric, require
from report_mergetree_types import ROOT, NUMERIC_KEYS

SDK = ("before", "after")
CACHE = ("original", "null", "empty", "warm")
ROUNDS = 12
ROWS, WARMUPS, SAMPLES = ownership.ROWS, ownership.WARMUPS, ownership.SAMPLES
BASE = "470b6cb2387d82baedb1e532057bf2ddb1a2954527c40b86f1d730e6e2098ef9"


def order(kind, index):
    if kind == "sdk":
        return list(SDK if index % 2 == 0 else reversed(SDK))
    return [CACHE[(index + i) % 4] for i in (0, 1, 3, 2)]


def measurement(kind):
    files = [Path(__file__), ROOT / "scripts/benchmark_wide_phases.py",
             ROOT / "scripts/benchmark_wide_ownership.py", ROOT / "scripts/mergetree_types.py"]
    if kind == "cache":
        files += [ROOT / "scripts/wide_phase_build.py", ROOT / "scripts/wide_cache_build.py",
                  ROOT / "benchmarks/clickhouse_read_rows/read_rows.cpp"]
    else:
        files.append(ownership.PROBE)
    return fingerprint([digest(f) for f in files])


def inputs(args):
    if args.kind == "sdk":
        return {arm: (getattr(args, arm) / "probe").resolve(strict=True) for arm in SDK}
    return {k: getattr(args, k).resolve(strict=True) for k in ("original", "cache")}


def check_builds(builds, hashes, platform):
    for arm in SDK:
        build = builds[arm]
        require(build["platform"] == platform and build["binary_sha256"] == hashes[arm]
                and build["flags"] == ["--release"] and build["compiler"] == builds["before"]["compiler"]
                and build["probe_sha256"] == builds["before"]["probe_sha256"], "different Crystal builds")
    require(builds["before"]["sdk_sha256"] == BASE != builds["after"]["sdk_sha256"], "unmatched SDK versions")


def cache_events(row, arm, index):
    fields = ("mark_cache_hits", "mark_cache_misses", "mark_cache_files")
    if arm == "original":
        require(not set((*fields, "mark_cache_mode")).intersection(row), "instrumented baseline")
        return
    numeric(row, (), fields)
    expected = (0, 0, 1) if arm == "null" else (1, 0, 0) if arm == "warm" and index else (0, 1, 1)
    require(row["mark_cache_mode"] == arm and tuple(row[f] for f in fields) == expected,
            f"wrong cache events in {arm} scan {index}: {tuple(row[f] for f in fields)}")


def native(args, meta, part, oracle, rows, granularity, reject=None, *, arm):
    count = 1 if reject else WARMUPS + SAMPLES
    with tempfile.TemporaryDirectory() as work:
        cmd = [args.original] if arm == "original" else [args.cache, "--mark-cache", arm]
        cmd.extend(["--part", part, "--layout", "wide", "--schema", "matrix",
                    "--type", "UInt64", "--marks", "0", "--mark-rows", str(granularity),
                    "--workers", "1", "--oracle", oracle, "--work-dir", work,
                    "--matrix-write-compare", "1", "--matrix-reuse-column", "1"])
        output = matrix.run_command(cmd, stdin=b"scan\n" * count + b"quit\n", reject=reject)
        if reject:
            return
        lines = output.splitlines()
        require(len(lines) == count + 1 and lines[0] == "READY", "incomplete native scans")
        require((Path(work) / "rowbinary.bin").read_bytes() == oracle.read_bytes(), "bad C++ export")
        result = {"samples": []}
        for i, line in enumerate(lines[1:]):
            row = json.loads(line)
            phases.check_native_row(row, args.source, "plain_reuse", i, meta["bytes"])
            cache_events(row, arm, i)
            witness = row["matrix_reuse"]
            require(witness == result.setdefault("reuse", witness), "output storage moved")
            if i == 0 or i >= WARMUPS:
                sample = {k: row[k] for k in ("prepare_ns", "read_ns", "write_ns", "write_comparison")}
                for field in ("mark_cache_mode", "mark_cache_hits", "mark_cache_misses", "mark_cache_files"):
                    if field in row:
                        sample[field] = row[field]
                if i == 0:
                    result["first"] = sample
                else:
                    result["samples"].append(sample)
        return result


def reader(args, meta, part, oracle, rows, granularity, reject=None, *, arm):
    if args.kind == "cache":
        return native(args, meta, part, oracle, rows, granularity, reject, arm=arm)
    args.crystal = getattr(args, arm) / "probe"
    return ownership.crystal(args, meta, part, oracle, rows, granularity, reject, arm="into")


def validate_cell(kind, cell):
    arms = SDK if kind == "sdk" else CACHE
    require(cell["controls"] == list(arms) and len(cell["rounds"]) == ROUNDS, "missing controls or rounds")
    for i, group in enumerate(cell["rounds"]):
        require(list(group) == order(kind, i), "wrong arm order")
        for arm, run in group.items():
            require(len(run["samples"]) == SAMPLES, "incomplete process")
            if kind == "sdk":
                numeric(run, ("initial_heap", "cpu_ns"))
                for s in run["samples"]:
                    phases.check_crystal_sample(s, False)
            else:
                ownership.check_reuse(run["reuse"], cell["bytes"])
                cache_events(run["first"], arm, 0)
                ownership.wide.check_writer(run["first"], 0)
                for j, s in enumerate(run["samples"], WARMUPS):
                    cache_events(s, arm, j)
                    ownership.wide.check_writer(s, j)


def run(args):
    args.work = None
    machine = matrix.host()
    require(machine["platform"] == args.expect_host and not args.output.exists(), "wrong host or output exists")
    paths = inputs(args)
    for path in paths.values():
        matrix.check_binary(path, args.expect_host)
    hashes = {k: digest(p) for k, p in paths.items()}
    require(len(set(hashes.values())) == 2, "identical executable pair")
    fixtures = args.fixtures.resolve(strict=True)
    manifest = fixtures / "manifest.json"
    spec = json.loads(manifest.read_text())
    require(not spec["failures"] and spec["rows"] == spec["granularity"] == ROWS, "expected one complete mark")
    result = dict(host=machine, kind=args.kind, fixtures=digest(manifest), generator=spec["generator_sha256"],
                  binaries=hashes, script=measurement(args.kind), results=[])
    if args.kind == "sdk":
        builds = {k: json.loads(p.with_name("build.json").read_text()) for k, p in paths.items()}
        check_builds(builds, hashes, args.expect_host)
        require(builds["after"]["sdk_sha256"] == sources(ROOT)
                and builds["after"]["probe_sha256"] == digest(ownership.PROBE), "stale SDK build")
        result["builds"] = builds
        keys, arms = NUMERIC_KEYS, SDK
    else:
        result.update(source=args.source, revision=matrix.SOURCE_REVISIONS[args.source])
        keys, arms = ["uint64"], CACHE
    for key in keys:
        meta, = [m for m in spec["fixtures"] if m["layout"] == "wide" and m["key"] == key]
        part, oracle = matrix.checked_inputs(fixtures, meta)
        call = args, meta, part, oracle, ROWS, ROWS
        cell = dict(key=key, sql_type=meta["sql_type"], files_sha256=fingerprint(meta["files"]),
                    oracle=meta["oracle"], bytes=meta["bytes"], rounds=[], controls=[])
        for i in range(ROUNDS):
            group = {arm: reader(*call, arm=arm) for arm in order(args.kind, i)}
            cell["rounds"].append(group)
        for arm in arms:
            matrix.controls(*call, partial(reader, arm=arm))
            cell["controls"].append(arm)
        matrix.checked_inputs(fixtures, meta)
        validate_cell(args.kind, cell)
        result["results"].append(cell)
        print("Checked", args.expect_host, args.kind, key, flush=True)
    require(result["script"] == measurement(args.kind) and result["fixtures"] == digest(manifest)
            and hashes == {k: digest(p) for k, p in paths.items()}, "inputs changed")
    with args.output.open("x") as out:
        json.dump(result, out, separators=(",", ":"), allow_nan=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="kind", required=True)
    for kind in ("sdk", "cache"):
        mode = modes.add_parser(kind)
        for opt in ("fixtures", "output", *(SDK if kind == "sdk" else ("original", "cache"))):
            mode.add_argument("--" + opt, type=Path, required=True)
        mode.add_argument("--expect-host", required=True)
        if kind == "cache":
            mode.add_argument("--source", choices=matrix.SOURCE_REVISIONS, required=True)
    run(parser.parse_args())
