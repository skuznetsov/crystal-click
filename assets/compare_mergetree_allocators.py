#!/usr/bin/env python3
"""Interleave two Linux ClickHouse builds on the same inputs after the main runs."""
import argparse
import json
from pathlib import Path
import statistics

from compact_nested_read_rows import (LAYOUTS, SOURCE_REVISIONS, digest, layout_files,
                                      native, require)

LABELS = ("musl", "jemalloc")
PAIRS = 4
SAMPLES = 20


def pairs():
    for pair in range(PAIRS):
        for label in (LABELS if pair % 2 == 0 else reversed(LABELS)):
            yield pair + 1, label


def inputs(base, version):
    reader = (base / f"plain-{version}").resolve(strict=True)
    campaign = base / f"linux-{version}"
    env = json.loads((campaign / "environment.json").read_text())
    require(env["clickhouse_source"] == version and env["source_revision"] == SOURCE_REVISIONS[version],
            "unexpected ClickHouse campaign")
    require(env["cpp_sha256"] == digest(reader), "reader differs from the measured binary")
    return reader, campaign


def run(musl, jemalloc):
    import resource

    for version in SOURCE_REVISIONS:
        readers = {label: inputs(base, version) for label, base in zip(LABELS, (musl, jemalloc))}
        require(digest(readers["musl"][0]) != digest(readers["jemalloc"][0]), "identical C++ builds")
        campaign = readers["musl"][1]
        for layout, marks in LAYOUTS.items():
            fixtures = campaign / "parts-forward"
            part, oracle, hashes = layout_files(fixtures, layout)
            other = layout_files(readers["jemalloc"][1] / "parts-forward", layout)
            require(hashes == other[2], "different campaign inputs")
            for pair, label in pairs():
                args = argparse.Namespace(cpp=readers[label][0], scratch=campaign / "tmp", samples=SAMPLES,
                                          profile=False, clickhouse_source=version)
                before = resource.getrusage(resource.RUSAGE_CHILDREN)
                scans = native(args, part, oracle, marks)
                after = resource.getrusage(resource.RUSAGE_CHILDREN)
                yield dict(version=version, layout=layout, pair=pair, config=label,
                           minor_faults=after.ru_minflt - before.ru_minflt,
                           major_faults=after.ru_majflt - before.ru_majflt,
                           read_ns=[round(scan["read_ms"] * 1e6) for scan in scans])
            require(layout_files(fixtures, layout) == (part, oracle, hashes), "fixture changed")


def report(rows):
    expected = [(version, layout, pair, label) for version in SOURCE_REVISIONS
                for layout in LAYOUTS for pair, label in pairs()]
    require(len(rows) == len(expected), "incomplete allocator comparison")
    groups = {}
    for row, key in zip(rows, expected):
        require(tuple(row[k] for k in ("version", "layout", "pair", "config")) == key,
                "unexpected allocator process order")
        ns = row["read_ns"]
        require(len(ns) == SAMPLES and all(type(n) is int and n > 0 for n in ns), "invalid read timings")
        require(all(type(row[k]) is int and row[k] >= 0 for k in ("minor_faults", "major_faults")),
                "invalid fault count")
        groups.setdefault((key[0], key[1], key[3]), []).append(row)
    lines = ["| ClickHouse | Layout | musl µs | jemalloc µs | musl minor faults | jemalloc minor faults |",
             "| --- | --- | --- | --- | --- | --- |"]
    for version in SOURCE_REVISIONS:
        for layout in LAYOUTS:
            arms = [groups[version, layout, label] for label in LABELS]
            times = [statistics.median(n for r in arm for n in r["read_ns"]) / 1000 for arm in arms]
            faults = [statistics.median(r["minor_faults"] for r in arm) for arm in arms]
            values = " | ".join(f"{n:.1f}" for n in times + faults)
            lines.append(f"| {version} | {layout} | {values} |")
    major = sum(r["major_faults"] for r in rows)
    return "\n".join(lines) + f"\n\nMajor faults across all {len(rows)} processes totaled {major}."


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    replay = commands.add_parser("run", help="use two build roots with plain-VERSION binaries and linux-VERSION results")
    for field in ("musl", "jemalloc", "output"):
        replay.add_argument("--" + field, type=Path, required=True)
    commands.add_parser("report").add_argument("path", type=Path)
    args = parser.parse_args()
    if args.action == "run":
        if args.output.exists():
            parser.error("output already exists")
        rows = list(run(args.musl, args.jemalloc))
        text = report(rows)
        with args.output.open("x") as stream:
            for row in rows:
                print(json.dumps(row), file=stream)
        print(text)
    else:
        print(report([json.loads(line) for line in args.path.read_text().splitlines()]))


if __name__ == "__main__":
    main()
