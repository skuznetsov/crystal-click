#!/usr/bin/env python3
"""Exercise the Native client against disposable, loopback-only ClickHouse servers.

Pass --clickhouse once per binary. All server state, certificates, and the
compiled probe live in a temporary directory and are removed on exit.
"""

from __future__ import annotations

import argparse
import contextlib
import html
import os
import selectors
import shutil
import signal
import socket
import ssl
import subprocess
import tempfile
import time
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
PROBE_SOURCE = ROOT / "scripts/support/native_client_probe.cr"


def run(command: list[str], *, timeout: float = 15, **kwargs) -> subprocess.CompletedProcess:
    return subprocess.run(command, check=True, timeout=timeout, capture_output=True, **kwargs)


def certificates(base: Path) -> Path:
    """Create an ephemeral CA and a server certificate valid only for localhost."""
    ca = base / "ca.pem"
    ca_key = base / "ca.key"
    key = base / "server.key"
    csr = base / "server.csr"
    cert = base / "server.pem"
    extensions = base / "extensions.cnf"
    extensions.write_text(
        "basicConstraints=critical,CA:FALSE\n"
        "keyUsage=critical,digitalSignature,keyEncipherment\n"
        "extendedKeyUsage=serverAuth\n"
        "subjectKeyIdentifier=hash\n"
        "authorityKeyIdentifier=keyid:always\n"
        "subjectAltName=DNS:localhost\n"
    )
    run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
         "-subj", "/CN=Native client test CA", "-addext", "basicConstraints=critical,CA:TRUE",
         "-addext", "keyUsage=critical,keyCertSign,cRLSign",
         "-addext", "subjectKeyIdentifier=hash",
         "-keyout", str(ca_key), "-out", str(ca)])
    run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes",
         "-subj", "/CN=localhost", "-keyout", str(key), "-out", str(csr)])
    run(["openssl", "x509", "-req", "-in", str(csr), "-CA", str(ca),
         "-CAkey", str(ca_key), "-CAcreateserial", "-days", "1", "-sha256",
         "-extfile", str(extensions), "-out", str(cert)])
    ca_key.chmod(0o600)
    key.chmod(0o600)
    return ca


def free_ports() -> tuple[int, int]:
    # Hold both reservations together so the two ports cannot coincide.
    with contextlib.ExitStack() as stack:
        sockets = [stack.enter_context(socket.socket()) for _ in range(2)]
        for sock in sockets:
            sock.bind(("127.0.0.1", 0))
        return tuple(sock.getsockname()[1] for sock in sockets)


def server_config(base: Path, tcp: int, tls: int) -> str:
    def path(name: str, directory: bool = False) -> str:
        return html.escape(str(base / name) + ("/" if directory else ""), quote=False)

    return f"""<?xml version="1.0"?>
<clickhouse>
  <logger><level>warning</level><console>true</console></logger>
  <path>{path('store', True)}</path>
  <tmp_path>{path('tmp', True)}</tmp_path>
  <user_files_path>{path('user_files', True)}</user_files_path>
  <format_schema_path>{path('format_schemas', True)}</format_schema_path>
  <access_control_path>{path('access', True)}</access_control_path>
  <listen_host>127.0.0.1</listen_host>
  <tcp_port>{tcp}</tcp_port><tcp_port_secure>{tls}</tcp_port_secure>
  <openSSL><server>
    <certificateFile>{path('server.pem')}</certificateFile>
    <privateKeyFile>{path('server.key')}</privateKeyFile>
    <verificationMode>none</verificationMode>
    <disableProtocols>sslv2,sslv3,tlsv1,tlsv1_1</disableProtocols>
  </server></openSSL>
  <profiles><default><max_threads>4</max_threads><log_queries>0</log_queries></default></profiles>
  <users><default><password/><networks><ip>127.0.0.1</ip></networks><profile>default</profile><quota>default</quota></default></users>
  <quotas><default><interval><duration>3600</duration><queries>0</queries><errors>0</errors><result_rows>0</result_rows><read_rows>0</read_rows><execution_time>0</execution_time></interval></default></quotas>
</clickhouse>
"""


class Server:
    def __init__(self, binary: Path, base: Path, *, config_factory=server_config):
        self.binary = binary
        self.base = base
        self.config_factory = config_factory
        self.proc: subprocess.Popen | None = None
        self.tcp, self.tls = free_ports()

    def client(self, sql: str, qid: str | None = None) -> str:
        command = [str(self.binary), "client", "--config-file", str(self.base / "client.xml"),
                   "--host", "127.0.0.1", "--port", str(self.tcp), "--user", "default",
                   "--connect_timeout=2", "--receive_timeout=3", "--send_timeout=3"]
        if qid is not None:
            command.append(f"--param_qid={qid}")
        command.extend(["--query", sql])
        return run(command, timeout=5, text=True).stdout.strip()

    def __enter__(self) -> Server:
        self.base.mkdir(parents=True)
        for name in ("store", "tmp", "user_files", "format_schemas", "access"):
            (self.base / name).mkdir()
        self.ca = certificates(self.base)
        (self.base / "config.xml").write_text(self.config_factory(self.base, self.tcp, self.tls))
        (self.base / "client.xml").write_text("<config/>\n")
        env = os.environ.copy()
        env.update(HOME=str(self.base), TMPDIR=str(self.base / "tmp"), CLICKHOUSE_WATCHDOG_ENABLE="0")
        with (self.base / "launcher.log").open("wb") as log:
            self.proc = subprocess.Popen(
                [str(self.binary), "server", f"--config-file={self.base / 'config.xml'}"],
                cwd=self.base, env=env, stdin=subprocess.DEVNULL, stdout=log,
                stderr=subprocess.STDOUT, start_new_session=True)
        try:
            deadline = time.monotonic() + 45
            while time.monotonic() < deadline:
                if self.proc.poll() is not None:
                    raise RuntimeError(f"ClickHouse server exited with status {self.proc.returncode}")
                try:
                    with socket.create_connection(("127.0.0.1", self.tcp), timeout=0.3):
                        pass
                    self.version = self.client("SELECT version() FORMAT TSVRaw")
                    return self
                except (OSError, subprocess.SubprocessError):
                    time.sleep(0.1)
            raise RuntimeError("ClickHouse server did not become ready within 45 seconds")
        except BaseException:
            self.stop()
            raise

    def stop(self) -> None:
        if self.proc is None:
            return
        if self.proc.poll() is None:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(self.proc.pid, signal.SIGTERM)
            try:
                self.proc.wait(timeout=8)
            except subprocess.TimeoutExpired:
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(self.proc.pid, signal.SIGKILL)
                self.proc.wait(timeout=5)

    def __exit__(self, *_exc) -> None:
        self.stop()

    def check_tls_control(self) -> None:
        for context, hostname, expected in (
            (ssl.create_default_context(cafile=str(self.ca)), "localhost", True),
            (ssl.create_default_context(cafile=str(self.ca)), "127.0.0.1", False),
            (ssl.create_default_context(), "localhost", False),
        ):
            try:
                with socket.create_connection(("127.0.0.1", self.tls), timeout=3) as sock:
                    with context.wrap_socket(sock, server_hostname=hostname):
                        pass
            except ssl.SSLCertVerificationError:
                if expected:
                    raise
            else:
                if not expected:
                    raise RuntimeError(f"TLS control unexpectedly accepted {hostname}")

    def active(self, qid: str) -> tuple[int, int] | None:
        result = self.client(
            "SELECT read_rows, total_rows_approx FROM system.processes "
            "WHERE query_id = {qid:String} AND user = currentUser() FORMAT TSVRaw", qid)
        if not result:
            return None
        rows, total = result.split("\t")
        return int(rows), int(total)


def probe_args(probe: Path, server: Server, mode: str) -> list[str]:
    return [str(probe), str(server.tcp), str(server.tls), str(server.ca), mode]


def check_probe(probe: Path, server: Server, mode: str) -> None:
    result = subprocess.run(probe_args(probe, server, mode), capture_output=True,
                            timeout=20, text=True)
    if result.returncode:
        raise RuntimeError(f"{mode} probe failed ({result.returncode}): {result.stderr[:4096]}")
    if result.stdout.strip() != f"PASS {mode}":
        raise RuntimeError(f"unexpected {mode} probe output: {result.stdout!r}")


def check_cancel(probe: Path, server: Server, mode: str) -> str:
    # A line from the client marks observed progress before delivery. Independently
    # observe that exact attempt on the server before allowing the client to cancel.
    with tempfile.TemporaryFile() as errors:
        proc = subprocess.Popen(probe_args(probe, server, mode), stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, stderr=errors)
        try:
            deadline = time.monotonic() + 15
            received = bytearray()
            with selectors.DefaultSelector() as selector:
                selector.register(proc.stdout, selectors.EVENT_READ)
                while b"\n" not in received and time.monotonic() < deadline:
                    if not selector.select(timeout=max(0, deadline - time.monotonic())):
                        break
                    chunk = os.read(proc.stdout.fileno(), 4096)
                    if not chunk:
                        break
                    received.extend(chunk)
            line = bytes(received).split(b"\n", 1)[0].decode()
            if not line.startswith("PROGRESS "):
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)
                errors.seek(0)
                raise RuntimeError(f"no progress marker from probe: {line!r}; "
                                   f"{errors.read(4096).decode(errors='replace')}")
            qid = line.removeprefix("PROGRESS ")
            if not qid or len(qid) > 128 or not all(c.isalnum() or c in "-_" for c in qid):
                raise RuntimeError("invalid attempt ID from probe")
            observed = server.active(qid)
            if observed is None or observed[0] <= 0:
                raise RuntimeError(f"server did not observe progress for attempt: {observed!r}")
            proc.stdin.write(b"cancel\n")
            proc.stdin.flush()
            output, _ = proc.communicate(timeout=10)
            lines = output.decode().splitlines()
            if (proc.returncode or len(lines) != 2 or
                    lines[0] not in ("BOUNDARY EndOfStream", "BOUNDARY ServerException") or
                    lines[1] != f"PASS {mode}"):
                errors.seek(0)
                raise RuntimeError(f"cancel probe failed ({proc.returncode}): "
                                   f"{output!r}; {errors.read(4096).decode(errors='replace')}")
            deadline = time.monotonic() + 5
            while server.active(qid) is not None and time.monotonic() < deadline:
                time.sleep(0.1)
            if server.active(qid) is not None:
                raise RuntimeError("cancelled attempt remains in system.processes")
            return lines[0].removeprefix("BOUNDARY ")
        finally:
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)


def resolve_binary(name: str) -> Path:
    found = shutil.which(name)
    if found is None:
        raise RuntimeError(f"executable not found: {name}")
    return Path(found).resolve()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", action="append", metavar="PATH",
                        help="ClickHouse executable; repeat for each version (default: clickhouse)")
    args = parser.parse_args()
    binaries = [resolve_binary(name) for name in (args.clickhouse or ["clickhouse"])]
    with tempfile.TemporaryDirectory(prefix="crystal-click-native-") as tmp:
        base = Path(tmp)
        probe = base / "native_client_probe"
        try:
            run([str(resolve_binary("crystal")), "build", str(PROBE_SOURCE), "-o", str(probe)], timeout=180)
        except subprocess.CalledProcessError as exc:
            raise RuntimeError(f"Crystal probe compilation failed: "
                               f"{exc.stderr[:4096].decode(errors='replace')}") from exc
        for index, binary in enumerate(binaries):
            with Server(binary, base / f"server-{index}") as server:
                server.check_tls_control()
                for mode in ("smoke", "tls", "tls-untrusted", "tls-hostname", "tls-auth",
                             "metadata", "expanded", "early", "late", "consumer", "typed", "tls-typed"):
                    check_probe(probe, server, mode)
                modes = ("cancel", "cancel-tls", "cancel-typed", "cancel-typed-tls")
                boundaries = [check_cancel(probe, server, mode) for mode in modes]
                print(f"PASS ClickHouse {server.version}: TCP, TLS, trust/hostname rejection, "
                      f"typed delivery, expanded limit recovery, early exit, late error, progress and cancellation "
                      f"(54429 TCP/TLS {boundaries[0]}/{boundaries[1]}, "
                      f"54459 TCP/TLS {boundaries[2]}/{boundaries[3]})", flush=True)


if __name__ == "__main__":
    main()
