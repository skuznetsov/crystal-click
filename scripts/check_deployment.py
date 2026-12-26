#!/usr/bin/env python3
"""Run S6 routing, pinning, service-TLS and no-replay checks on loopback only."""

import argparse
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time

from check_native_client import ROOT, Server, free_ports, server_config
from check_native_insert import FaultProxy, ID


def check_fault(probe, first, second):
    with FaultProxy(first.tcp, "after") as proxy:
        process = subprocess.Popen([str(probe), "fault", str(proxy.port), str(second.tcp)],
                                   stdout=subprocess.PIPE, text=True)
        try:
            if not proxy.gated.wait(timeout=8):
                raise RuntimeError("no sample observed before deadline")
            limit = time.monotonic() + 5
            while time.monotonic() < limit:
                if first.client("SELECT count() FROM s5_fault_after WHERE s5_fault_value = 61") == "1":
                    break
                time.sleep(0.05)
            else:
                raise RuntimeError("row not observed before cutting response")
            proxy.cut()
            output, _ = process.communicate(timeout=10)
            if process.returncode or not ID.fullmatch(output.strip()):
                raise RuntimeError("no ambiguous attempt identity")
        finally:
            if process.poll() is None:
                process.kill()
            process.wait(timeout=5)
    for server, expected in ((first, "1"), (second, "0")):
        if server.client("SELECT count() FROM s5_fault_after") != expected:
            raise RuntimeError("lost or duplicated row after response loss")
        server.client("SYSTEM FLUSH LOGS")
        counts = server.client(
            "SELECT count(), countIf(query_id = {qid:String}) FROM system.query_log "
            "WHERE type IN ('QueryStart', 'ExceptionBeforeStart') AND is_initial_query = 1 "
            "AND query_kind = 'Insert' AND position(query, 's5_fault_after') > 0", output.strip())
        if counts.split() != [expected, expected]:
            raise RuntimeError(f"unexpected routed INSERT starts: {counts}")
    print("PASS lost response after apply, one start on primary, zero on backup")


def exercise(probe, binary, root):
    https, _ = free_ports()

    def config(path, tcp, tls):
        listener = f"<https_port>{https}</https_port>" if path.name == "first" else ""
        return server_config(path, tcp, tls).replace(
            "<log_queries>0", "<log_queries>1").replace(
            "</clickhouse>", listener + "<query_log><database>system</database><table>query_log</table>"
            "<flush_interval_milliseconds>500</flush_interval_milliseconds></query_log></clickhouse>")

    with (Server(binary, root / "first", config_factory=config) as first,
          Server(binary, root / "second", config_factory=config) as second,
          socket.socket() as refused):
        # A bound socket without listen() refuses a dial and cannot be reused.
        refused.bind(("127.0.0.1", 0))
        print("ClickHouse", first.version, flush=True)
        for marker, server in enumerate((first, second), start=1):
            server.client("CREATE TABLE route_marker (id UInt64) ENGINE=Memory")
            server.client(f"INSERT INTO route_marker VALUES ({marker})")
            server.client("CREATE TABLE s5_fault_after (s5_fault_value UInt64) ENGINE=Memory")
        subprocess.run([str(probe), "deployment", str(first.tcp), str(second.tcp),
                        str(refused.getsockname()[1]), str(first.tls), str(https), str(first.ca)],
                       check=True, timeout=35)
        check_fault(probe, first, second)
        # Exercise the opt-in smoke command against these listeners only.
        env = os.environ.copy()
        env.update(CLICKHOUSE_HOST="localhost", CLICKHOUSE_USER="default", CLICKHOUSE_PASSWORD="",
                   CLICKHOUSE_DATABASE="default", CLICKHOUSE_CA_FILE=str(first.ca),
                   CLICKHOUSE_NATIVE_PORT=str(first.tls), CLICKHOUSE_HTTPS_PORT=str(https))
        subprocess.run([str(probe.with_name("cloud"))], env=env, check=True, timeout=35)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", action="append", required=True, type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="crystal-click-deployment-") as tmp:
        base = Path(tmp)
        probe = base / "probe"
        subprocess.run(["crystal", "build", "scripts/support/deployment_probe.cr", "-o", str(probe)],
                       cwd=ROOT, check=True, timeout=180)
        subprocess.run(["crystal", "build", "scripts/check_cloud.cr", "-o", str(base / "cloud")],
                       cwd=ROOT, check=True, timeout=180)
        for index, binary in enumerate(args.clickhouse):
            exercise(probe, binary.resolve(), base / str(index))


if __name__ == "__main__":
    main()
