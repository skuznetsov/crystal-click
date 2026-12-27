#!/usr/bin/env python3
"""Measure a disposable loopback ClickHouse server against S9 Wide oracles."""
from __future__ import annotations

import argparse
import contextlib
import http.client
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import tempfile
import time

from parallel_scan_benchmark import server_config, sha256_path
from mergetree_types import REGISTRY, check_binary, checked_inputs, fingerprint, host
from report_mergetree_types import NUMERIC_KEYS

CASES = {key: (REGISTRY[key].sql_type, int(re.search(r"\d+$", key)[0]) // 8) for key in NUMERIC_KEYS}
SETTINGS = ("max_threads=1, checksum_on_read=1, use_query_cache=0, "
            "use_query_condition_cache=0, use_uncompressed_cache=0, "
            "output_format_parallel_formatting=0, max_block_size=8192, "
            "merge_tree_use_deserialization_prefixes_cache=0, log_queries=0, log_query_threads=0")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def request(port, sql, *, timed=False):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    try:
        start = time.monotonic_ns()
        conn.request("POST", "/?wait_end_of_query=1&buffer_size=2097152", body=sql.encode())
        response = conn.getresponse()
        data = response.read()
        wall_ns = time.monotonic_ns() - start
        require(response.status == 200, f"HTTP {response.status}: {data[:500]!r}")
        if not timed:
            return data
        summary = json.loads(response.getheader("X-ClickHouse-Summary") or "{}")
        require(all(k in summary for k in ("elapsed_ns", "read_rows", "read_bytes", "result_rows")),
                "missing server summary")
        return data, dict(server_ns=int(summary["elapsed_ns"]), read_rows=int(summary["read_rows"]),
                          read_bytes=int(summary["read_bytes"]), result_rows=int(summary["result_rows"]), wall_ns=wall_ns)
    finally:
        conn.close()


def ports():
    with contextlib.ExitStack() as stack:
        sockets = [stack.enter_context(socket.socket()) for _ in range(3)]
        for sock in sockets:
            sock.bind(("127.0.0.1", 0))
        return [sock.getsockname()[1] for sock in sockets]


@contextlib.contextmanager
def server(binary, expected_version):
    with tempfile.TemporaryDirectory(prefix="s9-rowbinary-") as tmp:
        base = Path(tmp).resolve()
        for name in ("store", "tmp", "user_files", "format_schemas", "access"):
            (base / name).mkdir()
        http_port, tcp, inter = ports()
        config = server_config(base, http_port, tcp, inter)
        (base / "config.xml").write_text(config)
        env = os.environ.copy()
        env.update(HOME=str(base), TMPDIR=str(base / "tmp"), CLICKHOUSE_WATCHDOG_ENABLE="0")
        with (base / "launcher.log").open("wb") as log:
            proc = subprocess.Popen([str(binary), "server", f"--config-file={base / 'config.xml'}"],
                                    cwd=base, env=env, stdin=subprocess.DEVNULL, stdout=log,
                                    stderr=subprocess.STDOUT, start_new_session=True)
        try:
            deadline = time.monotonic() + 45
            while True:
                if proc.poll() is not None:
                    raise RuntimeError(f"server exited: {(base / 'launcher.log').read_text()[-1500:]}")
                try:
                    version = request(http_port, "SELECT version() FORMAT TSVRaw").decode().strip()
                    data_path = request(http_port, "SELECT value FROM system.server_settings WHERE name='path' FORMAT TSVRaw").decode().strip()
                    require(version == expected_version and Path(data_path).resolve() == base / "store",
                            "server version or data directory mismatch")
                    break
                except (OSError, http.client.HTTPException):
                    if time.monotonic() >= deadline:
                        raise RuntimeError("server startup timed out")
                    time.sleep(.1)
            yield http_port, base, version
        finally:
            if proc.poll() is None:
                with contextlib.suppress(ProcessLookupError):
                    os.killpg(proc.pid, signal.SIGTERM)
                try:
                    proc.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    with contextlib.suppress(ProcessLookupError):
                        os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait(timeout=5)


def attach(port, base, key, sql_type, part):
    table = "s9_" + key
    request(port, f"CREATE TABLE {table} (pk UInt64, v {sql_type} CODEC(LZ4)) ENGINE=MergeTree ORDER BY pk "
                  "SETTINGS min_rows_for_wide_part=0, min_bytes_for_wide_part=0, "
                  "compress_marks=0, write_final_mark=1, max_compress_block_size=65536")
    paths = json.loads(request(port, f"SELECT data_paths FROM system.tables WHERE database='default' AND name='{table}' FORMAT JSONEachRow"))
    paths = paths["data_paths"]
    require(len(paths) == 1, "unexpected table path")
    target = Path(paths[0]).resolve()
    require(target.is_relative_to(base / "store"), "table outside isolated store")
    detached = target / "detached" / part.name
    require(not detached.exists(), "detached target already exists")
    shutil.copytree(part, detached)
    request(port, f"ALTER TABLE {table} ATTACH PART '{part.name}'")
    info = json.loads(request(port, f"SELECT path, part_type, rows FROM system.parts WHERE database='default' AND table='{table}' AND active FORMAT JSONEachRow"))
    attached = Path(info["path"]).resolve()
    require(attached.is_relative_to(base / "store") and info["part_type"] == "Wide", "attached part is not isolated Wide")
    files = [p for p in part.iterdir() if p.suffix in (".bin", ".mrk2")]
    require(files and all((attached / p.name).is_file() and sha256_path(p) == sha256_path(attached / p.name)
                          for p in files), "attached physical streams changed")
    return table, int(info["rows"])


def validate_report(report):
    def digest(value):
        return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) is not None

    require(report["format"] == 1 and re.fullmatch(r"\d+\.\d+\.\d+\.\d+", report["server_version"])
            and digest(report["server_sha256"]) and re.fullmatch(r"[0-9a-f]{40}", report["server_revision"]),
            "invalid server identity")
    require(type(report["rows"]) is int and report["rows"] > 0 and
            type(report["samples"]) is int and report["samples"] > 0 and
            type(report["warmups"]) is int and report["warmups"] >= 0, "invalid sample shape")
    require(report["cases"] and len(set(report["cases"])) == len(report["cases"]), "invalid cases")
    require(set(report["results"]) == set(report["cases"]), "incomplete results")
    for key, result in report["results"].items():
        require(key in CASES and result["sql_type"] == CASES[key][0] and result["rows"] == report["rows"]
                and result["bytes"] == report["rows"] * CASES[key][1]
                and digest(result["oracle_sha256"]) and digest(result["files_sha256"]), "invalid case shape")
        samples = result["samples"]
        require(len(samples) == report["samples"] + report["warmups"], "incomplete samples")
        for i, pair in enumerate(samples):
            require(pair["order"] == (["RowBinary", "Null"] if i % 2 == 0 else ["Null", "RowBinary"]),
                    "invalid pair order")
            for fmt in ("RowBinary", "Null"):
                sample = pair[fmt]
                require(all(type(sample[k]) is int and sample[k] >= 0
                            for k in ("server_ns", "wall_ns", "read_rows", "read_bytes", "result_rows"))
                        and sample["server_ns"] > 0 and sample["wall_ns"] > 0 and sample["read_rows"] == report["rows"]
                        and sample["read_bytes"] == report["rows"] * (8 + CASES[key][1])
                        and sample["result_rows"] == report["rows"], "invalid server evidence")
    return report


def run(args):
    require(host()["platform"] == args.expect_host, "wrong benchmark host")
    binary = args.clickhouse.resolve(strict=True)
    check_binary(binary, args.expect_host)
    version = subprocess.run([str(binary), "--version"], check=True, capture_output=True, text=True).stdout
    require(re.search(r"\b\d+\.\d+\.\d+\.\d+\b", version).group() == args.expect_version,
            "wrong binary version")
    spec = json.loads((args.fixtures / "manifest.json").read_text())
    keys = args.cases.split(",")
    require(keys and len(set(keys)) == len(keys) and all(k in CASES for k in keys), "invalid cases")
    require(args.samples > 0 and args.warmups >= 0 and not spec["failures"], "invalid sample counts or fixtures")
    report = dict(format=1, server_sha256=sha256_path(binary), server_version=args.expect_version,
                  host=host(), rows=spec["rows"], cases=keys, samples=args.samples, warmups=args.warmups, results={})
    with server(binary, args.expect_version) as (port, base, _):
        report["server_revision"] = request(
            port, "SELECT value FROM system.build_options WHERE name='VERSION_GITHASH' FORMAT TSVRaw"
        ).decode().strip()
        for key in keys:
            item, = [f for f in spec["fixtures"] if f["key"] == key and f["layout"] == "wide"]
            require(item["sql_type"] == CASES[key][0], "wrong fixture type")
            part, oracle = checked_inputs(args.fixtures.resolve(), item)
            expected = oracle.read_bytes()
            require(len(expected) == spec["rows"] * CASES[key][1], "wrong oracle shape")
            table, rows = attach(port, base, key, CASES[key][0], part)
            require(rows == spec["rows"], "wrong attached row count")
            samples = []
            for i in range(args.warmups + args.samples):
                order = ["RowBinary", "Null"] if i % 2 == 0 else ["Null", "RowBinary"]
                pair = dict(order=order)
                for fmt in order:
                    data, metrics = request(port, f"SELECT v FROM {table} ORDER BY pk SETTINGS {SETTINGS} FORMAT {fmt}", timed=True)
                    require(data == (expected if fmt == "RowBinary" else b""), f"{fmt} output differs")
                    pair[fmt] = metrics
                samples.append(pair)
            checked_inputs(args.fixtures.resolve(), item)
            report["results"][key] = dict(sql_type=CASES[key][0], rows=rows, bytes=len(expected),
                                          oracle_sha256=item["oracle"], files_sha256=fingerprint(item["files"]),
                                          samples=samples)
    require(sha256_path(binary) == report["server_sha256"], "server binary changed")
    validate_report(report)
    with args.output.open("x") as output:
        output.write(json.dumps(report, indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--clickhouse", type=Path, required=True)
    parser.add_argument("--expect-version", required=True)
    parser.add_argument("--expect-host", required=True)
    parser.add_argument("--fixtures", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--cases", default=",".join(CASES))
    parser.add_argument("--samples", type=int, default=10)
    parser.add_argument("--warmups", type=int, default=2)
    run(parser.parse_args())


if __name__ == "__main__":
    main()
