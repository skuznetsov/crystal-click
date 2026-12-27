#!/usr/bin/env python3
"""Reproduce the single-reader Compact benchmark or audit its published table."""
import argparse
import csv
import json
import math
from pathlib import Path
import platform
import statistics
import subprocess
import sys

from compact_nested_read_rows import (DEFAULT_SOURCE, LAYOUTS, SOURCE_REVISIONS, digest,
                                      source_revision, summarize)

ROOT = Path(__file__).resolve().parents[1]
ORDERS = (("crystal", "cpp"), ("cpp", "crystal"))
HEADER = "run,layout,pair,reader,read_ns,write_ns\n"
SAMPLES = 20


def write_process(output, run, name, pair, reader, samples):
    """One line per process. The two space-separated vectors share scan indices."""
    for row in samples:
        if not math.isclose(row["read_ms"] + row["write_ms"], row["total_ms"]):
            raise ValueError("inconsistent per-scan sum")
    columns = [" ".join(str(round(row[key] * 1e6)) for row in samples)
               for key in ("read_ms", "write_ms")]
    csv.writer(output, lineterminator="\n").writerow([run, name, pair + 1, reader, *columns])


def report(source):
    if source.readline() != HEADER:
        raise ValueError("unexpected timing file header")
    rows = list(csv.reader(source))
    pairs, extra = divmod(len(rows), 2 * len(LAYOUTS) * 2)
    if extra or pairs < 2 or pairs % 2:
        raise ValueError("expected two complete, balanced runs")
    lines = []
    records = iter(rows)
    for run, layouts in (("forward", LAYOUTS), ("reverse", reversed(LAYOUTS))):
        lines.extend([f"### {run.title()} order", "",
                      "| Layout | Phase | ClickHouse µs | CrystalClick µs | CH / CC | CC lower |",
                      "| --- | --- | --- | --- | --- | --- |"])
        for name in layouts:
            series = {"cpp": [], "crystal": []}
            for pair in range(pairs):
                for reader in ORDERS[pair % 2]:
                    record = next(records)
                    if len(record) != 6 or record[:4] != [run, name, str(pair + 1), reader]:
                        raise ValueError("unexpected process order")
                    read, write = ([int(ns) for ns in col.split()] for col in record[4:])
                    if len(read) != SAMPLES or len(write) != SAMPLES or min(read + write) <= 0:
                        raise ValueError("incomplete or nonpositive scan timings")
                    series[reader].extend(dict(Read=r, Write=w, Sum=r + w) for r, w in zip(read, write))
            cpp, crystal = series["cpp"], series["crystal"]
            native, sdk = summarize(cpp), summarize(crystal)
            for phase in ("Read", "Write", "Sum"):
                def median(arm, start):
                    return statistics.median(s[phase] for s in arm[start:start + SAMPLES])

                wins = sum(median(crystal, i) < median(cpp, i) for i in range(0, len(cpp), SAMPLES))
                times = [" / ".join(f"{ns / 1000:.1f}" for ns in stats[phase]) for stats in (native, sdk)]
                ratio = native[phase][0] / sdk[phase][0]
                lines.append(f"| {name} | {phase} | {times[0]} | {times[1]} | {ratio:.2f}× | {wins}/{pairs} |")
        lines.append("")
    return "\n".join(lines)


def benchmark(args):
    source = getattr(args, "clickhouse_source", DEFAULT_SOURCE)
    revision = source_revision(source)
    work = args.work.absolute()
    generator = args.clickhouse.resolve(strict=True)
    cpp = args.cpp.resolve(strict=True)
    if args.pairs < 2 or args.pairs % 2:
        raise ValueError("use an even number of pairs >= 2")
    if args.profile_cpp:
        profile_cpp = args.profile_cpp.resolve(strict=True)
        if profile_cpp.samefile(cpp):
            raise ValueError("supply a separate instrumented ClickHouse binary")
    work.mkdir(parents=True, exist_ok=False)
    tmp = work / "tmp"
    tmp.mkdir()
    probe = work / "crystal-reader"
    build = ["crystal", "build", "--release", "benchmarks/compact_columnar_mark_probe.cr"]
    subprocess.run([*build, "-o", probe], cwd=ROOT, check=True)
    metadata = {
        "os": platform.platform(), "machine": platform.machine(), "python": platform.python_version(),
        "compiler": subprocess.check_output(["crystal", "--version"], text=True).strip(),
        "generator": subprocess.check_output([generator, "local", "--query", "SELECT version()"], text=True).strip(),
        "generator_sha256": digest(generator), "clickhouse_source": source, "source_revision": revision,
        "crystal_sha256": digest(probe), "cpp_sha256": digest(cpp),
    }
    (work / "environment.json").write_text(json.dumps(metadata, indent=2) + "\n")
    driver = [sys.executable, "-B", ROOT / "scripts/compact_nested_read_rows.py",
              "--crystal", probe, "--cpp", cpp, "--scratch", tmp, "--skip-native-allocations",
              "--samples", str(SAMPLES), "--clickhouse-source", source]
    runs = {}
    for run in ("forward", "reverse"):
        parts = work / f"parts-{run}"
        subprocess.run(["bash", ROOT / "scripts/generate_compact_nested_readrows_fixtures.sh",
                        generator, parts], check=True)
        output = work / f"{run}.json"
        subprocess.run([*driver, "--fixtures", parts, "--output", output, "--pairs", str(args.pairs),
                        *(["--reverse-layouts"] if run == "reverse" else [])], check=True)
        result = json.loads(output.read_text())
        if any(result[k] != metadata[k] for k in ("clickhouse_source", "source_revision", "cpp_sha256", "crystal_sha256")):
            raise ValueError("reader changed between runs")
        if (result["orders"] != [list(order) for order in ORDERS] or result["crystal_mode"] != "immutable"
                or result["pairs"] != args.pairs or result["samples"] != SAMPLES):
            raise ValueError("unexpected benchmark configuration")
        runs[run] = result["layouts"]

    if args.profile_cpp:
        profile = work / "profile-crystal"
        subprocess.run([*build, "-Dnested_columnar_profile", "-o", profile], cwd=ROOT, check=True)
        subprocess.run([*driver, "--fixtures", work / "parts-forward", "--output", work / "profile.json",
                        "--pairs", "4", "--profile-crystal", profile,
                        "--profile-cpp", profile_cpp], check=True)

    timings = work / "scans.csv"
    with timings.open("x", newline="") as out:
        out.write(HEADER)
        for run, layouts in runs.items():
            for name, layout in layouts.items():
                for pair in range(args.pairs):
                    for reader in ORDERS[pair % 2]:
                        scans = layout["samples"][reader][pair * SAMPLES:(pair + 1) * SAMPLES]
                        write_process(out, run, name, pair, reader, scans)
    with timings.open() as source:
        table = report(source)
    (work / "tables.md").write_text(table)
    print(table)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_subparsers(dest="action", required=True)
    run = actions.add_parser("run", help="build Crystal, generate two fixture sets and benchmark both readers")
    for name in ("clickhouse", "cpp", "work"):
        run.add_argument("--" + name, type=Path, required=True)
    run.add_argument("--clickhouse-source", choices=SOURCE_REVISIONS, default=DEFAULT_SOURCE,
                     help="pinned ClickHouse source used by the C++ reader")
    run.add_argument("--pairs", type=int, default=20)
    run.add_argument("--profile-cpp", type=Path, help="also run a separate four-round counter check")
    replay = actions.add_parser("report", help="recompute tables from scans.csv with Python alone")
    replay.add_argument("scans", type=Path)
    args = parser.parse_args()
    if args.action == "report":
        with args.scans.open() as source:
            print(report(source), end="")
    else:
        benchmark(args)


if __name__ == "__main__":
    main()
