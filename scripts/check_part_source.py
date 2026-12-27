#!/usr/bin/env python3
"""Compare the storage adapter with independently attached stock ClickHouse parts.

Requires Crystal and a qualified ClickHouse local executable. All files written
by this check, including the compiled probe and attached copies, are temporary.
"""

import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
VERSIONS = {
    "ClickHouse local version 26.7.1.1315 (official build).",
    "ClickHouse local version 26.9.22.1 (official build).",
    "ClickHouse local version 26.9.59.12 (official build).",
    "ClickHouse local version 26.11.1.2919 (official build).",
    "ClickHouse local version 26.11.32.9 (official build).",
    "ClickHouse local version 27.1.1.2331 (official build).",
    "ClickHouse local version 27.1.1.2336 (official build).",
    "ClickHouse local version 27.1.1.2343 (official build).",
}
ARRAY_SCHEMA = ", ".join(
    ["pk UInt64"]
    + [f"arr_{name} Array({typ})" for name, typ in (
        ("u8", "UInt8"), ("u16", "UInt16"), ("u32", "UInt32"), ("u64", "UInt64"),
        ("i8", "Int8"), ("i16", "Int16"), ("i32", "Int32"), ("i64", "Int64"),
        ("f32", "Float32"), ("f64", "Float64"),
    )]
)
CASES = (
    (
        "nullable-string", "wide_nullable_string", "seq UInt64, payload Nullable(String)", "seq",
        "SELECT seq, if(isNull(payload), 'NULL', concat('LEN:', toString(length(payload)))), "
        "if(isNull(payload), 'NULL', concat('HEX:', hex(payload))) FROM default.nullable_string "
        "ORDER BY seq FORMAT TSVRaw",
    ),
    (
        "array-uint64", "wide_array_numeric", ARRAY_SCHEMA, "pk",
        "SELECT pk, arr_u64 FROM default.array_uint64 ORDER BY pk FORMAT TSVRaw",
    ),
)


def run(args: list[str]) -> bytes:
    return subprocess.run(args, check=True, stdout=subprocess.PIPE).stdout


def check_build(binary: str, tmp: Path, probe: Path) -> None:
    version = run([binary, "local", "--version"]).decode().strip()
    if version not in VERSIONS:
        raise SystemExit(f"unqualified ClickHouse build: {version}")
    tmp.mkdir()
    store = tmp / "store"

    def query(sql: str) -> bytes:
        return run([binary, "local", "--path", str(store), "--query", sql])

    for mode, fixture, schema, key, select in CASES:
        table = mode.replace("-", "_")
        query(
            f"CREATE TABLE default.{table} ({schema}) ENGINE = MergeTree ORDER BY {key} "
            "SETTINGS index_granularity=2, index_granularity_bytes=10485760, "
            "enable_mixed_granularity_parts=1, min_rows_for_wide_part=0, "
            "min_bytes_for_wide_part=0, compress_marks=0, min_compress_block_size=0, "
            "max_compress_block_size=4096, default_compression_codec='LZ4'"
        )
        raw = query(
            f"SELECT data_paths[1] FROM system.tables WHERE database='default' AND name='{table}' FORMAT TSVRaw"
        ).decode().strip()
        data_path = Path(raw).resolve()
        if not raw or not data_path.is_relative_to(tmp.resolve()):
            raise SystemExit("ClickHouse table path escaped temporary store")
        detached = data_path / "detached"
        detached.mkdir(exist_ok=True)
        part = ROOT / "test/fixtures/public" / fixture / "part"
        shutil.copytree(part, detached / "all_1_1_0")
        query(f"ALTER TABLE default.{table} ATTACH PART 'all_1_1_0'")
        check = query(f"CHECK TABLE default.{table} FORMAT TabSeparated").decode().strip()
        if check != "all_1_1_0\t1":
            raise SystemExit(f"stock CHECK TABLE failed for {table}: {check!r}")
        expected = query(select)
        probe_part = tmp / mode / "all_1_1_0"
        shutil.copytree(part, probe_part)
        actual = run([str(probe), mode, str(probe_part)])
        if actual != expected or not expected:
            raise SystemExit(f"ordered readback differs for {fixture}:\nexpected {expected!r}\nactual {actual!r}")
        print(f"{version} · {fixture}: {len(actual.splitlines())} ordered rows match")

    for layout in ("Wide", "Compact"):
        name = "mixed_source" if layout == "Wide" else "compact_source"
        threshold = 0 if layout == "Wide" else 1_000_000
        query(
            f"CREATE TABLE default.{name} (pk UInt64, label String, maybe Nullable(UInt64), texts Array(String)) "
            "ENGINE = MergeTree ORDER BY pk SETTINGS index_granularity=2, "
            f"min_rows_for_wide_part={threshold}, min_bytes_for_wide_part={threshold}, "
            "compress_marks=0, compress_primary_key=0, write_marks_for_substreams_in_compact_parts=0, "
            "min_compress_block_size=0, max_compress_block_size=4096, default_compression_codec='LZ4'"
        )
        query(
            f"INSERT INTO default.{name} VALUES (1, '', NULL, []), "
            "(2, unhex('6100FF'), 0, ['', 'z']), (3, 'hello', 18446744073709551615, [unhex('FF00')]), "
            "(4, 'tail', NULL, ['', '']), (5, '', 7, [])"
        )
        raw = query(
            f"SELECT path FROM system.parts WHERE database='default' AND table='{name}' "
            f"AND active AND part_type='{layout}' FORMAT TSVRaw"
        ).decode().strip()
        part = Path(raw).resolve()
        if not raw or not part.is_relative_to(tmp.resolve()):
            raise SystemExit(f"unexpected {layout} part outside temporary store")
        expected = query(
            "SELECT pk, hex(label), if(isNull(maybe), 'NULL', toString(maybe)), "
            "arrayStringConcat(arrayMap(x -> concat('X', hex(x)), texts), ',') "
            f"FROM default.{name} ORDER BY pk FORMAT TSVRaw"
        )
        if layout == "Wide":
            offline_expected = expected
            actual = run([str(probe), "mixed", str(part)])
        else:
            # The existing Compact reader has no Array(String) carrier.
            # Select supported fields only and keep the negative control.
            refused = subprocess.run([str(probe), "mixed", str(part)], capture_output=True)
            if (refused.returncode == 0 or refused.stdout
                    or b"no established typed batch carrier" not in refused.stderr):
                raise SystemExit("unexpected Compact Array(String) admission")
            expected = b"".join(line.rsplit(b"\t", 1)[0] + b"\n" for line in expected.splitlines())
            actual = run([str(probe), "compact", str(part)])
        if actual != expected or len(actual.splitlines()) != 5:
            raise SystemExit(f"{layout} readback differs: expected {expected!r}, got {actual!r}")
        print(f"{version} · {layout} mixed columns: 5 rows match")
    # All ClickHouse local processes have exited before the offline scan.
    if run([str(probe), "offline", str(store)]) != offline_expected:
        raise SystemExit("offline catalog readback differs")
    print(f"{version} · quiescent Atomic catalog: 5 rows match")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", action="append", help="ClickHouse binary, repeat to test several builds")
    args = parser.parse_args()
    binaries = args.clickhouse or [os.environ.get("CLICKHOUSE_BIN") or shutil.which("clickhouse")]
    if not all(binaries):
        parser.error("provide --clickhouse or CLICKHOUSE_BIN")
    with tempfile.TemporaryDirectory(prefix="crystal-click-part-source-") as temp:
        tmp = Path(temp)
        probe = tmp / "probe"
        run(["crystal", "build", str(ROOT / "scripts/support/part_source_probe.cr"), "-o", str(probe)])
        for index, binary in enumerate(binaries):
            check_build(binary, tmp / str(index), probe)


if __name__ == "__main__":
    main()
