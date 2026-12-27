#!/usr/bin/env python3
"""Measure validated SDK reads on an isolated loopback ClickHouse server.

Each case starts a fresh process with two warmups. Groups cycle through
all variant orders. Report samples, latency percentiles and peak RSS in JSON.
The opt-in meter counts ReceiveSlabs reads, copies and storage reuse. Its extra IO
dispatch changes timing, so compare CPU only in ordinary builds.
Requires macOS time or GNU time at /usr/bin/time.
"""
from __future__ import annotations

import argparse
from itertools import permutations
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

MODES = ("columns", "views", "rows", "records", "native", "native_views",
         "native_stream", "native_unbuffered", "buffered", "row_binary")


def variant_orders(mode, probe, baseline, compare_scans, reverse):
    variants = [("current", probe, mode)]
    if baseline:
        variants.insert(0, ("baseline", baseline, mode))
    if compare_scans:
        # Only the current SDK needs to implement the sequential API.
        variants.append(("current", probe, "scan"))
    if reverse:
        variants.reverse()
    return list(permutations(variants))


def receive_reuse(counters):
    """Report total hits / requests at each size. Older probes lack these counters."""
    if all("slab_requests" not in sample for sample in counters):
        return ""
    parts = []
    for kind, kib in (("slab", 16), ("lane", 64), ("wide", 512)):
        hits = requests = 0
        for sample in counters:
            count = sample[kind + "_requests"]
            fresh = sample[kind + "_allocations"]
            if not 0 <= fresh <= count:
                raise ValueError(f"invalid {kind} allocation count")
            requests += count
            hits += count - fresh
        parts.append(f", {kib} KiB reused {hits}/{requests}")
    return "".join(parts)


def collection_cost(counters):
    """Average Linux collection CPU over all queries, including quiet ones."""
    if all("gc_cycles" not in c and "gc_cpu_ns" not in c for c in counters):
        return ""
    cycles = ns = 0
    for sample in counters:
        count, cpu = sample.get("gc_cycles"), sample.get("gc_cpu_ns")
        if (type(count) is not int or type(cpu) is not int or count < 0 or cpu < 0
                or (count == 0 and cpu != 0)):
            raise ValueError("incomplete or invalid collection counters")
        cycles += count
        ns += cpu
    return f", {cycles / len(counters):.2f} collections/query, {ns / len(counters) / 1e6:.3f} ms GC CPU/query"


def measure(probe, mode, port, rows, repeats, profile="fixed", block_size=8192):
    darwin = sys.platform == "darwin"
    options = ["-l"] if darwin else ["-f", "%M maximum resident set size"]
    proc = subprocess.run(["/usr/bin/time", *options, str(probe), mode, str(port), str(rows), str(repeats),
                           profile, str(block_size)],
                          text=True, capture_output=True, timeout=600)
    if proc.returncode:
        raise RuntimeError(f"{mode} failed: {proc.stderr[:1600]}")
    peak = re.search(r"(\d+)\s+maximum resident set size", proc.stderr)
    samples = [json.loads(line) for line in proc.stdout.splitlines()]
    if not peak or len(samples) != repeats or any(s["rows"] != rows for s in samples):
        raise ValueError(f"incomplete samples for {mode}")
    if any(s.get("block_size", 8192) != block_size for s in samples):
        raise ValueError("probe ignored the requested block size, rebuild it with the current harness")
    if mode == "scan" and any((s.get("full_blocks"), s.get("tail_rows")) != divmod(rows, block_size)
                              for s in samples):
        raise ValueError("unexpected or missing observed scan blocks, rebuild both probes with this harness")
    elapsed = sorted(s["elapsed_ms"] for s in samples)
    median = statistics.median(elapsed)
    return {"mode": mode, "rows": rows, "samples": samples, "median_ms": median,
            "p95_ms": elapsed[math.ceil(0.95 * repeats) - 1],
            "first_median_ms": statistics.median(s["first_ms"] for s in samples),
            "million_rows_per_s": rows / median / 1000,
            "median_cpu_ms": statistics.median(s["cpu_ms"] for s in samples),
            "mean_cpu_ms": statistics.mean(s["cpu_ms"] for s in samples),
            "allocated_per_row": statistics.median(s["allocated"] for s in samples) / rows,
            "peak_mib": int(peak[1]) / (1024 ** 2 if darwin else 1024)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", required=True, type=Path)
    parser.add_argument("--report", required=True, type=Path)
    parser.add_argument("--rows", type=int, action="append", help="repeat to measure scaling")
    parser.add_argument("--block-size", type=int, default=8192, help="server max_block_size in rows")
    parser.add_argument("--repeats", type=int, default=25)
    parser.add_argument("--groups", type=int, default=1,
                        help="fresh processes per path, rotating through variant orders")
    parser.add_argument("--profile", choices=("fixed", "mixed"), default="fixed",
                        help="alternate four-byte tags or four- and nine-byte tags")
    parser.add_argument("--mode", choices=(*MODES, "scan"), action="append",
                        help="repeat to select read paths, including opt-in sequential TCP scan")
    parser.add_argument("--baseline-probe", type=Path,
                        help="compare against the same benchmark built with the previous SDK")
    parser.add_argument("--compare-scans", action="store_true",
                        help="interleave current views and scan, optionally with baseline views")
    parser.add_argument("--receive-meter", action="store_true",
                        help="count Native reads, copies, cache hits and Linux GC CPU in a separate build")
    parser.add_argument("--reverse", action="store_true", help="reverse path and variant order")
    args = parser.parse_args()
    if args.compare_scans and args.mode:
        parser.error("--compare-scans already selects views and scan")
    modes = args.mode or (("views",) if args.receive_meter or args.compare_scans else MODES)
    if args.receive_meter and any(mode not in ("views", "scan", "columns", "rows", "records") for mode in modes):
        parser.error("the receive meter requires a live TCP read mode")
    baseline = args.baseline_probe.resolve(strict=True) if args.baseline_probe else None
    workloads = args.rows or [65536, 655360]
    if min(workloads) <= 0 or min(args.repeats, args.groups, args.block_size) < 1:
        parser.error("rows, block size, repeats and groups must be positive")
    result = {"receive_meter": args.receive_meter, "profile": args.profile, "block_size": args.block_size,
              "reverse": args.reverse, "platform": platform.platform(), "machine": platform.machine(),
              "crystal": subprocess.check_output(["crystal", "version"], text=True).strip(),
              "warmups": 2, "repeats": args.repeats, "groups": args.groups, "cases": []}
    with tempfile.TemporaryDirectory(prefix="sdk-read-") as tmp:
        base = Path(tmp).resolve()
        probe = base / "probe"
        start = time.monotonic()
        flags = ["-Dsdk_receive_meter"] if args.receive_meter else []
        subprocess.run(["crystal", "build", "--release", *flags, "benchmarks/sdk_read.cr", "-o", str(probe)],
                       cwd=ROOT, env=dict(os.environ, CRYSTAL_CACHE_DIR=str(base / "cache")), check=True)
        result["fresh_cache_build_s"] = time.monotonic() - start
        with Server(args.clickhouse.resolve(strict=True), base / "server") as server:
            result["clickhouse"] = server.version
            for rows in workloads:
                for selected in (reversed(modes) if args.reverse else modes):
                    orders = variant_orders(selected, probe, baseline, args.compare_scans, args.reverse)
                    medians = {(name, mode): [] for name, _, mode in orders[0]}
                    for group in range(args.groups):
                        for variant, binary, mode in orders[group % len(orders)]:
                            case = measure(binary, mode, server.tcp, rows, args.repeats, args.profile, args.block_size)
                            if any(("receive" in sample) != args.receive_meter for sample in case["samples"]):
                                raise ValueError(f"{variant} probe has a different receive meter configuration")
                            case.update(variant=variant, group=group + 1)
                            result["cases"].append(case)
                            if args.receive_meter:
                                counters = [sample["receive"] for sample in case["samples"]]
                                reads = statistics.median(c["transport_reads"] for c in counters)
                                copies = statistics.median(c["large_prefix"] + c["short_prefix"] + c["read_copy"]
                                                           for c in counters)
                                print(f"{server.version} {rows} {mode} {variant} {group + 1}/{args.groups} "
                                      f"{reads:g} transport reads, {copies / rows:.5f} B/row copied by ReceiveSlabs"
                                      f"{receive_reuse(counters)}{collection_cost(counters)}", flush=True)
                                continue
                            medians[variant, mode].append(case["median_cpu_ms"])
                            print(f"{server.version} {rows:>8} {mode:>17} {variant:>8} {group + 1}/{args.groups} "
                                  f"{case['allocated_per_row']:.2f} B/row, mean CPU {case['mean_cpu_ms']:.2f} ms, "
                                  f"{case['million_rows_per_s']:.2f} M rows/s, median {case['median_ms']:.2f} ms, "
                                  f"p95 {case['p95_ms']:.2f} ms", flush=True)
                    if args.groups > 1 and not args.receive_meter:
                        for (variant, mode), times in medians.items():
                            cpu = statistics.median(times)
                            print(f"{rows} {mode} {variant} median of group CPU medians {cpu:.2f} ms", flush=True)
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(result, indent=2) + "\n")


if __name__ == "__main__":
    main()
