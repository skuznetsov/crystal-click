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
    path.write_text(source)
    exe = work / "guide"
    subprocess.run(["crystal", "build", "examples.cr", "-o", str(exe)], cwd=work, env=env, check=True)
    return exe, count


def check(exe: Path, count: int, binary: Path, root: Path) -> None:
    https, _ = free_ports()

    def config(path: Path, tcp: int, tls: int) -> str:
        return server_config(path, tcp, tls).replace("</clickhouse>", f"<https_port>{https}</https_port></clickhouse>")

    with Server(binary, root, config_factory=config) as instance:
        instance.client("CREATE TABLE sdk_example (id UInt64) ENGINE=MergeTree ORDER BY id")
        env = dict(os.environ, TCP=str(instance.tcp), TLS=str(instance.tls), HTTPS=str(https),
                   CA=str(instance.ca), CLICKHOUSE_USER="default", CLICKHOUSE_HOST="localhost",
                   CLICKHOUSE_PASSWORD="", CLICKHOUSE_DATABASE="default", CLICKHOUSE_SDK_INSERT_TABLE="sdk_example")
        result = subprocess.run([str(exe)], cwd=exe.parent, env=env, check=True,
                                stdout=subprocess.PIPE, text=True, timeout=60)
        if result.stdout.splitlines().count("42") < 3 or not all(
                text in result.stdout for text in ("Succeeded", "Confirmed")):
            raise RuntimeError("Unexpected guide results")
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
