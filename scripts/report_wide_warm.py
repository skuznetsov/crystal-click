#!/usr/bin/env python3
"""Replay paired guarded and native Wide reads. Keep reader lifetimes separate."""
import argparse
from dataclasses import asdict
from datetime import datetime
import gzip
import json
from pathlib import Path
from statistics import median

import benchmark_wide_warm as bench
from mergetree_types import REGISTRY, digest, fingerprint, require
import mergetree_rowbinary_server as http
from report_mergetree_types import NUMERIC_KEYS, ROOT, quantiles
import report_wide_reuse as previous

HOSTS = previous.HOSTS
ARCHIVE = ROOT / "benchmarks/mergetree_types/wide-warm.json.gz"
CSV = ARCHIVE.with_name("wide-warm.csv")


def load(directory):
    return {version: {"hosts": {host: json.loads((directory / f"warm-{host}-{version}.json").read_text())
                                for host in HOSTS}} for version in bench.GENERATORS}


def validate_run(run, host, version, shared, prior):
    machine, sdk, cpp = run["host"], run["sdk"], run["cpp"]
    cpus = run["cpus"]
    pinned = isinstance(cpus, list) and len(cpus) == 1 and type(cpus[0]) is int and cpus[0] >= 0
    require(machine["platform"] == host and all(machine[k] for k in ("os", "cpu", "python"))
            and (pinned if host == "linux-x86_64" else cpus is None), "wrong native host or affinity")
    require(run["generator"] == version and (run["rows"], run["granularity"], run["rounds"],
            run["warmups"], run["samples"]) == (bench.ROWS, bench.ROWS, bench.ROUNDS, bench.WARMUPS,
                                               bench.SAMPLES), "wrong sampling protocol")
    require(datetime.fromisoformat(run["finished"]) > datetime.fromisoformat(run["started"]),
            "reversed measurement")
    sources = (run["measurement"], cpp["harness"], sdk["sdk_sha256"], sdk["benchmark_sha256"], sdk["probe_sha256"])
    fixtures = (run["fixtures_sha256"], run["generator_sha256"])
    require(cpp["revision"] == bench.REVISION and sdk["platform"] == host and sdk["flags"] == ["--release"]
            and sdk["compiler"].startswith("Crystal ") and sdk["candidate"] == bench.reuse.CANDIDATE
            and all(previous.sha(value) for value in (*sources, *fixtures, cpp["binary"], sdk["binary_sha256"])),
            "invalid build identity")
    require(shared.setdefault("sources", sources) == sources, "different benchmark sources")
    builds = (machine, cpus, sdk, cpp)
    require(shared.setdefault(host, builds) == builds, "different machines or binaries between fixture sets")
    require(shared.setdefault(version, fixtures) == fixtures, "different physical fixtures")
    if prior:
        require(machine == prior["host"] and sdk == prior["build"] and fixtures ==
                (prior["fixtures_sha256"], prior["generator_sha256"]), "different original SDK or fixtures")
    require([c["key"] for c in run["results"]] == NUMERIC_KEYS, "incomplete numeric cases")
    for i, cell in enumerate(run["results"]):
        key = cell["key"]
        require(cell["layout"] == "wide" and cell["sql_type"] == REGISTRY[key].sql_type
                and cell["definition"] == fingerprint(asdict(REGISTRY[key]))
                and cell["bytes"] == bench.ROWS * http.CASES[key][1]
                and previous.sha(cell["oracle"]) and previous.sha(cell["files_sha256"]), "wrong fixture")
        identity = tuple(cell[k] for k in previous.IDENTITY)
        require(shared.setdefault((version, key), identity) == identity, "unpaired part or oracle")
        if prior:
            require(identity == tuple(prior["results"][i][k] for k in previous.IDENTITY), "original part changed")
        bench.check_cell(cell)


def validate(data, check_source=False, check_original=False):
    require(set(data) == set(bench.GENERATORS), "wrong generator sets")
    shared = {}
    if check_original:
        original = json.loads(gzip.decompress(previous.ARCHIVE.read_bytes()))
    for version in bench.GENERATORS:
        hosts = data[version]["hosts"]
        require(set(hosts) == set(HOSTS), "missing host")
        for host in HOSTS:
            prior = None
            if check_original:
                prior = (original["generated27"] if version.startswith("27.") else original)["hosts"][host]
            validate_run(hosts[host], host, version, shared, prior)
    for key in NUMERIC_KEYS:
        primary, transfer = (shared[(v, key)] for v in bench.GENERATORS)
        require(primary[:-1] == transfer[:-1] and primary[-1] != transfer[-1],
                "need distinct part files with the same output")
    if check_source:
        require(shared["sources"] == (bench.measurement(), fingerprint(bench.cpp.harness_source()),
                bench.reuse.sources(ROOT), bench.reuse.source_fingerprint(), digest(bench.reuse.PROBE)),
                "measured sources changed")


def describe(host, version, cell):
    row = dict(host=host, generator=version, sql_type=cell["sql_type"], rows=bench.ROWS,
               rounds=bench.ROUNDS, samples_per_round=bench.SAMPLES)
    groups = cell["rounds"]

    def distribution(name, values):
        row[name + "_p50_ns"], row[name + "_p95_ns"] = quantiles(values)

    def samples(group, arm):
        if arm == "retained":
            return group[arm]["samples"]
        return group[arm]["scans"][bench.WARMUPS:]

    def round_medians(arm):
        return [median(s["read_ns"] for s in samples(g, arm)) for g in groups]

    distribution("sdk_setup", [g["retained"]["setup_ns"] for g in groups])
    sdk = round_medians("retained")
    for arm in bench.ARMS:
        scans = [s for g in groups for s in samples(g, arm)]
        distribution(arm + "_read", [s["read_ns"] for s in scans])
        if arm == "retained":
            continue
        row[arm + "_hits"] = sum(s["mark_cache_hits"] for s in scans)
        row[arm + "_fd_reads"] = sum(s["fd_reads"] for s in scans)
        row[arm + "_blocks"] = sum(s["blocks"] for s in scans)
        row[arm + "_over_sdk"] = round(row[arm + "_read_p50_ns"] / row["retained_read_p50_ns"], 6)
        wins = [left < right for left, right in zip(sdk, round_medians(arm))]
        row["sdk_wins_vs_" + arm] = sum(wins)
        row["sdk_first_wins_vs_" + arm] = sum(win for win, g in zip(wins, groups)
                                              if g["order"].index("retained") < g["order"].index(arm))
        if arm == "warm":
            distribution("warm_prepare", [s["prepare_ns"] for s in scans])
            distribution("warm_prepare_read", [s["prepare_ns"] + s["read_ns"] for s in scans])
    return row


def summary(data):
    return [describe(host, version, cell) for version in bench.GENERATORS for host in HOSTS
            for cell in data[version]["hosts"][host]["results"]]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--import-dir", type=Path, help="package two generators from each native host")
    mode.add_argument("--check", action="store_true", help="replay the archived comparison")
    parser.add_argument("--check-source", action="store_true", help="compare current measurement sources")
    parser.add_argument("--check-original", action="store_true", help="match original SDK builds and server fixtures")
    parser.add_argument("--fixtures27", type=Path)
    parser.add_argument("--fixtures26", type=Path)
    args = parser.parse_args()
    data = load(args.import_dir) if args.import_dir else json.loads(gzip.decompress(ARCHIVE.read_bytes()))
    validate(data, args.check_source or bool(args.import_dir), args.check_original)
    for version, path in zip(bench.GENERATORS, (args.fixtures27, args.fixtures26)):
        if path:
            previous.check_fixtures(data[version], path)
    rows = summary(data)
    table = previous.csv_text(rows)
    if args.import_dir:
        ARCHIVE.write_bytes(gzip.compress(json.dumps(data, separators=(",", ":"), allow_nan=False).encode(), mtime=0))
        CSV.write_text(table)
    else:
        require(CSV.read_text() == table, "stale warm comparison CSV")
    count = len(rows) * bench.ROUNDS * bench.SAMPLES
    print(f"Checked {len(rows)} cases, {count * len(bench.ARMS)} measured reads, {count} primary MarkCache hits")


if __name__ == "__main__":
    main()
