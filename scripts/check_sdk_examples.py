#!/usr/bin/env python3
"""Run the generated guide examples on disposable ClickHouse loopback servers.

The documentation build is offline. This separate check compiles the same
examples with only listener ports and the test CA substituted. It exercises
the optional INSERT example against a new table and checks its stored rows.
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile

from build_sdk_docs import ROOT, check_examples
from check_native_client import Server, free_ports, server_config


def build(work: Path, db_src: Path | None) -> tuple[Path, int]:
    (work / "src").symlink_to(ROOT / "src", target_is_directory=True)
    paths = [str(ROOT / "src"), subprocess.check_output(["crystal", "env", "CRYSTAL_PATH"], text=True).strip()]
    if db_src:
        paths.append(str(db_src.resolve(strict=True)))
    env = dict(os.environ, CRYSTAL_PATH=os.pathsep.join(paths))
    count = check_examples(work, bool(db_src), env)
    path = work / "examples.cr"
    source = path.read_text()
    for prefix in ("pool_size:", "telemetry:"):
        source = source.replace(f"Client.open({prefix}", f'Client.open(port: ENV["TCP"].to_i, {prefix}')
    source = source.replace("Client.open do", 'Client.open(port: ENV["TCP"].to_i) do')
    source = source.replace("CrystalClick::Cloud.new(",
                            'CrystalClick::Cloud.new(native_port: ENV["TLS"].to_i, '
                            'https_port: ENV["HTTPS"].to_i, ca_file: ENV["CA"],')
    source = source.replace("CrystalClick::HTTPClient.new(",
                            'CrystalClick::HTTPClient.new(port: ENV["HTTPS"].to_i, ca_file: ENV["CA"],')
    source = source.replace("localhost:9000/default", 'localhost:#{ENV["TCP"]}/default')
    for line in source.splitlines():
        if ("9000" in line or "Client.open" in line and 'port: ENV["TCP"]' not in line
                or ("Cloud.new" in line or "HTTPClient.new" in line) and 'ENV["HTTPS"]' not in line):
            raise ValueError("Guide endpoint changed. Review loopback overrides before executing.")
    # Run one top-level example per process. An unrelated query returning
    # the same scalar must never hide a broken example.
    invocations = re.findall(r"^example_(\d+)$", source, re.M)
    if invocations != [str(i) for i in range(1, count + 1)] or count != (12 if db_src else 11):
        raise ValueError("Update runtime assertions for the changed guide examples")
    source = re.sub(r"^example_(\d+)$", r'example_\1 if ARGV[0] == "\1"', source, flags=re.M)
    path.write_text(source)
    exe = work / "guide"
    subprocess.run(["crystal", "build", "examples.cr", "-o", str(exe)], cwd=work, env=env, check=True)
    return exe, count


def check_output(index: int, lines: list[str]) -> None:
    """Validate each observable result. File and embedded examples assert internally."""
    exact = {2: ["1", "1"], 3: ["42"], 7: ["42", "1"], 8: [], 9: [], 11: [], 12: ["10"]}
    if index in exact:
        ok = lines == exact[index]
    elif index == 1:
        ok = lines[:3] == ["10", "42", "1"] and len(lines) == 4 and "PoolStats" in lines[3]
    elif index == 4:
        ok = bool(lines) and lines[-1] == "Succeeded" and "1" in lines
    elif index == 5:
        # History can be unavailable with query logging disabled on the fixture.
        status = "CrystalClick::DiagnosticStatus::"
        ok = (len(lines) == 4 and lines[0] == "100000" and
              lines[1] in (status + "Unavailable", status + "Missing") and
              lines[-2:] == [status + "Present"] * 2)
    elif index == 6:
        ok = {"1", "operations=1 dropped=0", "unknown Native inserts=0",
              "confirmed input rows=0"} <= set(lines)
    elif index == 10:
        ok = bool(lines) and all("Confirmed" in line for line in lines)
    else:
        raise ValueError(f"No runtime control for example {index}")
    if not ok:
        raise RuntimeError(f"Unexpected output for guide example {index}: {lines!r}")


def check(exe: Path, count: int, binary: Path, root: Path) -> None:
    https, _ = free_ports()

    def config(path: Path, tcp: int, tls: int) -> str:
        return server_config(path, tcp, tls).replace("</clickhouse>", f"<https_port>{https}</https_port></clickhouse>")

    with Server(binary, root, config_factory=config) as instance:
        instance.client("CREATE TABLE sdk_example (id UInt64) ENGINE=MergeTree ORDER BY id")
        env = dict(os.environ, TCP=str(instance.tcp), TLS=str(instance.tls), HTTPS=str(https),
                   CA=str(instance.ca), CLICKHOUSE_USER="default", CLICKHOUSE_HOST="localhost",
                   CLICKHOUSE_PASSWORD="", CLICKHOUSE_DATABASE="default", CLICKHOUSE_SDK_INSERT_TABLE="sdk_example")
        for index in range(1, count + 1):
            result = subprocess.run([str(exe), str(index)], cwd=exe.parent, env=env, check=True,
                                    stdout=subprocess.PIPE, text=True, timeout=60)
            check_output(index, result.stdout.splitlines())
        if instance.client("SELECT id FROM sdk_example ORDER BY id FORMAT TSVRaw") != "0\n1\n2":
            raise RuntimeError("Guide INSERT readback differs")
        print(f"PASS {count} guide examples on {instance.version} with loopback ports and CA", flush=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--db-src", type=Path, help="Include the optional crystal-db example")
    parser.add_argument("--clickhouse", action="append", type=Path, required=True, help="Executable, repeatable")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="crystal-click-sdk-examples-") as tmp:
        work = Path(tmp).resolve()
        exe, count = build(work, args.db_src)
        for i, binary in enumerate(args.clickhouse):
            check(exe, count, binary.resolve(strict=True), work / f"server-{i}")


if __name__ == "__main__":
    main()
