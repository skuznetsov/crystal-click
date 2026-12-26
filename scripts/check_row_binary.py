#!/usr/bin/env python3
"""Qualify headerless RowBinary with independent ClickHouse and Crystal fixtures."""

import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile

# Import the existing SQL and byte-level oracle without generating workspace files.
sys.dont_write_bytecode = True
import check_native_types as oracle

ROOT = Path(__file__).resolve().parents[1]
PROBE = ROOT / "scripts/support/row_binary_probe.cr"


def decode_with_clickhouse(clickhouse, data):
    names = ", ".join(name for name, _ in oracle.FIELDS)
    options = ("--input-format", "RowBinary", "--structure", oracle.STRUCTURE, "--file", "-")
    return oracle.local(clickhouse, f"SELECT {names} FROM table SETTINGS max_threads=1, "
                        "input_format_parallel_parsing=0 FORMAT RowBinary", options, data)


def check(clickhouse, executable):
    print(oracle.local(clickhouse).decode().strip(), flush=True)
    chunks = []
    for start, count in ((0, 3), (3, 2)):
        sql = oracle.query(start, count)
        wire = oracle.local(clickhouse, sql + " FORMAT RowBinary")
        oracle.compare_bytes(wire, oracle.expected_binary(start, count), f"SQL rows {start}")
        chunks.append(wire)
    expected = oracle.expected_binary(0, 5)
    source = b"".join(chunks)
    oracle.compare_bytes(source, expected, "ClickHouse RowBinary")
    rows = oracle.expected_rows(0, 5)
    oracle.check_blocks(oracle.run([executable, "read", "1"], b""), [], "empty RowBinary input")
    # A read limit changes only the SDK batch boundary, including short IO.
    for limit in (1, 3, 17):
        blocks = [(rows[i:i + limit]) for i in range(0, len(rows), limit)]
        oracle.check_blocks(oracle.run([executable, "read", str(limit)], source), blocks,
                            f"ClickHouse to Crystal, batch {limit}")
    encoded = oracle.run([executable, "write"])
    oracle.compare_bytes(encoded, expected, "Crystal to independent wire oracle")
    oracle.compare_bytes(decode_with_clickhouse(clickhouse, encoded), expected,
                         "ClickHouse readback of Crystal output")
    malformed = [
        ("UInt128", bytes(15)),
        ("Bool", b"\x02"),
        ("Nullable(String)", b"\x02"),
        ("Nullable(UInt64)", b"\x00\x01"),
        ("String", b"\x03ab"),
        ("String", b"\x80\x00"),
        ("String", oracle.varuint(1 << 40)),
        ("Array(UInt8)", oracle.varuint((1 << 64) - 1)),
        ("Array(String)", b"\x01\x02x"),
        ("Map(String, String)", b"\x01\x01a\x03x"),
        ("String", b"\xff" * 9 + b"\x02"),
    ]
    for kind, data in malformed:
        oracle.run([executable, "reject", kind], data)
    print(f"{len(oracle.FIELDS)} columns, 5 rows, both directions, short reads, "
          f"{len(malformed)} malformed rows passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", action="append",
                        help="ClickHouse binary (repeatable, defaults to the two pinned versions)")
    args = parser.parse_args()
    binaries = [str(Path(p).expanduser()) for p in (args.clickhouse or oracle.DEFAULT_CLICKHOUSE)]
    with tempfile.TemporaryDirectory(prefix="crystal-row-binary-") as scratch:
        executable = str(Path(scratch) / "row-binary-probe")
        env = {**os.environ, "CRYSTAL_CACHE_DIR": str(Path(scratch) / "crystal-cache")}
        oracle.run(["crystal", "build", str(PROBE), "--no-debug", "-o", executable],
                   timeout=180, env=env)
        for clickhouse in binaries:
            check(clickhouse, executable)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.TimeoutExpired, ValueError) as error:
        raise SystemExit(f"RowBinary interoperability check failed: {error}") from error
