#!/usr/bin/env python3
"""Qualify the bounded HTTP client against disposable loopback ClickHouse servers."""
import argparse
import contextlib
import http.client
import http.server
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit

from check_native_client import Server, server_config

ROOT = Path(__file__).resolve().parents[1]
TRAILERS = {
    "trailer": "X-ClickHouse-Exception-Code: 395",
    "trailerinsert": "X-ClickHouse-Exception-Code: 395",
    "trailerundeclared": "x-clickhouse-exception-code: unexpected",
    "traileridentity": "X-ClickHouse-Query-Id: different",
    "trailerformat": "X-ClickHouse-Format: CSV",
    "trailerframing": "Content-Length: 0",
    "trailerencoding": "Content-Encoding: gzip",
    "trailertag": "X-ClickHouse-Exception-Tag: unexpected",
    "trailersummary": 'X-ClickHouse-Summary: {"result_rows":"0"}',
    "chunked": "X-Trace: harmless",
    "cleaninsert": "",
}
INSERTS = ("lostinsert", "unframedinsert", "trailerinsert", "cleaninsert")


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def invoke(probe, mode, host, port, tls=False, ca="-"):
    result = subprocess.run([str(probe), mode, host, str(port), "tls" if tls else "plain", str(ca)],
                            capture_output=True, text=True, timeout=12)
    if result.returncode:
        raise AssertionError(f"{mode}: {result.stderr}")
    return result.stdout.strip()


@contextlib.contextmanager
def scripted(kind, upstream=None):
    hits = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            hits.append(parse_qs(urlsplit(self.path).query))
            payload = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            if upstream is not None:
                # Discard a real successful acknowledgement after the server
                # consumed the request. The caller can only observe a disconnect.
                with contextlib.closing(http.client.HTTPConnection("127.0.0.1", upstream, timeout=5)) as conn:
                    conn.request("POST", self.path, payload, {"X-ClickHouse-User": "default"})
                    response = conn.getresponse()
                    hits[-1]["applied"] = response.status == 200 and response.read() == b""
            if kind == "lostinsert":
                self.connection.shutdown(socket.SHUT_RDWR)
                self.connection.close()
                return
            # One valid UInt64 block followed by optional framing faults.
            body = bytes.fromhex("0101016e0655496e7436340100000000000000")
            if kind == "late":
                body += b"\r\n__exception__\r\nCode: 395. DB::Exception: late"
            elif kind == "tagged":
                body += b"\r\n__exception__\r\nrandom-tag\r\nCode: 395. DB::Exception: late"
            elif kind == "schema":
                body += body.replace(b"n", b"x", 1)
            elif kind == "limit":
                body *= 10
            elif kind in ("empty", "badempty"):
                body = b""
            elif kind == "decode":
                body += b"\x01"
            elif kind in ("expanded", "expandedok"):
                # 64 empty strings per block. Wire bytes alone fit with room
                # to spare, but both retained reference arrays must be charged.
                block = b"\x01\x40\x01s\x06String" + bytes(64)
                body = block * (2 if kind == "expanded" else 1)
            elif kind == "blocklimit":
                body *= 2
            elif kind == "lostquery":
                self.connection.shutdown(socket.SHUT_RDWR)
                self.connection.close()
                return
            if kind == "redirect":
                self.send_response(302)
                self.send_header("Location", "/other")
                self.end_headers()
                return
            if kind == "server":
                self.send_response(500)
                self.send_header("X-ClickHouse-Exception-Code", "395")
                self.end_headers()
                return
            self.send_response(200)
            self.send_header("X-ClickHouse-Format", "CSV" if kind == "format" else "Native")
            if kind == "tagged":
                self.send_header("X-ClickHouse-Exception-Tag", "random-tag")
            if kind == "encoded":
                self.send_header("Content-Encoding", "gzip")
            if kind == "empty":
                self.send_header("X-ClickHouse-Summary", '{"result_rows":"0"}')
            if kind == "identity":
                self.send_header("X-ClickHouse-Query-Id", "different")
            elif kind != "missingid":
                self.send_header("X-ClickHouse-Query-Id", hits[-1]["query_id"][0])
            if kind in TRAILERS:
                field = TRAILERS[kind]
                self.send_header("Transfer-Encoding", "chunked")
                if field and kind != "trailerundeclared":
                    self.send_header("Trailer", field.split(":", 1)[0])
                self.end_headers()
                if kind not in INSERTS:
                    self.wfile.write(f"{len(body):x}\r\n".encode() + body + b"\r\n")
                self.wfile.write(b"0\r\n" + (field.encode() + b"\r\n" if field else b"") + b"\r\n")
                return
            if kind == "chunklimit":
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                self.wfile.write(f"{len(body):x}\r\n".encode() + body + b"\r\n0\r\n\r\n")
                return
            if kind in ("unframed", "unframedinsert"):
                self.end_headers()
                if kind == "unframed":
                    self.wfile.write(body)
                self.close_connection = True
                return
            self.send_header("Content-Length", str(len(body) + (5 if kind == "truncated" else 0)))
            self.end_headers()
            if kind == "deadline":
                try:
                    for byte in body:
                        self.wfile.write(bytes([byte]))
                        self.wfile.flush()
                        time.sleep(0.05)
                except (BrokenPipeError, ConnectionResetError):
                    pass
                return
            self.wfile.write(body)
            if kind == "truncated":
                self.close_connection = True

        def log_message(self, *_):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield server.server_port, hits
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--clickhouse", action="append", type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="s6-http-") as tmp:
        base = Path(tmp)
        probe = base / "probe"
        subprocess.run(["crystal", "build", str(ROOT / "scripts/support/http_client_probe.cr"),
                        "-o", str(probe)], cwd=ROOT, check=True, timeout=90)
        for mode in (*TRAILERS, "scriptok", "expandedok", "expanded", "empty", "badempty", "metrics", "callback", "late", "tagged", "schema", "encoded", "limit",
                     "decode", "blocklimit", "chunklimit", "deadline", "unframed", "unframedinsert", "truncated", "redirect", "server", "format", "identity", "missingid",
                     "lostquery", "lostinsert"):
            with scripted(mode) as (port, hits):
                print(invoke(probe, mode, "127.0.0.1", port))
                expected = 2 if mode == "metrics" else 1
                assert len(hits) == expected and all(len(hit["query_id"]) == 1 for hit in hits), (mode, hits)
                assert len({hit["query_id"][0] for hit in hits}) == expected
                for hit in hits:
                    if mode not in INSERTS:
                        assert hit["readonly"] == ["2"], (mode, hit)
                    else:
                        assert "readonly" not in hit, (mode, hit)
        for index, binary in enumerate(args.clickhouse):
            hp, sp = free_port(), free_port()
            while hp == sp:
                sp = free_port()

            def config(path, tcp, tls):
                config = server_config(path, tcp, tls).replace("<log_queries>0</log_queries>", "<log_queries>1</log_queries>")
                return config.replace("</clickhouse>",
                    f"<http_port>{hp}</http_port><https_port>{sp}</https_port>"
                    "<query_log><database>system</database><table>query_log</table>"
                    "<flush_interval_milliseconds>1000</flush_interval_milliseconds></query_log></clickhouse>")

            with Server(binary.resolve(), base / f"server-{index}", config_factory=config) as server:
                print("ClickHouse", server.version)
                identities = []
                plain = invoke(probe, "query", "127.0.0.1", hp)
                print(plain)
                identities.append(plain.split()[-1])
                print(invoke(probe, "zero", "127.0.0.1", hp))
                unsupported = invoke(probe, "date", "127.0.0.1", hp)
                print(unsupported)
                identities.append(unsupported.split()[-1])
                print(invoke(probe, "parameter", "localhost", sp, True, server.ca))
                failed = invoke(probe, "throw", "localhost", sp, True, server.ca)
                print(failed)
                identities.append(failed.split()[-1])
                secure = invoke(probe, "query", "localhost", sp, True, server.ca)
                print(secure)
                identities.append(secure.split()[-1])
                print(invoke(probe, "tlsfailure", "127.0.0.1", sp, True, server.ca))
                print(invoke(probe, "tlsfailure", "localhost", sp, True))
                server.client("CREATE TABLE s6_http_test (n UInt64) ENGINE=Memory")
                inserted = invoke(probe, "insert", "127.0.0.1", hp)
                print(inserted)
                identities.append(inserted.split()[-1])
                assert server.client("SELECT arraySort(groupArray(n)) FROM s6_http_test") == "[7,8]"
                with scripted("lostinsert", upstream=hp) as (port, hits):
                    lost = invoke(probe, "lostinsert", "127.0.0.1", port)
                    print(lost)
                    identities.append(lost.split()[-1])
                    assert len(hits) == 1 and hits[0]["applied"]
                    assert hits[0]["query_id"] == [identities[-1]]
                assert server.client("SELECT arraySort(groupArray(n)) FROM s6_http_test") == "[7,7,8,8]"
                assert len(set(identities)) == len(identities)
                server.client("SYSTEM FLUSH LOGS")
                for query_id in identities:
                    count = server.client(f"SELECT count() FROM system.query_log WHERE type = 'QueryStart' AND query_id = '{query_id}'")
                    assert count == "1", (query_id, count)
                print("query starts verified", len(identities))


if __name__ == "__main__":
    main()
