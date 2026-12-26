#!/usr/bin/env python3
"""Exercise Native inserts against disposable loopback ClickHouse servers.

Pass --clickhouse once per executable. The independent CLI checks table data
and query_log, including both sides of a deliberately interrupted write.
"""
from __future__ import annotations

import argparse
import collections
import contextlib
import hashlib
import json
import os
import re
import selectors
import socket
import subprocess
import tempfile
import threading
import time
from pathlib import Path

import check_native_client as native

PROBE_SOURCE = native.ROOT / "scripts/support/native_insert_probe.cr"

# Native Data, empty table name, BlockInfo, one column, zero rows, then
# the unique name and type. Fault probes deliberately use revision 54429.
SAMPLE = (b"\x01\x00\x01\x00\x02\xff\xff\xff\xff\x00\x01\x00"
          b"\x0es5_fault_value\x06UInt64")
ID = re.compile(r"[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}\Z")


def insert_config(base: Path, tcp: int, tls: int) -> str:
    config = native.server_config(base, tcp, tls)
    config = config.replace("<log_queries>0</log_queries>", "<log_queries>1</log_queries>")
    config = config.replace("<max_threads>4</max_threads>",
                            "<max_threads>4</max_threads><async_insert>1</async_insert>"
                            "<wait_for_async_insert>0</wait_for_async_insert>"
                            "<log_query_settings>1</log_query_settings>")
    return config.replace(
        "</clickhouse>",
        "<query_log><database>system</database><table>query_log</table>"
        "<flush_interval_milliseconds>1000</flush_interval_milliseconds></query_log></clickhouse>",
    )


def shut(sock: socket.socket) -> None:
    with contextlib.suppress(OSError):
        sock.shutdown(socket.SHUT_RDWR)
    with contextlib.suppress(OSError):
        sock.close()


class FaultProxy:
    """Forward loopback traffic; cut one specific Native insert at its sample.

    The after case forwards the whole sample but holds all later responses.
    The controller cuts only after an independent CLI observes the new row.
    Subsequent connections pass through normally for the recovery SELECT.
    """

    def __init__(self, upstream: int, mode: str):
        self.upstream = upstream
        self.mode = mode
        self.listener = socket.socket()
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(8)
        self.listener.settimeout(0.25)
        self.port = self.listener.getsockname()[1]
        self.gated = threading.Event()
        self.stopped = threading.Event()
        self.lock = threading.Lock()
        self.target: tuple[socket.socket, socket.socket] | None = None
        self.connections: set[socket.socket] = set()
        self.workers: list[threading.Thread] = []
        self.acceptor = threading.Thread(target=self._accept, daemon=True)

    def __enter__(self):
        self.acceptor.start()
        return self

    def __exit__(self, *_exc):
        self.stopped.set()
        shut(self.listener)
        with self.lock:
            connections = tuple(self.connections)
        for sock in connections:
            shut(sock)
        self.acceptor.join(timeout=2)
        for worker in self.workers:
            worker.join(timeout=2)

    def cut(self) -> None:
        with self.lock:
            target = self.target
        if target is None:
            raise RuntimeError("no sample was intercepted")
        for sock in target:
            shut(sock)

    def _accept(self):
        while not self.stopped.is_set():
            try:
                downstream, _ = self.listener.accept()
            except socket.timeout:
                continue
            except OSError:
                return
            worker = threading.Thread(target=self._forward, args=(downstream,), daemon=True)
            self.workers.append(worker)
            worker.start()

    def _forward(self, downstream: socket.socket):
        upstream = None
        try:
            upstream = socket.create_connection(("127.0.0.1", self.upstream), timeout=3)
            downstream.settimeout(3)
            upstream.settimeout(3)
            with self.lock:
                self.connections.update((downstream, upstream))
            query_seen = False
            gated = False
            client_tail = b""
            pending = b""
            table_name = f"s5_fault_{self.mode}".encode()
            with selectors.DefaultSelector() as selector:
                selector.register(downstream, selectors.EVENT_READ)
                selector.register(upstream, selectors.EVENT_READ)
                while not self.stopped.is_set():
                    for key, _ in selector.select(timeout=0.25):
                        source = key.fileobj
                        data = source.recv(65536)
                        if not data:
                            return
                        if source is downstream:
                            client_bytes = client_tail + data
                            if table_name in client_bytes:
                                query_seen = True
                            client_tail = client_bytes[-(len(table_name) - 1):]
                            upstream.sendall(data)
                        elif gated:
                            # No terminal response can reach the client.
                            continue
                        elif not query_seen or self.gated.is_set():
                            downstream.sendall(data)
                        else:
                            pending += data
                            index = pending.find(SAMPLE)
                            if index >= 0:
                                with self.lock:
                                    claimed = self.target is None
                                    if claimed:
                                        self.target = (downstream, upstream)
                                if not claimed:
                                    downstream.sendall(pending)
                                    pending = b""
                                    continue
                                if self.mode == "before":
                                    self.gated.set()
                                    return
                                downstream.sendall(pending[:index + len(SAMPLE)])
                                pending = b""
                                gated = True
                                self.gated.set()
                            else:
                                # Keep only a possible prefix of the sample.
                                keep = min(len(pending), len(SAMPLE) - 1)
                                while keep and not pending.endswith(SAMPLE[:keep]):
                                    keep -= 1
                                if len(pending) > keep:
                                    downstream.sendall(pending[:len(pending) - keep])
                                    pending = pending[len(pending) - keep:]
        except (OSError, ValueError):
            # Socket shutdown is the intended fault and the normal cleanup path.
            pass
        finally:
            for sock in (downstream, upstream):
                if sock is not None:
                    shut(sock)
                    with self.lock:
                        self.connections.discard(sock)


def create_tables(server: native.Server):
    for mode in ("tcp", "tls"):
        server.client(f"CREATE TABLE s5_{mode}_many (id UInt64) ENGINE = MergeTree ORDER BY id")
        for suffix in ("main", "default", "buffer"):
            server.client(
                f"CREATE TABLE s5_{mode}_{suffix} (id UInt64, label String DEFAULT 'fallback', "
                "CONSTRAINT valid_id CHECK id < 1000) ENGINE = MergeTree ORDER BY id"
            )
        server.client(
            f"CREATE TABLE s5_{mode}_nested (id UInt64, note Nullable(String), nums Array(UInt64), "
            "flag Bool, attrs Map(String, UInt64), payload String) ENGINE = MergeTree ORDER BY id"
        )
    for mode in ("before", "after"):
        server.client(f"CREATE TABLE s5_fault_{mode} (s5_fault_value UInt64) "
                      "ENGINE = MergeTree ORDER BY s5_fault_value")


def readback(server: native.Server, table: str, expected: str):
    fields = "s5_fault_value" if table.startswith("s5_fault_") else "id, label"
    order = "s5_fault_value" if table.startswith("s5_fault_") else "id, label"
    actual = server.client(f"SELECT {fields} FROM {table} ORDER BY {order} FORMAT TSVRaw")
    if actual != expected:
        raise RuntimeError(f"{table}: independent rows {actual!r}, expected {expected!r}")


def read_nested(server: native.Server, mode: str):
    # Compare map key/value arrays separately so duplicate keys survive JSON.
    raw = server.client(
        "SELECT toJSONString(tuple(id, note, nums, flag, mapKeys(attrs), mapValues(attrs), "
        "length(payload), lower(hex(SHA256(payload))))) "
        f"FROM s5_{mode}_nested ORDER BY id SETTINGS output_format_json_quote_64bit_integers=0 FORMAT TSVRaw"
    )
    observed = [json.loads(line) for line in raw.splitlines()]
    payload = b"crystal-s5-" * 16000
    expected = [
        [31, None, [0, 2**64 - 1], True, ["dup", "dup"], [1, 2],
         len(payload), hashlib.sha256(payload).hexdigest()],
        [32, "present", [], False, [], [], 5, hashlib.sha256(b"short").hexdigest()],
    ]
    if observed != expected:
        raise RuntimeError(f"{mode}: independent nested rows {observed!r}, expected {expected!r}")


def parse_probe(output: str, mode: str) -> dict[str, str]:
    attempts = {}
    for line in output.splitlines():
        if line == f"PASS {mode}":
            continue
        words = line.split()
        if len(words) != 3 or words[0] != "ATTEMPT" or not ID.fullmatch(words[2]):
            raise RuntimeError(f"{mode}: invalid probe output {line!r}")
        if words[1] in attempts or words[2] in attempts.values():
            raise RuntimeError(f"{mode}: duplicate attempt {line!r}")
        attempts[words[1]] = words[2]
    if f"PASS {mode}" not in output.splitlines():
        raise RuntimeError(f"{mode}: no successful completion")
    return attempts


def probe_command(probe: Path, server: native.Server, mode: str, port: int | None = None):
    return [str(probe), str(port or server.tcp), str(server.tls), str(server.ca), mode]


def run_normal(probe: Path, server: native.Server, mode: str) -> dict[str, str]:
    result = subprocess.run(probe_command(probe, server, mode), capture_output=True,
                            text=True, timeout=90)
    if result.returncode:
        raise RuntimeError(f"{mode}: probe failed ({result.returncode}): {result.stderr[:4096]}")
    return parse_probe(result.stdout, mode)


def wait_for_saturation(proc: subprocess.Popen) -> bytes:
    # The proxy must not release the fault until the probe has observed the
    # full queue, rejected admission and checked its zero-timeout close.
    deadline = time.monotonic() + 8
    output = bytearray()
    with selectors.DefaultSelector() as selector:
        selector.register(proc.stdout, selectors.EVENT_READ)
        while b"\n" not in output and time.monotonic() < deadline:
            if not selector.select(timeout=max(0, deadline - time.monotonic())):
                break
            chunk = os.read(proc.stdout.fileno(), 4096)
            if not chunk:
                break
            output.extend(chunk)
    first, separator, rest = bytes(output).partition(b"\n")
    if not separator or first != b"SYNC after":
        raise RuntimeError(f"after: missing saturation and shutdown signal: {first!r}")
    return rest


def run_fault(probe: Path, server: native.Server, mode: str) -> dict[str, str]:
    with FaultProxy(server.tcp, mode) as proxy, tempfile.TemporaryFile() as errors:
        proc = subprocess.Popen(probe_command(probe, server, f"fault-{mode}", proxy.port),
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=errors)
        try:
            prefix = b""
            deadline = time.monotonic() + 18
            while not proxy.gated.wait(timeout=0.1) and proc.poll() is None and time.monotonic() < deadline:
                pass
            if not proxy.gated.is_set():
                raise RuntimeError(f"{mode}: no matching Native sample intercepted")
            if mode == "after":
                prefix = wait_for_saturation(proc)
                deadline = time.monotonic() + 8
                while time.monotonic() < deadline:
                    if server.client("SELECT count() FROM s5_fault_after WHERE s5_fault_value = 22") == "1":
                        break
                    time.sleep(0.1)
                else:
                    raise RuntimeError("after: server never independently observed the applied row")
                proxy.cut()
            output, _ = proc.communicate(timeout=15)
            if proc.returncode:
                errors.seek(0)
                raise RuntimeError(f"{mode}: probe failed ({proc.returncode}): "
                                   f"{errors.read(4096).decode(errors='replace')}")
            return parse_probe((prefix + output).decode(), f"fault-{mode}")
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)


def wait_for_logs(server: native.Server, attempts: dict[str, str]):
    # A later sentinel proves the asynchronous query log has flushed after
    # all probe attempts. No SYSTEM FLUSH LOGS or INSERT replay is used.
    sentinel = str(time.time_ns())
    server.client(f"SELECT {sentinel}")
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        try:
            count = server.client(
                f"SELECT count() FROM system.query_log WHERE query = 'SELECT {sentinel}' "
                "AND type = 'QueryFinish' FORMAT TSVRaw"
            )
            if count == "1":
                break
        except subprocess.CalledProcessError:
            pass
        time.sleep(0.25)
    else:
        raise RuntimeError("query log sentinel did not flush")

    # Check the exact IDs and also all insert starts by table. This catches
    # replay under either the same or a fresh query ID.
    expected = collections.Counter(attempts.values())
    if any(n != 1 for n in expected.values()):
        raise RuntimeError("attempt IDs were reused")
    ids = ",".join(f"'{qid}'" for qid in expected)
    raw = server.client(
        "SELECT query_id, countIf(type IN ('QueryStart', 'ExceptionBeforeStart')) "
        "FROM system.query_log WHERE is_initial_query = 1 "
        f"AND query_id IN ({ids}) GROUP BY query_id FORMAT TSVRaw"
    )
    observed = dict(line.split("\t") for line in raw.splitlines())
    if observed != {qid: "1" for qid in expected}:
        raise RuntimeError(f"missing or repeated insert starts by ID: {observed!r}")

    target_labels = {}
    for mode in ("tcp", "tls"):
        target_labels[f"s5_{mode}_many"] = [f"{mode}_many_{i}" for i in range(16)]
        for suffix, labels in (
            ("main", ("direct", "multiple", "records", "schema", "upgraded")),
            ("nested", ("nested",)), ("default", ("default",)),
            ("buffer", ("buffer_good", "buffer_bad")), ("missing", ("missing",)),
        ):
            target_labels[f"s5_{mode}_{suffix}"] = [f"{mode}_{label}" for label in labels]
    target_labels.update({f"s5_fault_{mode}": [f"fault_{mode}"] for mode in ("before", "after")})
    if set(attempts) != {label for labels in target_labels.values() for label in labels}:
        raise RuntimeError("probe did not report precisely the expected attempts")
    for target, labels in target_labels.items():
        raw = server.client(
            "SELECT query_id, count() FROM system.query_log WHERE is_initial_query = 1 "
            "AND type IN ('QueryStart', 'ExceptionBeforeStart') "
            "AND startsWith(upperUTF8(query), 'INSERT') "
            f"AND position(query, '{target}') > 0 GROUP BY query_id FORMAT TSVRaw"
        )
        observed = dict(line.split("\t") for line in raw.splitlines())
        if observed != {attempts[label]: "1" for label in labels}:
            raise RuntimeError(f"{target}: missing or repeated inserts {observed!r}")

    # The server profile requests asynchronous, non-waiting inserts. Each
    # confirmed Native write must explicitly override that setting to sync.
    confirmed = [qid for label, qid in attempts.items()
                 if "_many_" in label or label.endswith(
                     ("_direct", "_multiple", "_records", "_nested", "_default", "_buffer_good", "_upgraded")
                 )]
    ids = ",".join(f"'{qid}'" for qid in confirmed)
    settings = server.client(
        "SELECT query_id, Settings['async_insert'] FROM system.query_log "
        f"WHERE query_id IN ({ids}) AND type = 'QueryFinish' FORMAT TSVRaw"
    )
    actual = dict(line.split("\t") for line in settings.splitlines())
    if actual != {qid: "0" for qid in confirmed}:
        raise RuntimeError(f"synchronous acknowledgement not evidenced in query settings: {actual!r}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", action="append", metavar="PATH")
    parser.add_argument("--probe", type=Path, help="use an already compiled probe")
    args = parser.parse_args()
    binaries = [native.resolve_binary(name) for name in (args.clickhouse or ["clickhouse"])]
    with tempfile.TemporaryDirectory(prefix="crystal-click-insert-") as tmp:
        base = Path(tmp)
        probe = args.probe or base / "native_insert_probe"
        if args.probe is None:
            try:
                native.run([str(native.resolve_binary("crystal")), "build", str(PROBE_SOURCE),
                            "-o", str(probe)], timeout=180)
            except subprocess.CalledProcessError as exc:
                raise RuntimeError(f"Crystal probe compilation failed: "
                                   f"{exc.stderr[:4096].decode(errors='replace')}") from exc
        for index, binary in enumerate(binaries):
            with native.Server(binary, base / f"server-{index}", config_factory=insert_config) as server:
                server.check_tls_control()
                defaults = server.client(
                    "SELECT toUInt8(getSetting('async_insert')), "
                    "toUInt8(getSetting('wait_for_async_insert')) FORMAT TSVRaw"
                )
                if defaults != "1\t0":
                    raise RuntimeError("test server must default to non-waiting async inserts")
                create_tables(server)
                attempts = {}
                for mode in ("tcp", "tls"):
                    attempts.update(run_normal(probe, server, mode))
                    readback(server, f"s5_{mode}_main", "1\tone\n2\ttwo\n3\tthree\n4\tfour\n5\tfive\n6\tsix\n7\tseven")
                    readback(server, f"s5_{mode}_default", "9\tfallback")
                    readback(server, f"s5_{mode}_buffer", "11\televen\n12\ttwelve")
                    read_nested(server, mode)
                    rows = server.client(f"SELECT id FROM s5_{mode}_many ORDER BY id FORMAT TSVRaw")
                    if rows != "\n".join(str(i) for i in range(256)):
                        raise RuntimeError(f"{mode}: missing, repeated or unexpected concurrent rows")
                for mode in ("before", "after"):
                    attempts.update(run_fault(probe, server, mode))
                    readback(server, f"s5_fault_{mode}", "" if mode == "before" else "22")
                wait_for_logs(server, attempts)
                print(f"PASS ClickHouse {server.version}: TCP/TLS inserts, exact rows, "
                      "buffered groups, both disconnect boundaries and no replay", flush=True)


if __name__ == "__main__":
    main()
