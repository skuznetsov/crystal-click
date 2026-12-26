#!/usr/bin/env python3
"""Verify independent Native inspection against disposable loopback ClickHouse.

No log flushing or target replay is used. Pass --clickhouse once per binary.
"""
from __future__ import annotations

import argparse
import os
import selectors
import subprocess
import tempfile
import time
import uuid
from pathlib import Path

import check_native_client as native

PROBE_SOURCE = native.ROOT / "scripts/support/native_inspector_probe.cr"


def inspector_config(base: Path, tcp: int, tls: int) -> str:
    config = native.server_config(base, tcp, tls)
    config = config.replace("<log_queries>0</log_queries>", "<log_queries>1</log_queries>")
    config = config.replace(
        "<users>",
        "<access_control_improvements><select_from_system_db_requires_grant>1"
        "</select_from_system_db_requires_grant></access_control_improvements><users>",
    )
    config = config.replace(
        "</users>",
        "<restricted><password/><networks><ip>127.0.0.1</ip></networks>"
        "<profile>default</profile><quota>default</quota>"
        "<grants><query>GRANT SELECT ON system.processes</query></grants>"
        "</restricted></users>",
    )
    logs = "".join(
        f"<{name}><database>system</database><table>{name}</table>"
        f"<flush_interval_milliseconds>1000</flush_interval_milliseconds></{name}>"
        for name in ("query_log", "processors_profile_log", "query_metric_log")
    )
    return config.replace("</clickhouse>", logs + "</clickhouse>")


def marker(mode: str) -> str:
    if mode not in ("tcp", "tls"):
        raise ValueError("invalid target mode")
    return f"AS crystal_click_s4_{mode}"


def live_target(server: native.Server, qid: str, mode: str) -> tuple[int, ...] | None:
    # Check identity and the result alias (parameter binding strips SQL comments) as well as the exact ID.
    result = server.client(
        "SELECT is_initial_query, user = 'default', "
        f"position(query, '{marker(mode)}') > 0, read_rows, total_rows_approx "
        "FROM system.processes WHERE query_id = {qid:String} FORMAT TSVRaw", qid
    )
    return tuple(map(int, result.split("\t"))) if result else None


def run_probe(probe: Path, server: native.Server, mode: str) -> str | None:
    with tempfile.TemporaryFile() as errors:
        proc = subprocess.Popen(native.probe_args(probe, server, mode),
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=errors)
        try:
            deadline = time.monotonic() + 15
            data = bytearray()
            with selectors.DefaultSelector() as selector:
                selector.register(proc.stdout, selectors.EVENT_READ)
                while b"\n" not in data and time.monotonic() < deadline:
                    if not selector.select(timeout=max(0, deadline - time.monotonic())):
                        break
                    chunk = os.read(proc.stdout.fileno(), 4096)
                    if not chunk:
                        break
                    data.extend(chunk)
            first, separator, rest = bytes(data).partition(b"\n")
            if not separator:
                errors.seek(0)
                raise RuntimeError(f"{mode}: missing probe output, {errors.read(4096).decode(errors='replace')}")
            qid = None
            if mode == "denied":
                if first.decode() != "PASS denied":
                    raise RuntimeError(f"denied: unexpected output {first!r}")
            else:
                line = first.decode()
                if not line.startswith("TARGET "):
                    raise RuntimeError(f"{mode}: expected TARGET, got {line!r}")
                qid = line.removeprefix("TARGET ")
                if not qid or len(qid) > 128 or not all(c.isalnum() or c in "-_" for c in qid):
                    raise RuntimeError(f"{mode}: invalid target ID")
                observed = live_target(server, qid, mode)
                if observed is None or observed[:3] != (1, 1, 1):
                    raise RuntimeError(f"{mode}: target not observed as expected: {observed}")
            output, _ = proc.communicate(timeout=30)
            lines = (rest + output).decode().splitlines()
            if proc.returncode or (mode != "denied" and lines != [f"PASS {mode}"]) or (
                    mode == "denied" and lines):
                errors.seek(0)
                raise RuntimeError(f"{mode}: probe failed ({proc.returncode}): "
                                   f"{lines!r}; {errors.read(4096).decode(errors='replace')}")
            return qid
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)


def wait_for(server: native.Server, sql: str, expected, *, timeout: float = 12) -> str:
    deadline = time.monotonic() + timeout
    last = ""
    while time.monotonic() < deadline:
        try:
            last = server.client(sql)
            if expected(last):
                return last
        except subprocess.CalledProcessError:
            # Log tables are created lazily.
            pass
        time.sleep(0.25)
    raise RuntimeError(f"timed out waiting for log evidence: {last!r}")


def check_reused_ids(server: native.Server, probe: Path) -> None:
    # Same-user reuse must preserve conflicting events. A visible foreign
    # collision must not supply processor or metric data for our attempt.
    ids = [uuid.uuid4().hex for _ in range(2)]
    started = int(time.time())
    for qid, second in zip(ids, ("default", "restricted")):
        for user in ("default", second):
            native.run([str(server.binary), "client", "--config-file", str(server.base / "client.xml"),
                        "--host", "127.0.0.1", "--port", str(server.tcp), "--user", user,
                        "--query_id", qid, "--query", "SELECT 17"], timeout=5)
    wait_for(server, f"SELECT count() FROM system.query_log WHERE query_id IN ('{ids[0]}','{ids[1]}') "
             "AND type = 'QueryFinish' FORMAT TSVRaw", lambda value: value == "4")
    result = subprocess.run(native.probe_args(probe, server, "reuse") + [*ids, str(started)],
                            timeout=15, capture_output=True, text=True)
    if result.returncode or result.stdout.strip() != "PASS reuse":
        raise RuntimeError(f"ID attribution control failed: {result.stderr[:2048]}")


def check_history(server: native.Server, targets: dict[str, str]) -> None:
    # A later logged sentinel establishes that the asynchronous query-log batch
    # has been flushed after all probe work ended.
    sentinel = f"SELECT {int(uuid.uuid4().hex[:12], 16)}"
    server.client(sentinel)
    wait_for(server,
             f"SELECT count() FROM system.query_log WHERE query = '{sentinel}' "
             "AND type = 'QueryFinish' FORMAT TSVRaw",
             lambda value: value == "1")
    forbidden = server.client(
        "SELECT count() FROM system.query_log WHERE type = 'QueryStart' AND "
        "match(upper(query), '^(EXPLAIN +ANALYZE|KILL +QUERY|SYSTEM +FLUSH +LOGS)') FORMAT TSVRaw")
    if forbidden != "0":
        raise RuntimeError("unexpected execution or administrative fallback")
    for mode, qid in targets.items():
        alias = marker(mode)
        # Count all IDs, so a replay under a new ID is also detected. The
        # verifier's own queries begin with SELECT count(), and EXPLAIN is
        # accounted for separately.
        result = server.client(
            "SELECT countIf(type = 'QueryStart'), countIf(type = 'QueryFinish'), "
            "countIf(type IN ('ExceptionBeforeStart', 'ExceptionWhileProcessing')), "
            "uniqExact(query_id), countIf(query_id = {qid:String} AND user = 'default' "
            "AND is_initial_query = 1) FROM system.query_log "
            f"WHERE startsWith(query, 'SELECT sum(') AND position(query, '{alias}') > 0 FORMAT TSVRaw", qid)
        if result != "1\t1\t0\t1\t2":
            raise RuntimeError(f"{mode}: target history indicates replay or missing evidence: {result}")
        explain = server.client(
            "SELECT countIf(startsWith(query, 'EXPLAIN PLAN') OR startsWith(query, 'EXPLAIN json')), "
            "countIf(startsWith(query, 'EXPLAIN PIPELINE')) FROM system.query_log "
            f"WHERE position(query, '{alias}') > 0 AND type = 'QueryFinish' FORMAT TSVRaw")
        if explain != "1\t1":
            raise RuntimeError(f"{mode}: expected separate plan and pipeline requests, got {explain}")
        for table in ("processors_profile_log", "query_metric_log"):
            count = wait_for(server,
                             f"SELECT count() FROM system.{table} WHERE query_id = '{qid}' FORMAT TSVRaw",
                             lambda value: value.isdigit() and int(value) > 0)
            print(f"  {mode}: {table} rows={count}", flush=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", action="append", metavar="PATH")
    parser.add_argument("--probe", type=Path, help="use an already compiled inspector probe")
    args = parser.parse_args()
    binaries = [native.resolve_binary(name) for name in (args.clickhouse or ["clickhouse"])]
    with tempfile.TemporaryDirectory(prefix="crystal-click-inspector-") as tmp:
        base = Path(tmp)
        probe = args.probe or base / "native_inspector_probe"
        if args.probe is None:
            native.run([str(native.resolve_binary("crystal")), "build", str(PROBE_SOURCE),
                        "-o", str(probe)], timeout=180)
        for index, binary in enumerate(binaries):
            with native.Server(binary, base / f"server-{index}", config_factory=inspector_config) as server:
                server.check_tls_control()
                targets = {mode: run_probe(probe, server, mode) for mode in ("tcp", "tls")}
                run_probe(probe, server, "denied")
                check_reused_ids(server, probe)
                check_history(server, targets)
                print(f"PASS ClickHouse {server.version}: live inspection, TCP/TLS, "
                      "denied history, reused IDs, profiles and no target replay", flush=True)


if __name__ == "__main__":
    main()
