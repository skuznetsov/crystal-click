#!/usr/bin/env python3
"""Run and replay the AArch64 Graviton supplement to the Wide hot comparison."""

import argparse
from datetime import datetime, timezone
import gzip
import json
import os
from pathlib import Path
import platform
import subprocess

import benchmark_wide_hot as hot
import benchmark_wide_reuse as reuse
import benchmark_wide_warm as warm
import mergetree_types as matrix
from mergetree_types import digest, fingerprint, require
from report_mergetree_types import NUMERIC_KEYS, ROOT
import report_wide_hot as hot_report
import report_wide_warm as warm_report

HOST = "linux-arm64"
SOURCE_HOST = "linux-x86_64"
CROSS_FLAGS = ["--release", "--cross-compile", "--target", "aarch64-linux-gnu"]
ARCHIVE = ROOT / "benchmarks/mergetree_types/wide-graviton.json.gz"
CSV = ARCHIVE.with_name("wide-graviton.csv")


def sha(value):
    return isinstance(value, str) and len(value) == 64 and all(c in "0123456789abcdef" for c in value)


def measurement():
    return fingerprint([hot.measurement(), digest(Path(__file__))])


def check_aarch64(path):
    with path.open("rb") as stream:
        header = stream.read(20)
    require(len(header) == 20 and header[:6] == b"\x7fELF\x02\x01" and header[18:20] == b"\xb7\x00",
            f"{path.name} is not a little-endian ELF64 AArch64 executable")


def lscpu_model():
    output = subprocess.check_output(["lscpu"], text=True)
    for line in output.splitlines():
        if line.lower().startswith("model name:"):
            value = line.split(":", 1)[1].strip()
            require("neoverse-v3" in value.lower(), "expected AWS Neoverse-V3 from lscpu")
            return value
    raise ValueError("lscpu did not report a model name")


def build_pins():
    old_data = json.loads(gzip.decompress(warm_report.ARCHIVE.read_bytes()))
    warm_report.validate(old_data, check_original=True)
    baseline = old_data[hot.GENERATORS[0]]["hosts"][SOURCE_HOST]
    return baseline


def validate_probe_build(record, binary, *, baseline, updated):
    expected = baseline["sdk"]
    check_aarch64(binary)
    require(record["platform"] == HOST and record["flags"] == CROSS_FLAGS
            and record["compiler"] == expected["compiler"]
            and record["baseline"] == reuse.BASELINE and record["candidate"] == reuse.CANDIDATE
            and record["probe_sha256"] == expected["probe_sha256"] == digest(reuse.PROBE)
            and record["binary_sha256"] == digest(binary)
            and sha(record.get("object_sha256")), "invalid cross-compiled probe build")
    require(record["sdk_sha256"] == (reuse.sources(ROOT) if updated else expected["sdk_sha256"])
            and record["benchmark_sha256"] == (reuse.source_fingerprint() if updated
                                                  else expected["benchmark_sha256"]),
            "cross-compiled SDK sources do not match their pinned source state")


def validate_cpp_build(record, binary, baseline):
    check_aarch64(binary)
    expected = baseline["cpp"]
    require(record.get("revision") == expected["revision"] == warm.REVISION
            and record.get("harness") == expected["harness"] == fingerprint(warm.cpp.harness_source())
            and record.get("binary") == digest(binary) and sha(record.get("binary")),
            "wrong cross-compiled ClickHouse reader revision, harness, or binary")
    # Any optional platform field describes the build host. ELF e_machine above
    # independently certifies the executable target.


def native_host():
    require(platform.system() == "Linux" and platform.machine().lower() in ("aarch64", "arm64"),
            "run this benchmark on native Linux AArch64")
    cpus = sorted(os.sched_getaffinity(0))
    require(len(cpus) == 1, "pin the benchmark process to one CPU")
    machine = dict(platform=HOST, cpu=lscpu_model(), os=platform.platform(), python=platform.python_version())
    return machine, cpus


def source_fixture(generator):
    data = json.loads(gzip.decompress(warm_report.ARCHIVE.read_bytes()))
    return data[generator]["hosts"][SOURCE_HOST]


def run(args):
    machine, cpus = native_host()
    require(not args.output.exists(), "output already exists")
    args.old_build_dir = args.old_build_dir.resolve(strict=True)
    args.new_build_dir = args.new_build_dir.resolve(strict=True)
    args.cpp_dir = args.cpp_dir.resolve(strict=True)
    args.probes = {
        "old": (args.old_build_dir / "probe").resolve(strict=True),
        "new": (args.new_build_dir / "probe").resolve(strict=True),
    }
    args.cpp_binary = (args.cpp_dir / "clickhouse-read-rows").resolve(strict=True)
    baseline = build_pins()
    builds = {arm: json.loads((directory / "build.json").read_text())
              for arm, directory in (("old", args.old_build_dir), ("new", args.new_build_dir))}
    validate_probe_build(builds["old"], args.probes["old"], baseline=baseline, updated=False)
    validate_probe_build(builds["new"], args.probes["new"], baseline=baseline, updated=True)
    require(builds["old"]["sdk_sha256"] != builds["new"]["sdk_sha256"], "SDK sources did not change")
    validate_cpp_build(json.loads((args.cpp_dir / "build.json").read_text()), args.cpp_binary, baseline)
    args.cpp = args.cpp_binary
    args.work = None

    result = dict(format=1, benchmark="mergetree_wide_graviton", host=machine, cpus=cpus,
                  measurement=measurement(), hot_measurement=hot.measurement(), builds=builds,
                  cpp=json.loads((args.cpp_dir / "build.json").read_text()), generators={},
                  started=datetime.now(timezone.utc).isoformat())
    for version, fixture_arg in zip(hot.GENERATORS, (args.fixtures_27, args.fixtures_26)):
        directory, spec, by_key = hot.fixture_set(fixture_arg, version)
        previous = source_fixture(version)
        require(digest(directory / "manifest.json") == previous["fixtures_sha256"]
                and spec["generator_sha256"] == previous["generator_sha256"],
                "fixture manifest differs from pinned Linux x86-64 baseline")
        args.fixtures = directory
        cells = []
        for key in NUMERIC_KEYS:
            meta = by_key[key]
            ref = previous["results"][NUMERIC_KEYS.index(key)]
            require(fingerprint(meta["files"]) == ref["files_sha256"] and meta["oracle"] == ref["oracle"],
                    "part or oracle differs from pinned Linux x86-64 baseline")
            cells.append(hot.measure(args, meta))
            print("OK", HOST, version, key, flush=True)
        result["generators"][version] = dict(
            fixtures_sha256=digest(directory / "manifest.json"), generator=spec["generator"],
            generator_sha256=spec["generator_sha256"], rows=hot.ROWS, granularity=hot.ROWS,
            rounds=hot.ROUNDS, warmups=hot.WARMUPS, samples=hot.SAMPLES,
            old_sdk=previous["sdk"], cpp=result["cpp"],
            prior_fixtures=dict(fixtures_sha256=previous["fixtures_sha256"], generator=previous["generator"],
                                generator_sha256=previous["generator_sha256"]),
            results=cells)

    require(result["measurement"] == measurement() and digest(args.probes["old"]) == builds["old"]["binary_sha256"]
            and digest(args.probes["new"]) == builds["new"]["binary_sha256"]
            and digest(args.cpp_binary) == result["cpp"]["binary"], "benchmark input changed")
    result["finished"] = datetime.now(timezone.utc).isoformat()
    with args.output.open("x") as stream:
        json.dump(result, stream, separators=(",", ":"), allow_nan=False)
        stream.write("\n")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("run", choices=("run",), help="measure both pinned fixtures on native Linux AArch64")
    for option in ("fixtures-27", "fixtures-26", "old-build-dir", "new-build-dir", "cpp-dir", "output"):
        parser.add_argument("--" + option, type=Path, required=True)
    run(parser.parse_args(argv))


if __name__ == "__main__":
    main()
