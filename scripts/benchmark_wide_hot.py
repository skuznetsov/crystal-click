#!/usr/bin/env python3
"""Compare old and updated checked Wide readers with ClickHouse's kept reader."""

import argparse
from datetime import datetime, timezone
from functools import partial
from itertools import permutations
import gzip
import json
import os
from pathlib import Path

import benchmark_wide_reuse as reuse
import benchmark_wide_warm as warm
import mergetree_types as matrix
from mergetree_types import digest, fingerprint, require
from report_mergetree_types import NUMERIC_KEYS, ROOT
import report_wide_warm as prior

ARMS = ("old", "new", "same_reader")
ORDERS = tuple(permutations(ARMS))
CONTROLS = [f"{arm}.{control}" for arm in ARMS for control in ("checksum", "oracle")]
GENERATORS = warm.GENERATORS
ROWS, ROUNDS, WARMUPS, SAMPLES = reuse.ROWS, 12, 12, 48


def order(index):
    return list(ORDERS[index % len(ORDERS)])


def measurement():
    return fingerprint([reuse.source_fingerprint(), warm.measurement(), digest(Path(__file__))])


def prior_run(host, generator):
    data = json.loads(gzip.decompress(prior.ARCHIVE.read_bytes()))
    prior.validate(data, check_original=True)
    try:
        return data[generator]["hosts"][host]
    except KeyError as exc:
        raise ValueError("missing pinned prior warm run") from exc


def validate_new_build(build, probe, host):
    require(build["platform"] == host and build["flags"] == ["--release"]
            and build["candidate"] == reuse.CANDIDATE
            and build["sdk_sha256"] == reuse.sources(ROOT)
            and build["benchmark_sha256"] == reuse.source_fingerprint()
            and build["probe_sha256"] == digest(reuse.PROBE)
            and build["binary_sha256"] == digest(probe), "stale updated SDK probe")
    require(isinstance(build.get("compiler"), str) and build["compiler"].startswith("Crystal "),
            "wrong updated SDK compiler")


def check_crystal(run, cell):
    # Both SDK binaries run the same retained-reader probe and use the same contract.
    reuse.check_run(run, "retained", cell, SAMPLES)


def check_cell(cell):
    require(cell["controls"] == CONTROLS and len(cell["rounds"]) == ROUNDS,
            "missing controls or paired rounds")
    for index, group in enumerate(cell["rounds"]):
        require(group["order"] == order(index) and set(group) == {"order", *ARMS},
                "wrong three-arm order")
        check_crystal(group["old"], cell)
        check_crystal(group["new"], cell)
        warm.check_native(group["same_reader"], "same_reader", cell["bytes"])
        require(all(scan["fd_reads"] == 0 for scan in group["same_reader"]["scans"][1:]),
                "kept C++ reader performed file reads after warmup")


def crystal(args, meta, part, oracle, probe):
    args.crystal = probe
    return reuse.crystal(args, meta, part, oracle, "retained", WARMUPS, SAMPLES)


def same_reader(args, meta, part, oracle):
    return warm.native(args, meta, part, oracle, ROWS, ROWS, arm="same_reader")


def control_crystal(probe):
    def reader(args, meta, part, oracle, rows, granularity, reject):
        require(rows == ROWS and granularity == ROWS, "unexpected control fixture shape")
        args.crystal = probe
        return reuse.crystal(args, meta, part, oracle, "retained", reject=reject)

    return reader


def measure(args, meta):
    part, oracle = matrix.checked_inputs(args.fixtures, meta)
    cell = {key: meta[key] for key in ("key", "layout", "sql_type", "definition", "bytes", "oracle")}
    cell.update(files_sha256=fingerprint(meta["files"]), controls=[], rounds=[])
    for index in range(ROUNDS):
        group = {"order": order(index)}
        for arm in group["order"]:
            if arm == "same_reader":
                group[arm] = same_reader(args, meta, part, oracle)
            else:
                group[arm] = crystal(args, meta, part, oracle, args.probes[arm])
        cell["rounds"].append(group)

    for arm in ("old", "new"):
        matrix.controls(args, meta, part, oracle, ROWS, ROWS, control_crystal(args.probes[arm]))
    args.cpp = args.cpp_binary
    matrix.controls(args, meta, part, oracle, ROWS, ROWS, partial(warm.native, arm="same_reader"))
    matrix.checked_inputs(args.fixtures, meta)
    cell["controls"] = list(CONTROLS)
    check_cell(cell)
    return cell


def fixture_set(directory, expected_generator):
    directory = directory.resolve(strict=True)
    manifest = directory / "manifest.json"
    spec = json.loads(manifest.read_text())
    require(not spec["failures"] and spec["generator"] == expected_generator
            and spec["rows"] == spec["granularity"] == ROWS,
            "wrong or incomplete full-mark fixture set")
    wide = [item for item in spec["fixtures"] if item["layout"] == "wide"]
    require(len(wide) == len(NUMERIC_KEYS) and {item["key"] for item in wide} == set(NUMERIC_KEYS),
            "expected ten Wide numeric fixtures")
    by_key = {item["key"]: item for item in wide}
    require(len(by_key) == len(wide), "duplicate Wide numeric fixture")
    for key in NUMERIC_KEYS:
        require(by_key[key]["sql_type"] == matrix.REGISTRY[key].sql_type, "wrong numeric type")
        matrix.checked_inputs(directory, by_key[key])
    return directory, spec, by_key


def run(args):
    machine = matrix.host()
    host = machine["platform"]
    cpus = sorted(os.sched_getaffinity(0)) if host == "linux-x86_64" else None
    require(host == args.expect_host and (cpus is None or len(cpus) == 1)
            and not args.output.exists(), "check native host, Linux affinity and output path")
    old_probe = args.old_probe.resolve(strict=True)
    args.new_build_dir = args.new_build_dir.resolve(strict=True)
    new_probe = (args.new_build_dir / "probe").resolve(strict=True)
    args.cpp_dir = args.cpp_dir.resolve(strict=True)
    args.cpp_binary = (args.cpp_dir / "clickhouse-read-rows").resolve(strict=True)
    for path in (old_probe, new_probe, args.cpp_binary):
        matrix.check_binary(path, host)

    new_sdk = json.loads((args.new_build_dir / "build.json").read_text())
    validate_new_build(new_sdk, new_probe, host)
    args.probes = {"old": old_probe, "new": new_probe}
    args.cpp = args.cpp_binary
    args.work = None
    report = dict(format=1, benchmark="mergetree_wide_hot", host=machine, cpus=cpus,
                  measurement=measurement(), new_sdk=new_sdk, generators={},
                  started=datetime.now(timezone.utc).isoformat())
    for version, fixture_arg in zip(GENERATORS, (args.fixtures_27, args.fixtures_26)):
        directory, spec, by_key = fixture_set(fixture_arg, version)
        old = prior_run(host, version)
        require(digest(old_probe) == old["sdk"]["binary_sha256"], "old probe differs from pinned warm probe")
        require(new_sdk["sdk_sha256"] != old["sdk"]["sdk_sha256"]
                and new_sdk["probe_sha256"] == old["sdk"]["probe_sha256"],
                "expected an SDK-only update to the retained probe")
        native_build = json.loads((args.cpp_dir / "build.json").read_text())
        require(native_build == old["cpp"] and digest(args.cpp_binary) == native_build["binary"],
                "same-reader C++ binary differs from pinned 27.1 build")
        previous_fixtures = dict(fixtures_sha256=old["fixtures_sha256"], generator=old["generator"],
                                 generator_sha256=old["generator_sha256"])
        require(digest(directory / "manifest.json") == previous_fixtures["fixtures_sha256"]
                and spec["generator_sha256"] == previous_fixtures["generator_sha256"],
                "fixture manifest differs from prior warm comparison")
        cells = []
        args.fixtures = directory
        for key in NUMERIC_KEYS:
            meta = by_key[key]
            ref = old["results"][NUMERIC_KEYS.index(key)]
            require(fingerprint(meta["files"]) == ref["files_sha256"] and meta["oracle"] == ref["oracle"],
                    "input part or oracle differs from prior warm comparison")
            cells.append(measure(args, meta))
            print("OK", host, version, key, flush=True)
        report["generators"][version] = dict(
            fixtures_sha256=digest(directory / "manifest.json"), generator=spec["generator"],
            generator_sha256=spec["generator_sha256"], rows=ROWS, granularity=ROWS,
            rounds=ROUNDS, warmups=WARMUPS, samples=SAMPLES,
            old_sdk=old["sdk"], cpp=native_build, prior_fixtures=previous_fixtures,
            results=cells)
    require(report["measurement"] == measurement() and digest(old_probe) == report["generators"][GENERATORS[0]]
            ["old_sdk"]["binary_sha256"] and digest(new_probe) == new_sdk["binary_sha256"]
            and digest(args.cpp_binary) == report["generators"][GENERATORS[0]]["cpp"]["binary"],
            "benchmark inputs changed during measurement")
    report["finished"] = datetime.now(timezone.utc).isoformat()
    with args.output.open("x") as stream:
        json.dump(report, stream, separators=(",", ":"), allow_nan=False)
        stream.write("\n")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    scan = commands.add_parser("run", help="measure both fixture generators on this host")
    for option in ("fixtures-27", "fixtures-26", "old-probe", "new-build-dir", "cpp-dir", "output"):
        scan.add_argument("--" + option, type=Path, required=True)
    scan.add_argument("--expect-host", required=True, choices=matrix.HOSTS.values())
    args = parser.parse_args(argv)
    run(args)


if __name__ == "__main__":
    main()
