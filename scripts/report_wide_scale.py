#!/usr/bin/env python3
"""Validate and summarize the paired parallel Wide reader and writer campaign."""

import argparse
import csv
from datetime import datetime
import gzip
import io
import json
from pathlib import Path
from statistics import median

import benchmark_wide_scale as bench
from mergetree_types import require
from report_mergetree_types import ROOT

ARCHIVE = ROOT / "benchmarks/mergetree_types/wide-scale.json.gz"
CSV = ARCHIVE.with_name("wide-scale.csv")
ARMS = bench.ARMS
PIN_FIELDS = ("measurement", "sdk", "harness", "inputs")
CSV_FIELDS = (
    "host", "case", "mode", "workers", "rounds",
    "sdk_wall_ns_median", "cpp_wall_ns_median",
    "sdk_million_rows_per_sec_median", "cpp_million_rows_per_sec_median",
    "sdk_scaling_vs_1_median", "cpp_scaling_vs_1_median",
    "sdk_read_p50_ns_median", "cpp_read_p50_ns_median",
    "sdk_slowest_read_p95_ns_median", "cpp_slowest_read_p95_ns_median",
    "sdk_wins", "cpp_wins", "ties", "sdk_cpp_throughput_ratio_median",
    "first_sdk_cpp_ratio_median", "repeat_sdk_cpp_ratio_median",
    "sdk_writer_completed_median", "cpp_writer_completed_median",
    "sdk_writer_versions_per_sec_median", "cpp_writer_versions_per_sec_median",
    "sdk_writer_call_ns_median", "cpp_writer_call_ns_median",
    "sdk_all_worker_overlap_fraction_median", "cpp_all_worker_overlap_fraction_median",
)


def load(directory):
    return {"format": 1, "hosts": {
        host: json.loads((directory / f"scale-{host}.json").read_text()) for host in bench.HOSTS}}


def validate(data, check_source=False):
    require(data.get("format") == 1 and set(data.get("hosts", {})) == set(bench.HOSTS),
            "incomplete Wide scale archive")
    common = None
    for host in bench.HOSTS:
        run = data["hosts"][host]
        bench.validate(run, check_source=check_source)
        require(run["host"] == host, "run stored under the wrong host")
        pins = tuple(run[field] for field in PIN_FIELDS)
        if common is None:
            common = pins
        else:
            require(pins == common, "scale sources or inputs differ across hosts")


def validate_campaign(data, check_source):
    require(set(data) == {"results", "repeat"}, "expected original and repeat runs")
    versions = {}
    for batch in data.values():
        validate(batch, check_source=check_source)
        for run in batch["hosts"].values():
            for pair in run["pairs"]:
                if pair["mode"] != "writing":
                    continue
                for arm in ARMS:
                    readback = pair[arm]["consumed"]
                    version = readback["version"]
                    identity = readback["oracle"], readback["part"]
                    require(1 <= version < 256 and versions.setdefault(version, identity) == identity,
                            "inconsistent publication across hosts or repeats")
    require(len(set(versions.values())) == len(versions), "different generations reused a readback")
    for host in bench.HOSTS:
        first, second = (data[k]["hosts"][host] for k in ("results", "repeat"))
        require(all(first[k] == second[k] for k in (*PIN_FIELDS, "machine", "binaries", "affinity"))
                and datetime.fromisoformat(first["finished"]) < datetime.fromisoformat(second["started"]),
                "repeat changed builds, hosts or measurement window")


def check_samples(data, directory):
    """Recompute every worker summary and ordered digest before archiving."""
    total = 0
    for host, run in data["hosts"].items():
        path = directory / f"scale-{host}.samples.gz"
        with gzip.open(path, "rt") as stream:
            for pair, spec in zip(run["pairs"], bench.schedule(host), strict=True):
                for arm in spec["order"]:
                    line = stream.readline()
                    require(line, "missing scale samples")
                    recorded, role, workers = json.loads(line)
                    require(recorded == spec and role == arm, "misordered scale samples")
                    for worker in workers:
                        reads = worker["reads"]
                        require(len(reads) == bench.SCANS and all(type(n) is int and n > 0 for n in reads),
                                "missing or invalid scale sample")
                        total += len(reads)
                    require([bench.summarize(worker) for worker in workers] == pair[arm]["workers"],
                            "timing summaries do not match the raw observations")
            require(not stream.read(1), "extra scale samples")
    return total


def round_values(group, arm, count):
    workers = group[arm]["workers"]
    require(len(workers) == count and all(worker["verified"] for worker in workers),
            "unverified or missing workers in scale summary")
    start = min(worker["start_ns"] for worker in workers)
    end = max(worker["end_ns"] for worker in workers)
    wall_ns = end - start
    overlap_start = max(worker["start_ns"] for worker in workers)
    overlap_end = min(worker["end_ns"] for worker in workers)
    overlap_ns = overlap_end - overlap_start
    require(wall_ns > 0 and overlap_ns > 0, "nonpositive wall time or missing all-worker overlap")
    rows = count * bench.SCANS * bench.ROWS
    million_rows_per_sec = rows * 1000 / wall_ns
    writes = group[arm].get("writes", [])
    completed = [write for write in writes if overlap_start <= write[2] <= overlap_end]
    return {
        "wall_ns": wall_ns,
        "million_rows_per_sec": million_rows_per_sec,
        "read_p50_ns": median(worker["p50_ns"] for worker in workers),
        "slowest_read_p95_ns": max(worker["p95_ns"] for worker in workers),
        "overlap_fraction": overlap_ns / wall_ns,
        "writer_completed": len(completed) if group["mode"] == "writing" else "",
        "writer_versions_per_sec": len(completed) * 1_000_000_000 / overlap_ns
        if group["mode"] == "writing" else "",
        "writer_call_ns": median(write[2] - write[1] for write in completed)
        if group["mode"] == "writing" and completed else "",
    }


def describe(host, case, mode, count, groups, baseline):
    require(len(groups) in (bench.ROUNDS, 2 * bench.ROUNDS), "incomplete scale rounds")
    per_arm = {arm: [round_values(group, arm, count) for group in groups] for arm in ARMS}
    wins = {"sdk": 0, "cpp": 0, "ties": 0}
    ratios = []
    for sdk, cpp in zip(per_arm["sdk"], per_arm["cpp"]):
        if sdk["million_rows_per_sec"] > cpp["million_rows_per_sec"]:
            wins["sdk"] += 1
        elif cpp["million_rows_per_sec"] > sdk["million_rows_per_sec"]:
            wins["cpp"] += 1
        else:
            wins["ties"] += 1
        require(cpp["million_rows_per_sec"] > 0, "nonpositive C++ throughput")
        ratios.append(sdk["million_rows_per_sec"] / cpp["million_rows_per_sec"])

    row = {"host": host, "case": case, "mode": mode, "workers": count, "rounds": len(groups),
           "sdk_wins": wins["sdk"], "cpp_wins": wins["cpp"], "ties": wins["ties"],
           "sdk_cpp_throughput_ratio_median": median(ratios),
           "first_sdk_cpp_ratio_median": median(ratios[:bench.ROUNDS]),
           "repeat_sdk_cpp_ratio_median": median(ratios[bench.ROUNDS:]) if len(groups) > bench.ROUNDS else ""}
    for arm in ARMS:
        samples = per_arm[arm]
        values = {
            "wall_ns_median": median(item["wall_ns"] for item in samples),
            "million_rows_per_sec_median": median(item["million_rows_per_sec"] for item in samples),
            "scaling_vs_1_median": median(item["million_rows_per_sec"] / ref
                                           for item, ref in zip(samples, baseline[arm], strict=True)),
            "read_p50_ns_median": median(item["read_p50_ns"] for item in samples),
            "slowest_read_p95_ns_median": median(item["slowest_read_p95_ns"] for item in samples),
            "all_worker_overlap_fraction_median": median(item["overlap_fraction"] for item in samples),
        }
        for key, value in values.items():
            row[f"{arm}_{key}"] = value
        for key in ("writer_completed", "writer_versions_per_sec", "writer_call_ns"):
            vals = [item[key] for item in samples]
            row[f"{arm}_{key}_median"] = median(vals) if vals and vals[0] != "" else ""
    return {key: row[key] for key in CSV_FIELDS}


def summary(data, repeat=None):
    rows = []
    for host in bench.HOSTS:
        run = data["hosts"][host]
        pairs = list(run["pairs"])
        if repeat:
            pairs.extend(dict(p, round=p["round"] + bench.ROUNDS) for p in repeat["hosts"][host]["pairs"])
        by_key = {}
        for pair in pairs:
            by_key.setdefault((pair["case"], pair["mode"], pair["count"]), []).append(pair)
        for case in bench.CASES:
            for mode in bench.MODES:
                baseline = {}
                for arm in ARMS:
                    base_groups = sorted(by_key[(case, mode, 1)], key=lambda pair: pair["round"])
                    baseline[arm] = [round_values(group, arm, 1)["million_rows_per_sec"]
                                     for group in base_groups]
                for count in bench.COUNTS[host]:
                    groups = by_key[(case, mode, count)]
                    groups = sorted(groups, key=lambda pair: pair["round"])
                    rows.append(describe(host, case, mode, count, groups, baseline))
    return rows


def csv_text(rows):
    output = io.StringIO()
    writer = csv.DictWriter(output, fieldnames=CSV_FIELDS, lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)
    return output.getvalue()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--import-dir", type=Path, help="package results/ and repeat/ from all hosts")
    mode.add_argument("--check", action="store_true", help="replay the packaged archive and CSV")
    parser.add_argument("--samples-dir", type=Path, help="also replay unarchived per-scan timings")
    parser.add_argument("--check-source", action="store_true", help="compare measured sources with current sources")
    args = parser.parse_args(argv)
    if args.import_dir:
        data = {name: load(args.import_dir / name) for name in ("results", "repeat")}
    else:
        data = json.loads(gzip.decompress(ARCHIVE.read_bytes()))
    validate_campaign(data, check_source=bool(args.import_dir or args.check_source))
    samples = args.samples_dir or args.import_dir
    if samples:
        scans = sum(check_samples(batch, samples / name) for name, batch in data.items())
        print(f"Checked {scans} measured worker scans")
    rows = summary(data["results"], data["repeat"])
    rendered_csv = csv_text(rows)
    if args.import_dir:
        ARCHIVE.parent.mkdir(parents=True, exist_ok=True)
        ARCHIVE.write_bytes(gzip.compress(json.dumps(data, separators=(",", ":"), allow_nan=False).encode(),
                                          mtime=0))
        CSV.write_text(rendered_csv)
    else:
        require(CSV.read_text() == rendered_csv, "stale Wide scale CSV")
    print(f"Checked {len(rows)} host/case/mode/worker-count rows and {sum(row['rounds'] for row in rows)} paired rounds")


if __name__ == "__main__":
    main()
