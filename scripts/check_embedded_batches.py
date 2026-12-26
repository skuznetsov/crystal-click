#!/usr/bin/env python3
"""Check embedded batch publications with an independently reading ClickHouse local."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def run(*args: str) -> str:
    result = subprocess.run(args, text=True, capture_output=True)
    if result.returncode:
        raise RuntimeError(f"{args[0]} failed ({result.returncode}): {result.stderr}")
    return result.stdout


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", action="append", help="Executable path, repeatable")
    args = parser.parse_args()
    binaries = args.clickhouse or [os.environ.get("CLICKHOUSE_BIN") or shutil.which("clickhouse")]
    if not all(binaries):
        parser.error("Supply --clickhouse or set CLICKHOUSE_BIN")
    with tempfile.TemporaryDirectory(prefix="crystal-click-embedded-oracle-") as tmp:
        root = Path(tmp).resolve()
        probe = str(root / "probe")
        run("crystal", "build", str(ROOT / "scripts/support/embedded_batches_probe.cr"), "-o", probe)
        run(probe, str(root))
        for i, clickhouse in enumerate(binaries):
            store = root / f"store-{i}"
            print(run(clickhouse, "local", "--version").strip())
            check(clickhouse, root, store)


def check(clickhouse: str, tmp: Path, store: Path) -> None:
    def query(sql: str) -> str:
        return run(clickhouse, "local", "--path", store, "--query", sql)

    profiles = [
        ("strings", "`pk` UInt64, `value` String",
         "pk, hex(value)", "0\t\n7\t610062\n18446744073709551615\tC3A9\n"),
        ("json", "`pk` UInt64, `record` JSON(f32 Float32, f64 Float64, i16 Int16, i32 Int32, i8 Int8, kind String, signed Int64, size UInt64, u16 UInt16, u32 UInt32, u8 UInt8)",
         "pk, hex(record.kind), record.signed, record.size, record.f32, record.f64, record.i16, record.i32, record.i8, record.u16, record.u32, record.u8",
         "1\t780079\t-9223372036854775808\t18446744073709551615\t1.25\t-2.5\t-32768\t-2147483648\t-128\t65535\t4294967295\t255\n2\t\t9\t0\t0\t0\t0\t0\t0\t0\t0\t0\n"),
    ]
    for name, columns, selection, expected in profiles:
        query(f"CREATE TABLE {name} ({columns}) ENGINE=MergeTree ORDER BY pk "
              "SETTINGS min_rows_for_wide_part=0, min_bytes_for_wide_part=0, "
              "index_granularity=2, index_granularity_bytes=0, compress_marks=0")
        data_path = query(
            f"SELECT data_paths[1] FROM system.tables WHERE database='default' AND name='{name}' FORMAT TSVRaw"
        ).strip()
        if not data_path or not Path(data_path).resolve().is_relative_to(store.resolve()):
            raise RuntimeError(f"Invalid data path for {name}")
        detached = Path(data_path) / "detached"
        detached.mkdir(exist_ok=True)
        shutil.copytree(tmp / name / "parts/all_1_1_0", detached / "all_1_1_0")
        query(f"ALTER TABLE {name} ATTACH PART 'all_1_1_0'")
        actual = query(f"SELECT {selection} FROM {name} ORDER BY pk FORMAT TSV")
        if actual != expected:
            raise RuntimeError(f"{name}: expected {expected!r}, got {actual!r}")
        check = query(f"CHECK TABLE {name} FORMAT TSVRaw").strip()
        if check != "all_1_1_0\t1":
            raise RuntimeError(f"{name}: CHECK TABLE failed: {check}")
        print(f"PASS {name}: ClickHouse readback and CHECK TABLE")


if __name__ == "__main__":
    main()
