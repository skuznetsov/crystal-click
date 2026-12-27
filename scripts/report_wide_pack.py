#!/usr/bin/env python3
"""Validate and summarize the paired Wide packed-part campaign."""

import argparse
import csv
from datetime import datetime
import gzip
import hashlib
import io
import json
from math import ceil
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory

import benchmark_wide_pack as bench
import report_wide_scale as scale
from mergetree_types import require
from report_mergetree_types import ROOT

ARCHIVE = ROOT / "benchmarks/mergetree_types/wide-pack.json.gz"
CSV = ARCHIVE.with_name("wide-pack.csv")
WRITES_CSV = ARCHIVE.with_name("wide-pack-writes.csv")
ARMS = bench.ARMS
COMMON_FIELDS = ("measurement", "sdk", "baseline", "revision", "harness", "writer_harness", "inputs")
REPEAT_FIELDS = (*COMMON_FIELDS, "machine", "affinity", "binaries")
SIZE_FIELDS = ("key_bytes", "value_bytes", "part_bytes", "blocks", "key_blocks")
HASH_FIELDS = ("key_sha256", "value_sha256")

READ_CSV_FIELDS = (
    "host", "case", "layout",
    *(field for field in scale.CSV_FIELDS if field not in ("host", "case", "mode")),
    "sdk_vs_legacy_speedup_median", "cpp_vs_legacy_speedup_median",
    "sdk_vs_cpp_native_ratio_median", "sdk_vs_cpp_native_wins",
)
WRITE_CSV_FIELDS = (
    "host", "case", "rounds",
    "legacy_write_p50_ns", "legacy_write_p95_ns",
    "packed_write_p50_ns", "packed_write_p95_ns",
    "native_write_p50_ns", "native_write_p95_ns",
    "packed_vs_legacy_speedup_median", "packed_vs_legacy_wins",
    "packed_vs_native_speedup_median", "packed_vs_native_wins",
    *[f"{layout}_{field}" for layout in bench.LAYOUTS for field in (*SIZE_FIELDS, *HASH_FIELDS)],
)


def load(directory):
    return {"format": 1, "hosts": {
        host: json.loads((directory / f"pack-{host}.json").read_text()) for host in bench.HOSTS}}


def validate(data, check_source=False):
    require(data.get("format") == 1 and set(data.get("hosts", {})) == set(bench.HOSTS),
            "incomplete Wide pack archive")
    common = None
    for host in bench.HOSTS:
        run = data["hosts"][host]
        bench.validate(run, check_source=check_source)
        require(run["host"] == host, "run stored under the wrong host")
        pins = tuple(run[field] for field in COMMON_FIELDS)
        if common is None:
            common = pins
        else:
            require(pins == common, "pack sources or inputs differ across hosts")


def _part_streams(run):
    parts = run["parts"]
    require(set(parts) == set(bench.CASES), "wrong packed-part cases")
    for case in bench.CASES:
        require(set(parts[case]) == set(bench.LAYOUTS), "wrong packed-part layouts")
        for layout in bench.LAYOUTS:
            part = parts[case][layout]
            require(all(type(part.get(field)) is int and part[field] > 0 for field in SIZE_FIELDS),
                    "invalid packed-part size")
            require(all(isinstance(part.get(field), str) and len(part[field]) == 64
                        and set(part[field]) <= set("0123456789abcdef") for field in HASH_FIELDS),
                    "invalid packed-part stream digest")


def _check_streams(data):
    """Check byte sizes everywhere; permit and flag native host metadata variation."""
    warnings = []
    reference = {}
    per_host = {}
    for batch in data.values():
        for host, run in batch["hosts"].items():
            _part_streams(run)
            for case in bench.CASES:
                for layout in bench.LAYOUTS:
                    part = run["parts"][case][layout]
                    key = (case, layout)
                    sizes = tuple(part[name] for name in SIZE_FIELDS)
                    hashes = tuple(part[name] for name in HASH_FIELDS)
                    if key not in reference:
                        reference[key] = (sizes, hashes, host)
                    host_key = (case, layout, host)
                    if host_key in per_host:
                        require(per_host[host_key] == (sizes, hashes),
                                f"packed-part streams differ between repeats for {case}/{layout}/{host}")
                    else:
                        per_host[host_key] = (sizes, hashes)
                    if reference[key][2] == host:
                        continue
                    old_sizes, old_hashes, old_host = reference[key]
                    if layout == "native" and host != old_host:
                        require(sizes[:2] + sizes[3:] == old_sizes[:2] + old_sizes[3:],
                                f"native stream sizes differ for {case}")
                        if sizes[2] != old_sizes[2]:
                            warnings.append(f"native part metadata size differs across hosts for {case}: {old_host}, {host}")
                        if hashes != old_hashes:
                            warnings.append(f"native stream digest differs across hosts for {case}: {old_host}, {host}")
                    else:
                        require(sizes == old_sizes, f"packed-part sizes differ for {case}/{layout}")
                        require(hashes == old_hashes, f"packed-part stream digests differ for {case}/{layout}")
    return sorted(set(warnings))


def validate_campaign(data, check_source):
    require(set(data) == {"results", "repeat"}, "expected original and repeat runs")
    for batch in data.values():
        validate(batch, check_source=check_source)
    for host in bench.HOSTS:
        first, second = (data[name]["hosts"][host] for name in ("results", "repeat"))
        require(all(first[field] == second[field] for field in REPEAT_FIELDS)
                and datetime.fromisoformat(first["finished"]) < datetime.fromisoformat(second["started"]),
                "repeat changed builds, parts, host or measurement window")
    return _check_streams(data)


def check_publications(data):
    """Recompute every consumed generation's oracle and check identities across all hosts."""
    with TemporaryDirectory() as folder:
        oracles = {case: path.read_bytes() for case, path in bench.oracle_files(Path(folder)).items()}
    published = {}
    for batch in data.values():
        for run in batch["hosts"].values():
            for pair in run["pairs"]:
                for arm in ARMS:
                    got = pair[arm]["consumed"]
                    key = (pair["case"], got["version"])
                    if key not in published:
                        expected = bytearray(oracles[key[0]])
                        expected[-8] ^= key[1]
                        published[key] = got["part"], hashlib.sha256(expected).hexdigest()
                    require(published[key] == (got["part"], got["oracle"]),
                            "wrong generation or changed publication across builds")
    require(len({part for part, _ in published.values()}) == len(published),
            "different generations reused the same part")


def check_samples(data, directory):
    """Recompute worker summaries and ordered scan digests before archiving."""
    total = 0
    for host, run in data["hosts"].items():
        path = directory / f"pack-{host}.samples.gz"
        with gzip.open(path, "rt") as stream:
            for pair, spec in zip(run["pairs"], bench.schedule(host), strict=True):
                for arm in spec["order"]:
                    line = stream.readline()
                    require(line, "missing pack samples")
                    recorded, role, workers = json.loads(line)
                    require(recorded == spec and role == arm, "misordered pack samples")
                    for worker in workers:
                        reads = worker["reads"]
                        require(len(reads) == bench.SCANS and all(type(n) is int and n > 0 for n in reads),
                                "missing or invalid pack sample")
                        total += len(reads)
                    require([bench.summarize(worker) for worker in workers] == pair[arm]["workers"],
                            "timing summaries do not match the raw observations")
            require(not stream.read(1), "extra pack samples")
    return total


def summary(data, repeat=None):
    rows = []
    for host in bench.HOSTS:
        runs = [data["hosts"][host]]
        if repeat:
            runs.append(repeat["hosts"][host])
        pairs = []
        for offset, run in enumerate(runs):
            pairs.extend(dict(pair, round=pair["round"] + offset * bench.ROUNDS) for pair in run["pairs"])
        indexed = {}
        for pair in pairs:
            key = (pair["case"], pair["layout"], pair["count"], pair["round"])
            require(key not in indexed, "duplicate packed reader round")
            indexed[key] = pair
        for case in bench.CASES:
            for layout in bench.LAYOUTS:
                by_count = {
                    count: sorted((pair for pair in pairs
                                   if pair["case"] == case and pair["layout"] == layout and pair["count"] == count),
                                  key=lambda pair: pair["round"])
                    for count in bench.COUNTS[host]
                }
                baseline = {
                    arm: [scale.round_values(group, arm, 1)["million_rows_per_sec"]
                          for group in by_count[1]]
                    for arm in ARMS
                }
                for count, groups in by_count.items():
                    row = scale.describe(host, case, "writing", count, groups, baseline)
                    row["layout"] = layout
                    for arm in ARMS:
                        ratios = []
                        for pair in groups:
                            actual = scale.round_values(pair, arm, count)["million_rows_per_sec"]
                            legacy = indexed[(case, "legacy", count, pair["round"])]
                            reference = scale.round_values(legacy, arm, count)["million_rows_per_sec"]
                            require(actual > 0 and reference > 0, "nonpositive reader throughput")
                            ratios.append(actual / reference)
                        row[f"{arm}_vs_legacy_speedup_median"] = median(ratios)
                    # This second comparison allows each engine to use its own layout.
                    native_ratios = [
                        scale.round_values(group, "sdk", count)["million_rows_per_sec"] /
                        scale.round_values(indexed[(case, "native", count, group["round"])],
                                           "cpp", count)["million_rows_per_sec"]
                        for group in groups
                    ]
                    row["sdk_vs_cpp_native_ratio_median"] = median(native_ratios)
                    row["sdk_vs_cpp_native_wins"] = sum(x > 1 for x in native_ratios)
                    rows.append({field: row[field] for field in READ_CSV_FIELDS})
    return rows


def _p95(values):
    ordered = sorted(values)
    return ordered[ceil(len(ordered) * 0.95) - 1]


def write_summary(data, repeat=None):
    rows = []
    for host in bench.HOSTS:
        runs = [data["hosts"][host]]
        if repeat:
            runs.append(repeat["hosts"][host])
        for case in bench.CASES:
            groups = [group for run in runs for group in run["write_groups"] if group["case"] == case]
            row = {"host": host, "case": case, "rounds": len(groups)}
            for layout in bench.LAYOUTS:
                samples = [duration for group in groups for duration in group[layout]]
                require(samples, "missing writer measurements")
                row[f"{layout}_write_p50_ns"] = median(samples)
                row[f"{layout}_write_p95_ns"] = _p95(samples)
            for variant in ("legacy", "native"):
                ratios = [median(group[variant]) / median(group["packed"]) for group in groups]
                wins = sum(median(group[variant]) > median(group["packed"]) for group in groups)
                key = "packed_vs_" + variant
                row[f"{key}_speedup_median"] = median(ratios)
                row[f"{key}_wins"] = wins
            part = runs[0]["parts"][case]
            for layout in bench.LAYOUTS:
                for field in (*SIZE_FIELDS, *HASH_FIELDS):
                    row[f"{layout}_{field}"] = part[layout][field]
            rows.append({field: row[field] for field in WRITE_CSV_FIELDS})
    return rows


def csv_text(rows, fields):
    output = io.StringIO()
    writer = csv.DictWriter(output, fieldnames=fields, lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)
    return output.getvalue()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--import-dir", type=Path, help="package results/ and repeat/ from all hosts")
    mode.add_argument("--check", action="store_true", help="replay the packaged archive and CSVs")
    parser.add_argument("--samples-dir", type=Path, help="also replay unarchived per-scan timings")
    parser.add_argument("--check-source", action="store_true", help="compare measured sources with current sources")
    args = parser.parse_args(argv)
    if args.import_dir:
        data = {name: load(args.import_dir / name) for name in ("results", "repeat")}
    else:
        data = json.loads(gzip.decompress(ARCHIVE.read_bytes()))
    warnings = validate_campaign(data, check_source=bool(args.import_dir or args.check_source))
    check_publications(data)
    samples = args.samples_dir or args.import_dir
    if samples:
        scans = sum(check_samples(batch, samples / name) for name, batch in data.items())
        print(f"Checked {scans} measured worker scans")
    rows = summary(data["results"], data["repeat"])
    writes = write_summary(data["results"], data["repeat"])
    rendered_csv = csv_text(rows, READ_CSV_FIELDS)
    rendered_writes = csv_text(writes, WRITE_CSV_FIELDS)
    if args.import_dir:
        ARCHIVE.parent.mkdir(parents=True, exist_ok=True)
        ARCHIVE.write_bytes(gzip.compress(json.dumps(data, separators=(",", ":"), allow_nan=False).encode(),
                                          mtime=0))
        CSV.write_text(rendered_csv)
        WRITES_CSV.write_text(rendered_writes)
    else:
        require(CSV.read_text() == rendered_csv, "stale Wide pack CSV")
        require(WRITES_CSV.read_text() == rendered_writes, "stale Wide pack writer CSV")
    for warning in warnings:
        print(f"WARNING: {warning}")
    print(f"Checked {len(rows)} host/case/layout/worker-count rows and "
          f"{sum(row['rounds'] for row in rows)} paired reader rounds")
    print(f"Checked {len(writes)} host/case writer rows and "
          f"{sum(row['rounds'] for row in writes)} paired writer rounds")


if __name__ == "__main__":
    main()
