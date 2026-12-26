#!/usr/bin/env python3
"""Qualify the optional crystal-db adapter on disposable loopback servers.

Pass --db-src /path/to/crystal-db/src and --clickhouse once per executable.
No dependency is installed in the checkout.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import tempfile
import time
from pathlib import Path

import check_native_client as native
from check_native_insert import FaultProxy, insert_config

ROOT = Path(__file__).resolve().parents[1]
PROBE = ROOT / "scripts/support/db_adapter_probe.cr"
ATTEMPT = re.compile(r"^ATTEMPT ([a-f0-9-]{36})$", re.MULTILINE)


def run_probe(probe: Path, port: int, mode: str) -> str:
    result = subprocess.run([str(probe), str(port), mode], capture_output=True,
                            text=True, timeout=25)
    if result.returncode or f"PASS {mode}" not in result.stdout.splitlines():
        raise RuntimeError(f"{mode} probe failed: {result.stderr[:3000]}")
    return result.stdout


def attempt(output: str) -> str:
    ids = ATTEMPT.findall(output)
    if len(ids) != 1:
        raise RuntimeError("expected one dispatched attempt")
    return ids[0]


def exercise(probe: Path, server: native.Server) -> None:
    normal = run_probe(probe, server.tcp, "normal")
    late_ids = re.findall(r"^LATE ([a-f0-9-]{36})$", normal, re.MULTILINE)
    if len(late_ids) != 1:
        raise RuntimeError("expected one late-error attempt")
    server.client("CREATE TABLE s5_fault_after (s5_fault_value UInt64) ENGINE = MergeTree ORDER BY tuple()")
    confirmed = attempt(run_probe(probe, server.tcp, "confirmed"))
    if server.client("SELECT count() FROM s5_fault_after WHERE s5_fault_value = 22") != "1":
        raise RuntimeError("confirmed insert not independently visible")
    server.client("TRUNCATE TABLE s5_fault_after")
    with FaultProxy(server.tcp, "after") as proxy, tempfile.TemporaryFile() as errors:
        proc = subprocess.Popen([str(probe), str(proxy.port), "fault"], stdout=subprocess.PIPE,
                                stderr=errors, text=True)
        try:
            deadline = time.monotonic() + 15
            while not proxy.gated.wait(0.1) and proc.poll() is None and time.monotonic() < deadline:
                pass
            if not proxy.gated.is_set():
                raise RuntimeError("fault sample was not intercepted")
            while time.monotonic() < deadline:
                if server.client("SELECT count() FROM s5_fault_after WHERE s5_fault_value = 22") == "1":
                    break
                time.sleep(0.1)
            else:
                raise RuntimeError("server never applied the insert")
            proxy.cut()
            output, _ = proc.communicate(timeout=15)
            if proc.returncode or "PASS fault" not in output.splitlines():
                errors.seek(0)
                raise RuntimeError(f"fault probe failed: {errors.read(3000).decode(errors='replace')}")
            lost = attempt(output)
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)
    if confirmed == lost:
        raise RuntimeError("attempt IDs were reused")
    if server.client("SELECT count() FROM s5_fault_after WHERE s5_fault_value = 22") != "1":
        raise RuntimeError("ambiguous insert was replayed")

    # Flush the disposable server's query log and independently count starts
    # by query ID and by target, including any replay using a different ID.
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        server.client("SYSTEM FLUSH LOGS")
        counts = server.client(
            "SELECT query_id, count() FROM system.query_log WHERE is_initial_query = 1 "
            "AND type IN ('QueryStart', 'ExceptionBeforeStart') "
            f"AND query_id IN ('{confirmed}', '{lost}') GROUP BY query_id FORMAT TSVRaw")
        if len(counts.splitlines()) == 2:
            break
        time.sleep(0.25)
    observed = dict(line.split("\t") for line in counts.splitlines())
    if observed != {confirmed: "1", lost: "1"}:
        raise RuntimeError("missing or repeated insert starts by ID")
    total = server.client(
        "SELECT count() FROM system.query_log WHERE is_initial_query = 1 "
        "AND type IN ('QueryStart', 'ExceptionBeforeStart') "
        "AND startsWith(query, 'INSERT INTO `s5_fault_after`')")
    if total != "2":
        raise RuntimeError("unexpected insert starts for target")
    late_starts = server.client(
        "SELECT count() FROM system.query_log WHERE is_initial_query = 1 "
        "AND type IN ('QueryStart', 'ExceptionBeforeStart') "
        f"AND query_id = '{late_ids[0]}'")
    if late_starts != "1":
        raise RuntimeError("late result query was replayed")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--db-src", required=True, type=Path)
    parser.add_argument("--clickhouse", required=True, action="append", type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="crystal-click-db-") as temp:
        base = Path(temp)
        env = os.environ.copy()
        default_path = subprocess.check_output(["crystal", "env", "CRYSTAL_PATH"], text=True).strip()
        env["CRYSTAL_PATH"] = os.pathsep.join((str(ROOT / "src"), str(args.db_src.resolve()), default_path))
        probe = base / "probe"
        subprocess.run(["crystal", "build", str(PROBE), "-o", str(probe)], env=env, check=True)
        for index, binary in enumerate(args.clickhouse):
            with native.Server(binary.resolve(), base / f"server-{index}", config_factory=insert_config) as server:
                exercise(probe, server)
                print(f"PASS crystal-db adapter on {server.version}")


if __name__ == "__main__":
    main()
