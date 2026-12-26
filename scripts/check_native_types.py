#!/usr/bin/env python3
"""Check the exact S3 Native type profile against ClickHouse local.

The two directions use independent fixtures. ClickHouse produces the input
blocks for Crystal; ClickHouse also decodes Crystal's independently constructed
blocks. RowBinary is the oracle for the logical values and their exact bits.
No server, persistent database or storage build is used.
"""

import argparse
import json
import os
import struct
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
PROBE = ROOT / "scripts/support/native_types_probe.cr"
DEFAULT_CLICKHOUSE = (
    "~/.clickhouse/versions/26.9.22.1/clickhouse",
    "~/.clickhouse/versions/26.11.1.2919/clickhouse",
)

# The float fixtures are bit patterns. Strings are bytes, including invalid
# UTF-8. Maps are ordered pairs, so duplicate keys remain distinguishable.
SCHEMA = [
    ("u8", "UInt8", [0, 255, 42, 7, 128]),
    ("a8", "Array(UInt8)", [[0, 255], [], [1, 2, 3], [255], []]),
    ("n8", "Nullable(UInt8)", [None, 7, 0, None, 255]),
    ("u16", "UInt16", [0, 65535, 1, 1 << 15, 42]),
    ("u32", "UInt32", [0, (1 << 32) - 1, 1, 1 << 31, 42]),
    ("u64", "UInt64", [0, (1 << 64) - 1, 1, 1 << 63, 42]),
    ("u128", "UInt128", [0, (1 << 128) - 1, 1, 1 << 127, 42]),
    *[(f"i{bits}", f"Int{bits}", [-(1 << (bits - 1)), (1 << (bits - 1)) - 1, 0, -1, 1])
      for bits in (8, 16, 32, 64, 128)],
    ("f32", "Float32", [0, 0x80000000, 0x7FC01234, 0x7F800000, 1]),
    ("f64", "Float64", [0, 0x8000000000000000, 0x7FF8000000001234, 0xFFF0000000000000, 1]),
    ("b", "Bool", [False, True, True, False, True]),
    ("s", "String", [b"", b"\x00a\xff", b"\xc3\xa9", b"\x80\x00\xfe", b"abc"]),
    ("ns", "Nullable(String)", [None, b"", b"\x00\xff", None, b"x"]),
    ("nu", "Nullable(UInt64)", [None, 0, (1 << 64) - 1, None, 42]),
    ("as", "Array(String)", [[], [b"", b"a"], [b"\xff", b"\x00"], [], [b"z"]]),
    ("au", "Array(UInt64)", [[], [0, (1 << 64) - 1], [1], [], [42, 1 << 63]]),
    ("mu", "Map(String, UInt64)", [
        [], [(b"x", 0), (b"x", (1 << 64) - 1)], [(b"", 1), (b"\xff", 2)], [], [(b"a", 42)]
    ]),
    ("ms", "Map(String, String)", [
        [], [(b"x", b""), (b"x", b"\x00\xff")], [(b"", b"\x80"), (b"\xff", b"v")],
        [], [(b"a", b"b")]
    ]),
]
FIELDS = [(name, kind) for name, kind, _ in SCHEMA]
STRUCTURE = ", ".join(f"{name} {kind}" for name, kind in FIELDS)


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(command, data=b"", timeout=90, env=None):
    result = subprocess.run(command, input=data, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, timeout=timeout, cwd=ROOT, env=env)
    if result.returncode:
        error = result.stderr.decode("utf-8", "replace").strip()
        raise RuntimeError(f"{command[0]} exited {result.returncode}: {error}")
    return result.stdout


def local(clickhouse, sql=None, options=(), data=b""):
    # Each invocation owns its path. In particular Native input cannot leave
    # tables or settings behind for a later oracle invocation.
    with tempfile.TemporaryDirectory(prefix="clickhouse-native-types-") as path:
        command = [clickhouse, "local", "--path", path, *options]
        command += ["--query", sql] if sql is not None else ["--version"]
        return run(command, data)


def sql_value(kind, value):
    if kind.startswith("Nullable("):
        if value is None:
            return f"CAST(NULL, '{kind}')"
        return f"CAST({sql_value(kind[9:-1], value)}, '{kind}')"
    if kind.startswith("Array("):
        child = kind[6:-1]
        return f"CAST([{', '.join(sql_value(child, v) for v in value)}], '{kind}')"
    if kind.startswith("Map("):
        child = "UInt64" if kind == "Map(String, UInt64)" else "String"
        if not value:
            return f"CAST(map(), '{kind}')"
        args = [arg for key, val in value for arg in (sql_value("String", key), sql_value(child, val))]
        return f"CAST(map({', '.join(args)}), '{kind}')"
    if kind == "String":
        return f"unhex('{value.hex()}')"
    if kind == "Bool":
        return f"CAST({int(value)}, 'Bool')"
    if kind in ("Float32", "Float64"):
        bits = int(kind[5:])
        return f"reinterpretAs{kind}(toUInt{bits}('{value}'))"
    return f"to{kind}('{value}')"


def query(start, count):
    # One independently specified SQL expression per column. Explicit casts
    # make even empty collections and nullable branches retain their type.
    columns = []
    for name, kind, values in SCHEMA:
        choices = [sql_value(kind, value) for value in values]
        terms = [term for i, choice in enumerate(choices[:-1]) for term in (f"number = {i}", choice)]
        expr = f"multiIf({', '.join([*terms, choices[-1]])})"
        columns.append(f"CAST({expr}, '{kind}') AS {name}")
    return f"SELECT {', '.join(columns)} FROM numbers({start}, {count}) SETTINGS max_threads=1"


def varuint(value):
    result = bytearray()
    while value >= 128:
        result.append((value & 127) | 128)
        value >>= 7
    result.append(value)
    return bytes(result)


def rowbinary(kind, value):
    # ClickHouse RowBinary is row oriented, independent of Native's
    # column-oriented layout. Compare bytes to preserve NaN payloads and -0.
    if kind.startswith("Nullable("):
        return b"\x01" if value is None else b"\x00" + rowbinary(kind[9:-1], value)
    if kind.startswith("Array("):
        return varuint(len(value)) + b"".join(rowbinary(kind[6:-1], v) for v in value)
    if kind.startswith("Map("):
        child = "UInt64" if kind == "Map(String, UInt64)" else "String"
        return varuint(len(value)) + b"".join(
            rowbinary("String", key) + rowbinary(child, val) for key, val in value)
    if kind == "String":
        return varuint(len(value)) + value
    if kind == "Bool":
        return bytes([value])
    if kind.startswith("Float"):
        return value.to_bytes(int(kind[5:]) // 8, "little")
    signed = kind.startswith("Int")
    bits = int(kind[3:] if signed else kind[4:])
    return value.to_bytes(bits // 8, "little", signed=signed)


def canonical(kind, value):
    if kind.startswith("Nullable("):
        return None if value is None else canonical(kind[9:-1], value)
    if kind.startswith("Array("):
        return [canonical(kind[6:-1], v) for v in value]
    if kind.startswith("Map("):
        child = "UInt64" if kind == "Map(String, UInt64)" else "String"
        return [[canonical("String", key), canonical(child, val)] for key, val in value]
    if kind == "String":
        return value.hex()
    if kind == "Bool":
        return value
    if kind in ("Float32", "Float64"):
        return f"{value:0{int(kind[5:]) // 4}x}"
    return str(value)


def expected_rows(start, count):
    return [[canonical(kind, values[row]) for _, kind, values in SCHEMA]
            for row in range(start, start + count)]


def expected_binary(start, count):
    return b"".join(rowbinary(kind, values[row]) for row in range(start, start + count)
                    for _, kind, values in SCHEMA)


def compare_bytes(actual, expected, label):
    if actual == expected:
        return
    offset = next((i for i, (a, b) in enumerate(zip(actual, expected)) if a != b),
                  min(len(actual), len(expected)))
    raise RuntimeError(f"{label}: byte mismatch at {offset}, sizes {len(actual)}/{len(expected)}, "
                       f"actual {actual[offset:offset + 24].hex()}, "
                       f"expected {expected[offset:offset + 24].hex()}")


def native_decode(clickhouse, data):
    options = ("--input-format", "Native", "--structure", STRUCTURE, "--file", "-")
    names = ", ".join(name for name, _ in FIELDS)
    return local(clickhouse, f"SELECT {names} FROM table SETTINGS max_threads=1, "
                 "input_format_parallel_parsing=0 FORMAT RowBinary", options, data)


def check_blocks(encoded, expected, label):
    blocks = [json.loads(line) for line in encoded.splitlines()]
    require(len(blocks) == len(expected), f"{label}: expected {len(expected)} blocks, got {len(blocks)}")
    for index, (block, rows) in enumerate(zip(blocks, expected)):
        require(block["schema"] == [list(field) for field in FIELDS],
                f"{label}: schema mismatch in block {index}: {block['schema']}")
        if block["rows"] != rows:
            for row, (actual, wanted) in enumerate(zip(block["rows"], rows)):
                for col, (a, b) in enumerate(zip(actual, wanted)):
                    if a != b:
                        raise RuntimeError(f"{label}: block {index} row {row} column {FIELDS[col]} "
                                           f"got {a!r}, expected {b!r}")
            raise RuntimeError(f"{label}: row shape mismatch in block {index}")


def check_oracle(clickhouse):
    print(local(clickhouse).decode().strip(), flush=True)
    parts = []
    for start, count in ((0, 3), (3, 2)):
        sql = query(start, count)
        binary = expected_binary(start, count)
        compare_bytes(local(clickhouse, sql + " FORMAT RowBinary"), binary, f"SQL rows {start}")
        part = local(clickhouse, sql + " FORMAT Native")
        require(part, f"empty Native output for rows {start}")
        compare_bytes(native_decode(clickhouse, part), binary, f"Native oracle rows {start}")
        parts.append(part)
    return parts


def header(name, kind):
    return varuint(len(name)) + name.encode("ascii") + varuint(len(kind)) + kind.encode("ascii")


def single_column(kind, rows, payload):
    return b"\x01" + varuint(rows) + header("v", kind) + payload


def check_probe(clickhouse, executable, parts):
    # A zero-row block has headers and no payload. Construct this one without
    # using the Crystal writer, and check the independently produced header too.
    empty_header = varuint(len(FIELDS)) + b"\x00" + b"".join(header(*field) for field in FIELDS)
    compare_bytes(run([executable, "write-empty"]), empty_header, "Crystal empty block")
    source = parts[0] + empty_header + parts[1]
    rows = [expected_rows(0, 3), [], expected_rows(3, 2)]
    for limit in (1, 3, 17):
        check_blocks(run([executable, "read", str(limit)], source), rows,
                     f"ClickHouse -> Crystal, read limit {limit}")
    # These blocks come from independent Crystal literals, never from the
    # ClickHouse-produced Native input or from Crystal's reader.
    written = run([executable, "write"])
    compare_bytes(native_decode(clickhouse, written), expected_binary(0, 5), "Crystal -> ClickHouse")

    malformed = [
        ("truncated payload", parts[0][:-1]),
        ("invalid Bool", single_column("Bool", 1, b"\x02")),
        ("invalid nullable flag", single_column("Nullable(String)", 1, b"\x02\x00")),
        ("decreasing offsets", single_column("Array(UInt64)", 2, struct.pack("<QQ", 2, 1))),
        ("excessive elements", single_column("Array(String)", 1, struct.pack("<Q", (1 << 64) - 1))),
        ("excessive string length", single_column("String", 1, varuint(1 << 30))),
        ("truncated map value", single_column("Map(String, String)", 1, struct.pack("<Q", 1) + b"\x01a\x03x")),
        ("truncated UInt128", single_column("UInt128", 1, bytes(15))),
    ]
    for label, data in malformed:
        run([executable, "reject"], data)
    print(f"{len(FIELDS)} columns, 5 rows, both directions, short reads, empty block and "
          f"{len(malformed)} malformed blocks passed", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", action="append",
                        help="ClickHouse binary (repeatable, defaults to the two pinned versions)")
    parser.add_argument("--oracle-only", action="store_true",
                        help="check the SQL and RowBinary oracle without compiling Crystal")
    args = parser.parse_args()
    clickhouses = [str(Path(p).expanduser()) for p in (args.clickhouse or DEFAULT_CLICKHOUSE)]
    with tempfile.TemporaryDirectory(prefix="crystal-native-types-") as scratch:
        executable = str(Path(scratch) / "native-types-probe")
        if not args.oracle_only:
            env = {**os.environ, "CRYSTAL_CACHE_DIR": str(Path(scratch) / "crystal-cache")}
            run(["crystal", "build", str(PROBE), "--no-debug", "-o", executable],
                timeout=180, env=env)
        for clickhouse in clickhouses:
            parts = check_oracle(clickhouse)
            if not args.oracle_only:
                check_probe(clickhouse, executable, parts)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.TimeoutExpired, ValueError) as error:
        raise SystemExit(f"Native type interoperability check failed: {error}") from error
