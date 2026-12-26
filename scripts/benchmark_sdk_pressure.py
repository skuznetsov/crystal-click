#!/usr/bin/env python3
"""Measure client RSS with occupied Native leases and a blocked buffered writer.

The reader barrier keeps one decoded block per lease live. A single writer
queues behind the readers, saturates its pending-group limit, and must drain
after release. Verify all committed values through the independent CLI.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from check_native_client import ROOT, Server


def measure(probe: Path, server: Server, readers: int, groups: int, rows: int) -> dict:
    server.client("TRUNCATE TABLE queued")
    darwin = sys.platform == "darwin"
    options = ["-l"] if darwin else ["-f", "%M maximum resident set size"]
    proc = subprocess.run(["/usr/bin/time", *options, str(probe), str(server.tcp),
                           str(readers), str(groups), str(rows)], capture_output=True, text=True, timeout=90)
    if proc.returncode:
        raise RuntimeError(f"Failed to drain: {proc.stderr[:1500]}")
    peak, = [int(line.split()[0]) for line in proc.stderr.splitlines() if "maximum resident set size" in line]
    result = json.loads(proc.stdout)
    if (result["readers"], result["groups"], result["rows_per_group"]) != (readers, groups, rows):
        raise ValueError("Workload changed")
    result["peak_mib"] = peak / (1024 ** 2 if darwin else 1024)
    actual = server.client(
        "SELECT count(), uniqExact(id), min(id), max(id), countIf(tag != concat('v', toString(id))) "
        "FROM queued FORMAT TSVRaw")
    count = groups * rows
    if actual != f"{count}\t{count}\t0\t{count - 1}\t0":
        raise ValueError(f"Unexpected stored rows: {actual}")
    result.update(clickhouse=server.version, stored_rows=count)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", action="append", type=Path, required=True)
    parser.add_argument("--report", type=Path, required=True)
    args = parser.parse_args()
    results = []
    with tempfile.TemporaryDirectory(prefix="sdk-pressure-") as tmp:
        base = Path(tmp)
        probe = base / "pressure"
        subprocess.run(["crystal", "build", "--release", "benchmarks/sdk_pressure.cr", "-o", str(probe)],
                       cwd=ROOT, check=True)
        for index, binary in enumerate(args.clickhouse):
            with Server(binary.resolve(strict=True), base / f"server-{index}") as server:
                server.client("CREATE TABLE queued (id UInt64, tag String) ENGINE=Memory")
                for readers, groups in ((1, 1), (4, 1), (1, 4), (4, 4)):
                    result = measure(probe, server, readers, groups, 8192)
                    print(json.dumps(result), flush=True)
                    results.append(result)
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(results, indent=2) + "\n")


if __name__ == "__main__":
    main()
