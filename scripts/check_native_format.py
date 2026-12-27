#!/usr/bin/env python3
"""Check standalone Native IO against ClickHouse local in both directions.

Requires Python 3, Crystal and an official ClickHouse binary. All builds and
ClickHouse local data paths are temporary. No server or storage build is used.
"""

import argparse
import io
import json
from pathlib import Path
import struct
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[1]
PROBE = ROOT / "scripts/support/native_format_probe.cr"
REFERENCE = (
    "SELECT [toUInt8(number), toUInt8(number + 1)] AS a, "
    "if(number = 0, CAST(NULL, 'Nullable(UInt8)'), "
    "CAST(7, 'Nullable(UInt8)')) AS n FROM numbers(2)"
)
REFERENCE_ROWS = [{"a": [0, 1], "n": None}, {"a": [1, 2], "n": 7}]
RAGGED_ROWS = [
    {"id": 0, "a": [0, 255], "n": None},
    {"id": 255, "a": [], "n": 7},
    {"id": 42, "a": [1, 2, 3], "n": 0},
    {"id": 7, "a": [255], "n": None},
    {"id": 128, "a": [], "n": 255},
]
SCHEMAS = {
    "reference": [("a", "Array(UInt8)"), ("n", "Nullable(UInt8)")],
    "ragged": [("id", "UInt8"), ("a", "Array(UInt8)"), ("n", "Nullable(UInt8)")],
}
STRUCTURES = {key: ", ".join(f"{name} {kind}" for name, kind in schema)
              for key, schema in SCHEMAS.items()}
BLOCK_ROWS = {"reference": [2], "ragged": [3, 2]}
EMPTY_HEADER_VERSIONS = {
    "ClickHouse local version 27.1.1.2331 (official build).",
    "ClickHouse local version 27.1.1.2336 (official build).",
    "ClickHouse local version 27.1.1.2343 (official build).",
}


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def run(command, data=b"", timeout=90):
    result = subprocess.run(command, input=data, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, timeout=timeout, cwd=ROOT)
    if result.returncode:
        error = result.stderr.decode("utf-8", "replace").strip()
        raise RuntimeError(f"{command[0]} exited {result.returncode}: {error}")
    return result.stdout


def local(clickhouse, sql=None, options=(), data=b""):
    # A distinct path per invocation prevents local state leaking between controls.
    with tempfile.TemporaryDirectory(prefix="clickhouse-native-") as path:
        command = [clickhouse, "local", "--path", path, *options]
        command += ["--query", sql] if sql is not None else ["--version"]
        return run(command, data)


def ragged_query(start, count):
    return (
        "SELECT toUInt8(arrayElement([0, 255, 42, 7, 128], number + 1)) AS id, "
        "multiIf(number = 0, [toUInt8(0), toUInt8(255)], "
        "number = 2, [toUInt8(1), toUInt8(2), toUInt8(3)], "
        "number = 3, [toUInt8(255)], CAST([], 'Array(UInt8)')) AS a, "
        "multiIf(number = 0 OR number = 3, CAST(NULL, 'Nullable(UInt8)'), "
        "number = 1, CAST(7, 'Nullable(UInt8)'), "
        "number = 2, CAST(0, 'Nullable(UInt8)'), CAST(255, 'Nullable(UInt8)')) AS n "
        f"FROM numbers({start}, {count}) SETTINGS max_threads=1"
    )


def json_rows(data):
    return [json.loads(line) for line in data.splitlines() if line]


def decode_with_clickhouse(clickhouse, fixture, data):
    options = ("--input-format", "Native", "--structure", STRUCTURES[fixture], "--file", "-")
    # Parallel SELECT can deliver the second block first, even on ClickHouse's
    # own Native output. Preserve the input sequence for this comparison.
    names = ", ".join(name for name, _ in SCHEMAS[fixture])
    sql = (f"SELECT {names} FROM table SETTINGS max_threads=1, "
           "input_format_parallel_parsing=0 FORMAT JSONEachRow")
    return json_rows(local(clickhouse, sql, options, data))


def expected_blocks(fixture, rows):
    if fixture == "empty":
        return []
    schema = [list(field) for field in SCHEMAS[fixture]]
    blocks = []
    start = 0
    for count in BLOCK_ROWS[fixture]:
        values = [[row[name] for name, _ in schema] for row in rows[start:start + count]]
        blocks.append({"schema": schema, "rows": values})
        start += count
    require(start == len(rows), f"{fixture}: inconsistent oracle row count")
    return blocks


def check_large_array(clickhouse, executable):
    # Cross two 8 KiB offset buffers, plus the 127-byte VarUInt boundary.
    name = "a" * 128
    query = (f"SELECT [toUInt8(number % 256)] AS {name} FROM numbers(2049) "
             "SETTINGS max_threads=1, max_block_size=4096 FORMAT Native")
    source = local(clickhouse, query)
    require(source[:5] == bytes([1, 129, 16, 128, 1]), "unexpected count or name length")
    copied = run([executable, "copy"], source)
    require(copied == source, "large array changed during Native transfer")
    options = ("--input-format", "Native", "--structure", f"{name} Array(UInt8)", "--file", "-")
    actual = local(clickhouse, f"SELECT {name} FROM table FORMAT RowBinary", options, copied)
    expected = b"".join(bytes([1, i % 256]) for i in range(2049))
    require(actual == expected, "large array RowBinary readback mismatch")


def check_headers(fixture, data):
    # Native input with an explicit structure can fill missing names with defaults.
    # Inspect the actual headers as well as asking ClickHouse to decode the values.
    stream = io.BytesIO(data)

    def take(size):
        require(size <= len(data), f"{fixture}: oversized field")
        value = stream.read(size)
        require(len(value) == size, f"{fixture}: truncated field")
        return value

    def varuint():
        value = 0
        for shift in range(0, 70, 7):
            byte = take(1)[0]
            require(shift < 63 or byte <= 1, f"{fixture}: VarUInt overflow")
            value |= (byte & 0x7f) << shift
            if byte < 0x80:
                return value
        raise RuntimeError(f"{fixture}: invalid VarUInt")

    def name():
        size = varuint()
        require(size <= 128, f"{fixture}: oversized header name")
        return take(size).decode("ascii")

    for rows in BLOCK_ROWS[fixture]:
        schema = SCHEMAS[fixture]
        require(varuint() == len(schema) and varuint() == rows, f"{fixture}: wrong block shape")
        for expected_name, expected_type in schema:
            require((name(), name()) == (expected_name, expected_type), f"{fixture}: wrong column header")
            if expected_type == "UInt8":
                take(rows)
            elif expected_type == "Array(UInt8)":
                offsets = struct.unpack("<" + "Q" * rows, take(8 * rows))
                require(all(a <= b for a, b in zip((0, *offsets), offsets)), f"{fixture}: decreasing offsets")
                take(offsets[-1])
            else:
                require(all(flag in (0, 1) for flag in take(rows)), f"{fixture}: invalid null map")
                take(rows)
    require(stream.read(1) == b"", f"{fixture}: trailing bytes")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", default="clickhouse", help="ClickHouse binary (default: clickhouse)")
    args = parser.parse_args()
    version = local(args.clickhouse).decode().strip()
    print(version, flush=True)

    with tempfile.TemporaryDirectory(prefix="crystal-native-probe-") as scratch:
        executable = str(Path(scratch) / "native-format-probe")
        run(["crystal", "build", str(PROBE), "--no-debug", "-o", executable], timeout=180)

        reference = local(args.clickhouse, REFERENCE + " FORMAT Native")
        require(len(reference) == 59 and reference[:2] == b"\x02\x02", "reference header changed")
        require(reference[17:33] == struct.pack("<QQ", 2, 4), "reference offsets changed")
        require(reference[33:37] == bytes([0, 1, 1, 2]), "reference array payload changed")
        require(reference[-4:] == bytes([1, 0, 7, 7]), "reference null map or payload changed")
        rowbinary = bytes.fromhex("020001010201020007")
        require(local(args.clickhouse, REFERENCE + " FORMAT RowBinary") == rowbinary,
                "reference RowBinary control changed")
        require(json_rows(local(args.clickhouse, REFERENCE + " FORMAT JSONEachRow")) == REFERENCE_ROWS,
                "reference SQL control changed")
        rb_options = ("--input-format", "Native", "--structure", STRUCTURES["reference"], "--file", "-")
        require(local(args.clickhouse, "SELECT a, n FROM table FORMAT RowBinary", rb_options, reference) == rowbinary,
                "reference Native-to-RowBinary control changed")

        # Generate blocks independently, making the stream boundary deterministic.
        parts = []
        for start, count, expected in ((0, 3, RAGGED_ROWS[:3]), (3, 2, RAGGED_ROWS[3:])):
            query = ragged_query(start, count)
            require(json_rows(local(args.clickhouse, query + " FORMAT JSONEachRow")) == expected,
                    f"ragged SQL control changed at row {start}")
            part = local(args.clickhouse, query + " FORMAT Native")
            require(part, "ragged block unexpectedly empty")
            parts.append(part)
        ragged = b"".join(parts)
        # Check the server-specific representation independently of clean EOF.
        # A real zero-row header establishes a schema. An unused writer does not.
        result = local(args.clickhouse, "SELECT toUInt8(number) AS id FROM numbers(0) FORMAT Native")
        if version in EMPTY_HEADER_VERSIONS:
            expected_header = b"\x01\x00\x02id\x05UInt8"
            require(result == expected_header, "empty SELECT lost or changed its Native header")
            for limit in (1, 3, 17):
                actual = json_rows(run([executable, "read", str(limit)], result))
                require(actual == [{"schema": [["id", "UInt8"]], "rows": []}],
                        "Crystal failed to preserve the empty SELECT schema")
            require(run([executable, "copy"], result) == expected_header,
                    "Crystal changed the standalone zero-row header")
            print("empty SELECT: exact zero-row id UInt8 header preserved", flush=True)
        else:
            require(result == b"", "empty standalone stream unexpectedly contains a block")

        for fixture, encoded, expected in (("reference", reference, REFERENCE_ROWS),
                                           ("ragged", ragged, RAGGED_ROWS),
                                           ("empty", b"", [])):
            blocks = expected_blocks(fixture, expected)
            for limit in (1, 3, 17):
                actual = json_rows(run([executable, "read", str(limit)], encoded))
                require(actual == blocks, f"{fixture}: wrong Crystal blocks at read limit {limit}: {actual}")
            written = run([executable, "write", fixture])
            if fixture == "empty":
                require(written == b"", "Crystal wrote a block for an empty stream")
                require(decode_with_clickhouse(args.clickhouse, "reference", written) == [],
                        "ClickHouse decoded rows from the empty stream")
            else:
                check_headers(fixture, encoded)
                check_headers(fixture, written)
                for producer, data in (("ClickHouse", encoded), ("Crystal", written)):
                    actual = decode_with_clickhouse(args.clickhouse, fixture, data)
                    require(actual == expected, f"{fixture}: wrong rows from {producer} blocks: {actual}")
            print(f"{fixture}: reciprocal Native IO and short reads passed", flush=True)

        check_large_array(args.clickhouse, executable)
        print("2049 rows: multi-byte counts, chunked array offsets and RowBinary readback passed", flush=True)

        # Exercise a Crystal-written zero-row block between two data blocks.
        header = run([executable, "write", "schema"])
        expected_header = bytes([3, 0]) + b"".join(
            bytes([len(s)]) + s.encode("ascii") for pair in SCHEMAS["ragged"] for s in pair)
        require(header == expected_header, "zero-row block header changed")
        mixed = parts[0] + header + parts[1]
        require(decode_with_clickhouse(args.clickhouse, "ragged", mixed) == RAGGED_ROWS,
                "ClickHouse lost rows around a zero-row schema block")
        require(run([executable, "copy"], mixed) == mixed, "Crystal lost the zero-row schema block")
        print("zero-row schema block between data blocks passed", flush=True)

        decreasing = bytearray(reference)
        decreasing[25:33] = struct.pack("<Q", 1)
        # Replace the row-count VarUInt with a value far beyond any reasonable budget.
        oversized = reference[:1] + b"\xff" * 8 + b"\x7f" + reference[2:]
        for name, invalid in (("decreasing offsets", bytes(decreasing)),
                              ("truncated payload", reference[:-1]),
                              ("oversized row count", oversized)):
            run([executable, "reject"], invalid)
            print(f"{name}: rejected before publication", flush=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.TimeoutExpired, ValueError) as error:
        raise SystemExit(f"Native interoperability check failed: {error}") from error
