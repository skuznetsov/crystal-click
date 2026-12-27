#!/usr/bin/env python3
"""Validate and summarize the paired three-reader Wide timing campaign."""

import argparse
import csv
from dataclasses import asdict
from datetime import datetime
import gzip
from io import StringIO
import json
from pathlib import Path
from statistics import median

import benchmark_wide_hot as bench
import benchmark_wide_reuse as reuse
import mergetree_rowbinary_server as http
from mergetree_types import REGISTRY, checked_inputs, digest, fingerprint, require
from report_mergetree_types import NUMERIC_KEYS, ROOT, quantiles
import report_wide_warm as prior

HOSTS = prior.HOSTS
ARCHIVE = ROOT / "benchmarks/mergetree_types/wide-hot.json.gz"
CSV = ARCHIVE.with_name("wide-hot.csv")
IDENTITY = ("sql_type", "definition", "bytes", "oracle", "files_sha256")


def sha(value):
    return isinstance(value, str) and len(value) == 64 and all(c in "0123456789abcdef" for c in value)


def load(directory):
    return {"format": 1, "hosts": {
        host: json.loads((directory / f"hot-{host}.json").read_text()) for host in HOSTS}}


def original_archive():
    data = json.loads(gzip.decompress(prior.ARCHIVE.read_bytes()))
    prior.validate(data, check_original=True)
    return data


def validate(data, check_source=False):
    require(data.get("format") == 1 and set(data.get("hosts", {})) == set(HOSTS),
            "incomplete hot comparison archive")
    original = original_archive()
    shared, paired_inputs = {}, {}
    cross_host_build = None
    for host in HOSTS:
        run = data["hosts"][host]
        machine, cpus = run["host"], run["cpus"]
        pinned = isinstance(cpus, list) and len(cpus) == 1 and type(cpus[0]) is int and cpus[0] >= 0
        require(machine["platform"] == host and all(machine.get(k) for k in ("os", "cpu", "python"))
                and (pinned if host == "linux-x86_64" else cpus is None), "wrong native host or affinity")
        require(run["format"] == 1 and run["benchmark"] == "mergetree_wide_hot"
                and sha(run["measurement"])
                and datetime.fromisoformat(run["finished"]) > datetime.fromisoformat(run["started"]),
                "invalid hot run identity or timing")
        require(set(run["generators"]) == set(bench.GENERATORS), "missing fixture generator")

        new_sdk = run["new_sdk"]
        require(new_sdk["platform"] == host and new_sdk["flags"] == ["--release"]
                and new_sdk["candidate"] == reuse.CANDIDATE
                and isinstance(new_sdk.get("compiler"), str) and new_sdk["compiler"].startswith("Crystal 1.22.3")
                and all(sha(new_sdk.get(key)) for key in
                        ("sdk_sha256", "benchmark_sha256", "probe_sha256", "binary_sha256")),
                "invalid updated SDK build identity")
        sources = (new_sdk["sdk_sha256"], new_sdk["benchmark_sha256"], new_sdk["probe_sha256"])
        require(shared.setdefault("new_sources", sources) == sources,
                "updated SDK sources differ across hosts")
        require(shared.setdefault("measurement", run["measurement"]) == run["measurement"],
                "measurement source differs across hosts")
        if cross_host_build is None:
            cross_host_build = new_sdk
        else:
            fields = ("sdk_sha256", "benchmark_sha256", "probe_sha256", "flags", "candidate")
            require(tuple(new_sdk[key] for key in fields) == tuple(cross_host_build[key] for key in fields),
                    "updated SDK sources differ across hosts")

        for version in bench.GENERATORS:
            series, old = run["generators"][version], original[version]["hosts"][host]
            previous_fixtures = {"fixtures_sha256": old["fixtures_sha256"], "generator": old["generator"],
                                 "generator_sha256": old["generator_sha256"]}
            require(series["prior_fixtures"] == previous_fixtures and series["old_sdk"] == old["sdk"]
                    and series["cpp"] == old["cpp"], "old probe, C++ reader, or fixture pin changed")
            require(series["fixtures_sha256"] == old["fixtures_sha256"]
                    and series["generator"] == version and series["generator_sha256"] == old["generator_sha256"]
                    and (series["rows"], series["granularity"], series["rounds"], series["warmups"],
                         series["samples"]) == (bench.ROWS, bench.ROWS, bench.ROUNDS, bench.WARMUPS,
                                                bench.SAMPLES), "wrong hot sampling or input protocol")
            require(new_sdk["sdk_sha256"] != old["sdk"]["sdk_sha256"]
                    and new_sdk["probe_sha256"] == old["sdk"]["probe_sha256"]
                    and new_sdk["compiler"] == old["sdk"]["compiler"],
                    "new arm must update the SDK and retain the old probe/compiler")
            require(len(series["results"]) == len(NUMERIC_KEYS)
                    and [cell.get("key") for cell in series["results"]] == NUMERIC_KEYS,
                    "incomplete or reordered numeric cases")
            old_cells = {cell["key"]: cell for cell in old["results"]}
            for key, cell in zip(NUMERIC_KEYS, series["results"]):
                expected = old_cells[key]
                require(cell["layout"] == "wide" and cell["sql_type"] == REGISTRY[key].sql_type
                        and cell["definition"] == fingerprint(asdict(REGISTRY[key]))
                        and type(cell["bytes"]) is int and cell["bytes"] == bench.ROWS * http.CASES[key][1]
                        and sha(cell["oracle"]) and sha(cell["files_sha256"]), "invalid Wide fixture witness")
                identity = tuple(cell[name] for name in IDENTITY)
                require(identity == tuple(expected[name] for name in IDENTITY),
                        "hot comparison did not use the previous part and oracle")
                paired_inputs.setdefault((host, key), {})[version] = identity
                bench.check_cell(cell)

    for host in HOSTS:
        for key in NUMERIC_KEYS:
            primary, transfer = (paired_inputs[(host, key)][version] for version in bench.GENERATORS)
            require(primary[:-1] == transfer[:-1] and primary[-1] != transfer[-1],
                    "generator transfer needs distinct parts with the same ordered output")
    if check_source:
        require(shared["measurement"] == bench.measurement(), "measured hot sources changed")
        require(cross_host_build["sdk_sha256"] == reuse.sources(ROOT)
                and cross_host_build["benchmark_sha256"] == reuse.source_fingerprint()
                and cross_host_build["probe_sha256"] == digest(reuse.PROBE),
                "updated SDK or probe source changed")


def scan_samples(group, arm):
    if arm == "same_reader":
        return group[arm]["scans"][bench.WARMUPS:]
    return group[arm]["samples"]


def describe(host, generator, cell):
    groups = cell["rounds"]
    row = dict(host=host, generator=generator, key=cell["key"], sql_type=cell["sql_type"], rows=bench.ROWS,
               fixture_bytes=cell["bytes"], rounds=len(groups), samples_per_round=bench.SAMPLES)
    medians = {}
    for arm in bench.ARMS:
        samples = [sample for group in groups for sample in scan_samples(group, arm)]
        row[f"{arm}_read_p50_ns"], row[f"{arm}_read_p95_ns"] = quantiles([sample["read_ns"] for sample in samples])
        medians[arm] = [median(sample["read_ns"] for sample in scan_samples(group, arm)) for group in groups]
    for arm in ("old", "new"):
        ratios, arm_wins, cpp_wins = [], 0, 0
        for current, reference in zip(medians[arm], medians["same_reader"]):
            require(reference > 0, "nonpositive C++ read time")
            ratios.append(current / reference)
            arm_wins += current < reference
            cpp_wins += reference < current
        row[f"{arm}_over_same_reader_ratio_p50"], row[f"{arm}_over_same_reader_ratio_p95"] = quantiles(ratios)
        row[f"{arm}_wins_vs_same_reader"] = arm_wins
        row[f"same_reader_wins_vs_{arm}"] = cpp_wins
    ratios = []
    for old, new in zip(medians["old"], medians["new"]):
        require(old > 0, "nonpositive old SDK read time")
        ratios.append(new / old)
    row["new_over_old_ratio_p50"], row["new_over_old_ratio_p95"] = quantiles(ratios)
    row["new_wins_vs_old"] = sum(new < old for old, new in zip(medians["old"], medians["new"]))
    row["old_wins_vs_new"] = sum(old < new for old, new in zip(medians["old"], medians["new"]))
    return row


def summary(data):
    return [describe(host, version, cell)
            for version in bench.GENERATORS for host in HOSTS
            for cell in data["hosts"][host]["generators"][version]["results"]]


def csv_text(rows):
    output = StringIO()
    writer = csv.DictWriter(output, fieldnames=list(rows[0]), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)
    return output.getvalue()


def check_fixtures(data, generator, directory):
    directory = directory.resolve(strict=True)
    manifest_path = directory / "manifest.json"
    spec = json.loads(manifest_path.read_text())
    require(not spec["failures"] and spec["generator"] == generator
            and (spec["rows"], spec["granularity"]) == (bench.ROWS, bench.ROWS),
            "wrong fixture generator or geometry")
    wide = {item["key"]: item for item in spec["fixtures"] if item["layout"] == "wide"}
    require(set(wide) == set(NUMERIC_KEYS), "incomplete Wide fixture set")
    for host in HOSTS:
        series = data["hosts"][host]["generators"][generator]
        require(digest(manifest_path) == series["fixtures_sha256"]
                and spec["generator_sha256"] == series["generator_sha256"], "fixture manifest changed")
        cells = {cell["key"]: cell for cell in series["results"]}
        for key, item in wide.items():
            checked_inputs(directory, item)
            cell = cells[key]
            require(item["sql_type"] == cell["sql_type"] and item["bytes"] == cell["bytes"]
                    and item["oracle"] == cell["oracle"]
                    and fingerprint(item["files"]) == cell["files_sha256"], f"fixture files differ for {key}")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--import-dir", type=Path, help="package one raw run from each native host")
    mode.add_argument("--check", action="store_true", help="replay the packaged archive and CSV")
    parser.add_argument("--check-source", action="store_true", help="compare measured sources with current sources")
    parser.add_argument("--fixtures27", type=Path, help="rehash ClickHouse 27.1-generated fixtures")
    parser.add_argument("--fixtures26", type=Path, help="rehash ClickHouse 26.12-generated fixtures")
    args = parser.parse_args(argv)
    if args.import_dir:
        data = load(args.import_dir.resolve(strict=True))
        validate(data, check_source=True)
    else:
        data = json.loads(gzip.decompress(ARCHIVE.read_bytes()))
        validate(data, check_source=args.check_source)
    for version, path in zip(bench.GENERATORS, (args.fixtures27, args.fixtures26)):
        if path:
            check_fixtures(data, version, path)
    rows = summary(data)
    rendered_csv = csv_text(rows)
    if args.import_dir:
        ARCHIVE.parent.mkdir(parents=True, exist_ok=True)
        ARCHIVE.write_bytes(gzip.compress(json.dumps(data, separators=(",", ":"), allow_nan=False).encode(),
                                          mtime=0))
        CSV.write_text(rendered_csv)
    else:
        require(CSV.read_text() == rendered_csv, "stale hot comparison CSV")
    scans = len(rows) * bench.ROUNDS * bench.SAMPLES
    print(f"Checked {len(rows)} host/generator/type rows, {scans * len(bench.ARMS)} timed reads, no filtering")


if __name__ == "__main__":
    main()
