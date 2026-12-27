#!/usr/bin/env python3
"""Validate and package native AArch64 Wide hot comparison repetitions."""

import argparse
import csv
from dataclasses import asdict
from datetime import datetime
import gzip
from io import StringIO
import json
from pathlib import Path

import benchmark_wide_graviton as bench
import benchmark_wide_hot as hot
import benchmark_wide_reuse as reuse
import benchmark_wide_warm as warm
import mergetree_types as matrix
from mergetree_types import digest, fingerprint, require
from report_mergetree_types import NUMERIC_KEYS, ROOT
import report_wide_hot as hot_report
import report_wide_warm as warm_report

ARCHIVE = ROOT / "benchmarks/mergetree_types/wide-graviton.json.gz"
CSV = ARCHIVE.with_name("wide-graviton.csv")
CAMPAIGNS = ("primary", "repeat")


def sha(value):
    return isinstance(value, str) and len(value) == 64 and all(c in "0123456789abcdef" for c in value)


def previous_archive():
    data = json.loads(gzip.decompress(warm_report.ARCHIVE.read_bytes()))
    warm_report.validate(data, check_original=True)
    return data


def hot_archive(check_source=False):
    data = json.loads(gzip.decompress(hot_report.ARCHIVE.read_bytes()))
    hot_report.validate(data, check_source=check_source)
    return data


def check_builds(data, previous, check_source=False):
    baseline = previous[hot.GENERATORS[0]]["hosts"][bench.SOURCE_HOST]
    expected_sdk = baseline["sdk"]
    builds = data.get("builds", {})
    require(set(builds) == {"old", "new"}, "missing old/new cross-compiled Crystal probes")
    for arm in ("old", "new"):
        record = builds[arm]
        require(record.get("platform") == bench.HOST and record.get("flags") == bench.CROSS_FLAGS
                and record.get("compiler") == expected_sdk["compiler"]
                and record.get("baseline") == reuse.BASELINE and record.get("candidate") == reuse.CANDIDATE
                and record.get("probe_sha256") == expected_sdk["probe_sha256"]
                and all(sha(record.get(key)) for key in
                        ("sdk_sha256", "benchmark_sha256", "binary_sha256", "object_sha256")),
                f"invalid {arm} ARM-targeted probe build")
    old, new = builds["old"], builds["new"]
    require(old["sdk_sha256"] == expected_sdk["sdk_sha256"]
            and old["benchmark_sha256"] == expected_sdk["benchmark_sha256"]
            and old["probe_sha256"] == expected_sdk["probe_sha256"]
            and new["sdk_sha256"] != old["sdk_sha256"],
            "probe source pins do not match the Linux x86-64 warm baseline")
    if check_source:
        require(new["sdk_sha256"] == reuse.sources(ROOT)
                and new["benchmark_sha256"] == reuse.source_fingerprint()
                and new["probe_sha256"] == digest(reuse.PROBE), "updated probe sources differ from current source")

    cpp = data.get("cpp", {})
    require(cpp.get("revision") == warm.REVISION == baseline["cpp"]["revision"]
            and cpp.get("harness") == baseline["cpp"]["harness"] and sha(cpp.get("binary")),
            "invalid cross-compiled ClickHouse reader build")
    # Optional platform metadata names the x86 build host; the runner checked ELF e_machine.
    return builds, cpp


def check_campaign_alignment(data, campaign, previous):
    require(set(campaign.get("hosts", {})) == set(hot_report.HOSTS),
            "missing original two-host wide-hot campaign")
    new = data["builds"]["new"]
    source_fields = ("sdk_sha256", "benchmark_sha256", "probe_sha256", "candidate")
    for host in hot_report.HOSTS:
        ref = campaign["hosts"][host]["new_sdk"]
        require(tuple(new[key] for key in source_fields) == tuple(ref[key] for key in source_fields),
                "Graviton updated SDK sources differ from original wide-hot campaign")
    require(new["compiler"] == campaign["hosts"][bench.SOURCE_HOST]["new_sdk"]["compiler"],
            "Graviton compiler differs from Linux x86-64 wide-hot build")
    for version in hot.GENERATORS:
        baseline = previous[version]["hosts"][bench.SOURCE_HOST]
        series = campaign["hosts"][bench.SOURCE_HOST]["generators"][version]
        graviton = data["generators"][version]
        require(graviton["old_sdk"] == baseline["sdk"] == series["old_sdk"]
                and graviton["prior_fixtures"] == series["prior_fixtures"],
                "per-generator old SDK or fixtures differ from Linux x86-64 warm reference")
        require(graviton["cpp"]["revision"] == series["cpp"]["revision"]
                and graviton["cpp"]["harness"] == series["cpp"]["harness"],
                "ClickHouse reader source differs from original wide-hot campaign")


def validate_run(data, previous, check_source=False, campaign=None):
    require(data.get("format") == 1 and data.get("benchmark") == "mergetree_wide_graviton"
            and set(data.get("generators", {})) == set(hot.GENERATORS), "invalid Graviton run identity")
    host, cpus = data.get("host", {}), data.get("cpus")
    require(host.get("platform") == bench.HOST and host.get("cpu")
            and "neoverse-v3" in host["cpu"].lower().replace(" ", "-")
            and all(host.get(key) for key in ("os", "python"))
            and isinstance(cpus, list) and len(cpus) == 1 and type(cpus[0]) is int and cpus[0] >= 0,
            "wrong native Graviton host or CPU affinity")
    require(sha(data.get("measurement")) and sha(data.get("hot_measurement")),
            "invalid measured-source identity")
    require(datetime.fromisoformat(data["finished"]) > datetime.fromisoformat(data["started"]),
            "reversed Graviton measurement interval")
    builds, cpp = check_builds(data, previous, check_source)
    for version in hot.GENERATORS:
        series = data["generators"][version]
        baseline = previous[version]["hosts"][bench.SOURCE_HOST]
        prior = dict(fixtures_sha256=baseline["fixtures_sha256"], generator=baseline["generator"],
                     generator_sha256=baseline["generator_sha256"])
        require(series["generator"] == version and series["old_sdk"] == baseline["sdk"]
                and series["cpp"] == cpp and series["prior_fixtures"] == prior
                and series["fixtures_sha256"] == baseline["fixtures_sha256"]
                and series["generator_sha256"] == baseline["generator_sha256"]
                and (series["rows"], series["granularity"], series["rounds"], series["warmups"],
                     series["samples"]) == (hot.ROWS, hot.ROWS, hot.ROUNDS, hot.WARMUPS, hot.SAMPLES),
                "Graviton fixture or paired-sampling protocol differs from the pinned baseline")
        cells = series.get("results", [])
        require(len(cells) == len(NUMERIC_KEYS) and [cell.get("key") for cell in cells] == NUMERIC_KEYS,
                "incomplete or reordered Wide numeric cases")
        for key, cell, ref in zip(NUMERIC_KEYS, cells, baseline["results"]):
            require(cell.get("layout") == "wide" and cell.get("sql_type") == matrix.REGISTRY[key].sql_type
                    and cell.get("definition") == fingerprint(asdict(matrix.REGISTRY[key]))
                    and cell.get("bytes") == ref["bytes"] and cell.get("oracle") == ref["oracle"]
                    and cell.get("files_sha256") == ref["files_sha256"],
                    f"part or oracle differs from pinned Linux x86-64 baseline for {key}")
            hot.check_cell(cell)
    require(builds["old"]["sdk_sha256"] != builds["new"]["sdk_sha256"], "SDK sources did not change")
    if check_source:
        require(data["measurement"] == bench.measurement() and data["hot_measurement"] == hot.measurement(),
                "measured Graviton sources changed")
    if campaign is not None:
        check_campaign_alignment(data, campaign, previous)


def validate(data, check_source=False, campaign=None):
    require(data.get("format") == 1 and data.get("benchmark") == "mergetree_wide_graviton"
            and set(data.get("campaigns", {})) == set(CAMPAIGNS), "archive needs primary and repeat runs")
    previous = previous_archive()
    runs = data["campaigns"]
    for name in CAMPAIGNS:
        validate_run(runs[name], previous, check_source, campaign)
    primary, repeat = (runs[name] for name in CAMPAIGNS)
    require(datetime.fromisoformat(repeat["started"]) > datetime.fromisoformat(primary["finished"]),
            "repeat campaign started before the primary campaign finished")
    require(primary["host"] == repeat["host"] and primary["cpus"] == repeat["cpus"]
            and primary["builds"] == repeat["builds"] and primary["cpp"] == repeat["cpp"]
            and primary["measurement"] == repeat["measurement"]
            and primary["hot_measurement"] == repeat["hot_measurement"],
            "repeat campaign changed host, CPU affinity, build, or measurement sources")
    for version in hot.GENERATORS:
        left, right = primary["generators"][version], repeat["generators"][version]
        require((left["fixtures_sha256"], left["generator"], left["generator_sha256"])
                == (right["fixtures_sha256"], right["generator"], right["generator_sha256"]),
                "repeat campaign changed fixture identity")
        for a, b in zip(left["results"], right["results"]):
            require(tuple(a[key] for key in ("key", "sql_type", "definition", "bytes", "oracle", "files_sha256"))
                    == tuple(b[key] for key in ("key", "sql_type", "definition", "bytes", "oracle", "files_sha256")),
                    "repeat campaign changed a part or oracle")


def check_fixtures(data, campaign, generator, directory):
    directory, spec, by_key = hot.fixture_set(directory, generator)
    series = data["campaigns"][campaign]["generators"][generator]
    require(digest(directory / "manifest.json") == series["fixtures_sha256"]
            and spec["generator_sha256"] == series["generator_sha256"], "fixture manifest changed")
    cells = {cell["key"]: cell for cell in series["results"]}
    for key, meta in by_key.items():
        require(fingerprint(meta["files"]) == cells[key]["files_sha256"]
                and meta["oracle"] == cells[key]["oracle"], f"fixture files differ for {key}")


def describe(name, run, generator, cell):
    row = hot_report.describe(bench.HOST, generator, cell)
    row.update(campaign=name, cpu=run["host"]["cpu"], cpu_set=",".join(map(str, run["cpus"])),
               old_sdk_sha256=run["builds"]["old"]["sdk_sha256"],
               new_sdk_sha256=run["builds"]["new"]["sdk_sha256"], cpp_revision=run["cpp"]["revision"])
    return row


def summary(data):
    return [describe(name, data["campaigns"][name], version, cell)
            for name in CAMPAIGNS for version in hot.GENERATORS
            for cell in data["campaigns"][name]["generators"][version]["results"]]


def csv_text(rows):
    stream = StringIO()
    writer = csv.DictWriter(stream, fieldnames=list(rows[0]), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)
    return stream.getvalue()


def load_runs(directory):
    directory = directory.resolve(strict=True)
    return {name: json.loads((directory / filename).read_text()) for name, filename in (
        ("primary", "hot-linux-arm64.json"), ("repeat", "repeat-linux-arm64.json"))}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--import-dir", type=Path, help="package primary and repeat native runs")
    mode.add_argument("--check", action="store_true", help="replay the archive and CSV")
    parser.add_argument("--check-source", action="store_true", help="compare measured code with current source")
    parser.add_argument("--fixtures-27", type=Path)
    parser.add_argument("--fixtures-26", type=Path)
    args = parser.parse_args(argv)
    campaign = hot_archive(check_source=args.check_source or bool(args.import_dir))
    if args.import_dir:
        data = dict(format=1, benchmark="mergetree_wide_graviton", campaigns=load_runs(args.import_dir))
        validate(data, check_source=True, campaign=campaign)
    else:
        data = json.loads(gzip.decompress(ARCHIVE.read_bytes()))
        validate(data, check_source=args.check_source, campaign=campaign)
    for name in CAMPAIGNS:
        for version, directory in zip(hot.GENERATORS, (args.fixtures_27, args.fixtures_26)):
            if directory:
                check_fixtures(data, name, version, directory)
    rendered = csv_text(summary(data))
    if args.import_dir:
        ARCHIVE.parent.mkdir(parents=True, exist_ok=True)
        ARCHIVE.write_bytes(gzip.compress(json.dumps(data, separators=(",", ":"), allow_nan=False).encode(), mtime=0))
        CSV.write_text(rendered)
    else:
        require(CSV.read_text() == rendered, "stale Graviton supplement CSV")
    reads = len(data["campaigns"]) * len(hot.GENERATORS) * len(NUMERIC_KEYS) * hot.ROUNDS * hot.SAMPLES * len(hot.ARMS)
    print(f"Checked {len(data['campaigns']) * len(hot.GENERATORS) * len(NUMERIC_KEYS)} rows, {reads} timed reads, no filtering")


if __name__ == "__main__":
    main()
