#!/usr/bin/env python3
"""Qualify S7 file, Native, HTTP and embedded transfers on isolated loopback servers.

Supply --clickhouse once per executable. Server state, files and keys live in
a temporary directory. No operation targets an existing ClickHouse service.
"""
from __future__ import annotations

import argparse
from pathlib import Path
import platform
import struct
import subprocess
import sys
import tempfile
import time

import check_native_client as native
from check_native_insert import FaultProxy, ID

PROBE = native.ROOT / "scripts/support/transfers_probe.cr"
EMBEDDED_SUPPORTED = sys.platform == "darwin" or (
    sys.platform == "linux" and platform.libc_ver()[0] == "glibc"
)


def expected(rows: int) -> bytes:
    """Independent RowBinary bytes, including binary strings and repeated keys."""
    result = bytearray()
    for i in range(rows):
        result.extend(struct.pack("<Q", i))
        result.extend(b"\x00\x03b\x00\xff" if i % 2 else b"\x01")
        result.extend(struct.pack("<BQQ", 2, i, i + 10) if i % 3 else b"\x00")
        result.extend(b"\x02\x01k" + struct.pack("<Q", i) + b"\x01k" + struct.pack("<Q", i + 1))
    return bytes(result)


def check_loss(probe: Path, server: native.Server) -> None:
    # The S5 relay recognizes this exact one-column sample and withholds the
    # response until a separate client has observed the applied row.
    server.client("CREATE TABLE s5_fault_after (s5_fault_value UInt64) ENGINE=MergeTree ORDER BY s5_fault_value")
    with FaultProxy(server.tcp, "after") as relay:
        proc = subprocess.Popen([str(probe), "fault", str(relay.port)], text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            if not relay.gated.wait(timeout=12):
                raise AssertionError("missing intercepted sample")
            deadline = time.monotonic() + 8
            while server.client("SELECT count() FROM s5_fault_after") != "1":
                if time.monotonic() > deadline:
                    raise AssertionError("no independently visible row before disconnect")
                time.sleep(0.05)
            relay.cut()
            output, errors = proc.communicate(timeout=12)
            if proc.returncode or not ID.fullmatch(output.strip()):
                raise AssertionError(f"missing uncertain receipt: {errors[:2000]}")
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)
    server.client("SYSTEM FLUSH LOGS")
    starts = server.client(
        "SELECT query_id FROM system.query_log WHERE is_initial_query=1 AND type='QueryStart' "
        "AND startsWith(query, 'INSERT') AND position(query, 's5_fault_after') > 0 FORMAT TSVRaw"
    )
    applied = server.client("SELECT s5_fault_value FROM s5_fault_after ORDER BY s5_fault_value")
    if applied != "22" or starts != output.strip():
        raise AssertionError("replayed, skipped or misattributed uncertain write")


def check(binary: Path, root: Path, probe: Path) -> None:
    instance = native.Server(binary, root)
    while True:
        http, _ = native.free_ports()
        if http not in (instance.tcp, instance.tls):
            break

    def config(base: Path, tcp: int, tls: int) -> str:
        template = native.server_config(base, tcp, tls).replace("<log_queries>0", "<log_queries>1")
        return template.replace("</clickhouse>", f"<http_port>{http}</http_port>"
                                "<query_log><database>system</database><table>query_log</table>"
                                "<flush_interval_milliseconds>1000</flush_interval_milliseconds>"
                                "</query_log></clickhouse>")

    instance.config_factory = config
    with instance as server:
        for table in ("native", "http", "direct", "partial"):
            server.client(f"CREATE TABLE s7_{table} (id UInt64, note Nullable(String), "
                          "items Array(UInt64), attrs Map(String, UInt64)) ENGINE=MergeTree ORDER BY id")
        server.client("CREATE TABLE s7_limited (id UInt64, CONSTRAINT small CHECK id < 2) "
                      "ENGINE=MergeTree ORDER BY id")
        if EMBEDDED_SUPPORTED:
            server.client("CREATE TABLE s7_embedded (id UInt64, payload String) ENGINE=MergeTree ORDER BY id")
        subprocess.run([str(probe), str(server.tcp), str(server.tls), str(server.ca), str(http), str(root)],
                       check=True, timeout=90)
        if (root / "result.bin").read_bytes() != expected(7):
            raise AssertionError("RowBinary file differs from the independent byte oracle")
        for table, count in (("native", 7), ("http", 7), ("direct", 7), ("partial", 6)):
            raw = native.run([str(binary), "client", "--config-file", str(root / "client.xml"),
                              "--host", "127.0.0.1", "--port", str(server.tcp), "--query",
                              f"SELECT id, note, items, attrs FROM s7_{table} ORDER BY id FORMAT RowBinary"])
            if raw.stdout != expected(count):
                raise AssertionError(f"wrong ordered values or row count in s7_{table}")
        if server.client("SELECT id FROM s7_limited ORDER BY id") != "0\n1":
            raise AssertionError("sink failure changed the applied prefix")
        if EMBEDDED_SUPPORTED:
            values = server.client("SELECT id, payload FROM s7_embedded ORDER BY id FORMAT TSVRaw")
            if values != "\n".join(f"{i}\tv{i}" for i in range(7)):
                raise AssertionError("embedded transfer readback differs")
        check_loss(probe, server)
        embedded = ", embedded" if EMBEDDED_SUPPORTED else ""
        print(f"PASS ClickHouse {server.version}: Native, TLS, HTTP{embedded}, ordered RowBinary, "
              "late source and sink failures, one applied INSERT after lost reply", flush=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", action="append", metavar="PATH")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="crystal-click-transfers-") as tmp:
        root = Path(tmp).resolve()
        probe = root / "probe"
        subprocess.run(["crystal", "build", str(PROBE), "-o", str(probe)], check=True, timeout=300)
        for index, name in enumerate(args.clickhouse or ["clickhouse"]):
            check(native.resolve_binary(name), root / f"server-{index}", probe)


if __name__ == "__main__":
    main()
