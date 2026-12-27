#!/usr/bin/env python3
"""Preserve the diagnostic sessions separately from the paired read benchmark."""

import argparse
import gzip
import json
from pathlib import Path

from mergetree_types import digest, require
from report_mergetree_types import ROOT, quantiles
from report_wide_hot import csv_text

PROBE = ROOT / "benchmarks/mergetree_wide_hot_phases.cr"
ARCHIVE = ROOT / "benchmarks/mergetree_types/wide-hot-phases.json.gz"
CSV = ARCHIVE.with_name("wide-hot-phases.csv")
HOSTS = ("linux-x86_64", "macos-arm64", "linux-arm64")
ARMS = ("before", "after")
TYPES = ("UInt8", "UInt16", "UInt32", "UInt64", "Int64", "Float64")
PROBES = ("guard", "checksum", "copy")


def collect(directory):
    series = {}
    for host in HOSTS:
        series[host] = {}
        for arm in ARMS:
            path = directory / f"phase-{host}-{arm}.jsonl"
            series[host][arm] = [json.loads(line) for line in path.read_text().splitlines()]
    return dict(probe=digest(PROBE), hosts=series)


def summarize(host, arm, case):
    sessions = case["sessions"]
    require(len(sessions) == 60, "incomplete diagnostic sessions")
    for session in sessions:
        require(len(session["reads"]) == 64 and len(session["probes"]) == 8
                and all(set(p) == set(PROBES) for p in session["probes"]), "incomplete diagnostic session")
        times = [session["setup"], *session["reads"], *(t for p in session["probes"] for t in p.values())]
        require(all(type(t) is int and t > 0 for t in times), "invalid diagnostic time")
    measured = sessions[12:]
    result = dict(host=host, arm=arm, sql_type=case["type"], sessions=len(measured))

    def add(key, values):
        result[key + "_p50_ns"], result[key + "_p95_ns"] = quantiles(values)

    for key in PROBES:
        add(key, [p[key] for s in measured for p in s["probes"]])
    add("setup", [s["setup"] for s in measured])
    add("read3", [s["reads"][2] for s in measured])
    add("hot", [t for s in measured for t in s["reads"][12:]])
    for n in (1, 2, 3, 4, 8, 16, 32, 64):
        add(f"setup_and_{n}", [s["setup"] + sum(s["reads"][:n]) for s in measured])
    return result


def render(data):
    require(set(data["hosts"]) == set(HOSTS), "missing host")
    rows = []
    for host in HOSTS:
        series = data["hosts"][host]
        require(set(series) == set(ARMS), "missing reader")
        for arm in ARMS:
            require(tuple(c["type"] for c in series[arm]) == TYPES, "wrong diagnostic cases")
            rows.extend(summarize(host, arm, c) for c in series[arm])
    return csv_text(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--import-dir", type=Path)
    mode.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if args.import_dir:
        data = collect(args.import_dir)
        summary = render(data)
        ARCHIVE.write_bytes(gzip.compress(json.dumps(data, separators=(",", ":")).encode(), mtime=0))
        CSV.write_text(summary)
    else:
        data = json.loads(gzip.decompress(ARCHIVE.read_bytes()))
        require(data["probe"] == digest(PROBE) and CSV.read_text() == render(data), "stale diagnostics")
    print("Checked 36 diagnostic series, 60 sessions each, first 12 excluded from summaries")


if __name__ == "__main__":
    main()
