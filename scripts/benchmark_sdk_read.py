#!/usr/bin/env python3
"""Measure validated SDK reads on an isolated loopback ClickHouse server.

Each case starts a fresh process with two warmups. Report per-sample data,
nearest-rank latency percentiles and client high-water RSS in a JSON file.
Requires macOS time or GNU time at /usr/bin/time.
"""
from __future__ import annotations

import argparse
import json
import math
import os
from pathlib import Path
import platform
import re
import statistics
import subprocess
import sys
import tempfile
import time

from check_native_client import ROOT, Server

MODES = ("columns", "views", "rows", "records", "native", "buffered", "row_binary")


def measure(probe, mode, port, rows, repeats):
    darwin = sys.platform == "darwin"
    options = ["-l"] if darwin else ["-f", "%M maximum resident set size"]
    proc = subprocess.run(["/usr/bin/time", *options, str(probe), mode, str(port), str(rows), str(repeats)],
                          text=True, capture_output=True, timeout=600)
    if proc.returncode:
        raise RuntimeError(f"{mode} failed: {proc.stderr[:1600]}")
    peak = re.search(r"(\d+)\s+maximum resident set size", proc.stderr)
    samples = [json.loads(line) for line in proc.stdout.splitlines()]
    if not peak or len(samples) != repeats or any(s["rows"] != rows for s in samples):
        raise ValueError(f"incomplete samples for {mode}")
    elapsed = sorted(s["elapsed_ms"] for s in samples)
    median = statistics.median(elapsed)
    return {"mode": mode, "rows": rows, "samples": samples, "median_ms": median,
            "p95_ms": elapsed[math.ceil(0.95 * repeats) - 1],
            "first_median_ms": statistics.median(s["first_ms"] for s in samples),
            "million_rows_per_s": rows / median / 1000,
            "mean_cpu_ms": statistics.mean(s["cpu_ms"] for s in samples),
            "allocated_per_row": statistics.median(s["allocated"] for s in samples) / rows,
            "peak_mib": int(peak[1]) / (1024 ** 2 if darwin else 1024)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", required=True, type=Path)
    parser.add_argument("--report", required=True, type=Path)
    parser.add_argument("--rows", type=int, action="append", help="repeat to measure scaling")
    parser.add_argument("--repeats", type=int, default=25)
    parser.add_argument("--reverse", action="store_true", help="reverse path order for a second run")
    args = parser.parse_args()
    workloads = args.rows or [65536, 655360]
    if min(workloads) <= 0 or args.repeats < 1:
        parser.error("rows and repeats must be positive")
    result = {"platform": platform.platform(), "machine": platform.machine(),
              "crystal": subprocess.check_output(["crystal", "version"], text=True).strip(),
              "warmups": 2, "repeats": args.repeats, "cases": []}
    with tempfile.TemporaryDirectory(prefix="sdk-read-") as tmp:
        base = Path(tmp).resolve()
        probe = base / "probe"
        start = time.monotonic()
        subprocess.run(["crystal", "build", "--release", "benchmarks/sdk_read.cr", "-o", str(probe)],
                       cwd=ROOT, env=dict(os.environ, CRYSTAL_CACHE_DIR=str(base / "cache")), check=True)
        result["fresh_cache_build_s"] = time.monotonic() - start
        with Server(args.clickhouse.resolve(strict=True), base / "server") as server:
            result["clickhouse"] = server.version
            for rows in workloads:
                for mode in (reversed(MODES) if args.reverse else MODES):
                    case = measure(probe, mode, server.tcp, rows, args.repeats)
                    result["cases"].append(case)
                    print(f"{server.version} {rows:>8} {mode:>10} {case['million_rows_per_s']:.2f} M rows/s "
                          f"median {case['median_ms']:.2f} ms, p95 {case['p95_ms']:.2f} ms", flush=True)
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(result, indent=2) + "\n")


if __name__ == "__main__":
    main()
