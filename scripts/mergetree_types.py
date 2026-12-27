#!/usr/bin/env python3
"""Generate disposable native parts and compare CrystalClick with ClickHouse dbms."""
import argparse
from dataclasses import asdict
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile

from compact_nested_read_rows import SOURCE_REVISIONS, check_native_revision, digest, require
from mergetree_types_cases import CASES

LAYOUTS = ("wide", "compact")
HOSTS = {("Darwin", "arm64"): "macos-arm64", ("Linux", "x86_64"): "linux-x86_64"}
REGISTRY = {case.key: case for case in CASES}


def fingerprint(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def manifest(part):
    return {str(p.relative_to(part)): digest(p) for p in sorted(part.rglob("*")) if p.is_file()}


def check_counts(rows, granularity):
    require(1 <= granularity <= rows and rows % granularity == 0, "use whole positive marks")


def sql(case, layout, rows, granularity):
    check_counts(rows, granularity)
    require(layout in LAYOUTS, "unexpected part layout")
    threshold = 0 if layout == "wide" else rows + 1
    size = 0 if layout == "wide" else 1 << 40
    return f"""
    CREATE TABLE fixture (pk UInt64, v {case.sql_type} CODEC(LZ4))
    ENGINE=MergeTree ORDER BY pk
    SETTINGS index_granularity={granularity}, index_granularity_bytes=1073741824,
      min_rows_for_wide_part={threshold}, min_bytes_for_wide_part={size},
      min_level_for_wide_part=0, max_file_name_length=0, replace_long_file_name_to_hash=1,
      compress_marks=0, compress_primary_key=0,
      write_final_mark=1, write_marks_for_substreams_in_compact_parts=1,
      min_compress_block_size=0, max_compress_block_size=65536,
      ratio_of_defaults_for_sparse_serialization=1.0, default_compression_codec='LZ4',
      serialization_info_version='with_types',
      propagate_types_serialization_versions_to_nested_types=true,
      nullable_serialization_version='basic'{case.settings};
    INSERT INTO fixture SELECT number, {case.expression} FROM numbers({rows})
      SETTINGS max_threads=1, max_insert_threads=1, max_insert_block_size={rows};
    CHECK TABLE fixture;
    SELECT path, rows, marks, part_type FROM system.parts
      WHERE database=currentDatabase() AND table='fixture' AND active FORMAT TabSeparatedRaw;
    SELECT {case.projection} FROM fixture ORDER BY pk
      INTO OUTFILE 'oracle.rowbinary' FORMAT RowBinary
      SETTINGS max_threads=1, checksum_on_read=1, use_uncompressed_cache=0, use_query_cache=0;
    """


def run_command(cmd, *, stdin=None, cwd=None, reject=None):
    proc = subprocess.run(cmd, input=stdin, capture_output=True, cwd=cwd, timeout=180)
    error = proc.stderr.decode(errors="replace").strip()
    if reject:
        require(proc.returncode > 0 and reject.lower() in error.lower() and
                proc.stdout.strip() in (b"", b"READY"), f"did not reject {reject}: {error[:300]}")
        return
    if proc.returncode:
        raise ValueError(f"{Path(cmd[0]).name} exited {proc.returncode}: {error[:500]}")
    return proc.stdout.decode()


def prepare_one(clickhouse, root, case, layout, rows, granularity):
    root.mkdir(parents=True, exist_ok=False)
    store = root / "db"
    command = [clickhouse, "local", "--path", store, "--multiquery", "--flatten_nested=0",
               "--allow_suspicious_low_cardinality_types=1", "--query", sql(case, layout, rows, granularity)]
    output = run_command(command, cwd=root).splitlines()
    require(len(output) == 2 and output[0].split("\t")[:2] == ["all_1_1_0", "1"],
            f"CHECK TABLE or single-part assertion failed: {output[:2]}")
    path, count, marks, kind = output[1].split("\t")
    part = Path(path).resolve(strict=True)
    require(part.name == "all_1_1_0" and part.parents[2] == store / "store", "unexpected part path")
    require((int(count), int(marks), kind.lower()) == (rows, rows // granularity + 1, layout),
            f"wrong part shape: {count}, {marks}, {kind}")
    columns = (part / "columns.txt").read_text().splitlines()
    require(len(columns) == 4 and columns[2] == "`pk` UInt64" and columns[3].startswith("`v` "),
            f"unexpected column roster: {columns[2:]}")
    oracle = root / "oracle.rowbinary"
    require(oracle.stat().st_size > 0, "empty oracle")
    return dict(part=str(part.relative_to(root)), sql_type=columns[3][4:], layout=layout, key=case.key,
                files=manifest(part), oracle=digest(oracle), bytes=oracle.stat().st_size,
                definition=fingerprint(asdict(case)))


def selected(value, names):
    keys = value.split(",") if value else list(names)
    require(len(keys) == len(set(keys)) and all(k in names for k in keys), "unknown or duplicate selection")
    return keys


def prepare(args):
    clickhouse = args.clickhouse.resolve(strict=True)
    out = args.fixtures.resolve()
    check_counts(args.rows, args.granularity)
    keys = selected(args.cases, REGISTRY)
    layouts = selected(args.layouts, LAYOUTS)
    version = run_command([clickhouse, "local", "--query", "SELECT version()"]).strip()
    require(version == args.generator_version, f"unexpected fixture generator {version}")
    out.mkdir(parents=True, exist_ok=False)
    results = dict(generator=version, generator_sha256=digest(clickhouse), rows=args.rows,
                   granularity=args.granularity, cases=keys, layouts=layouts, fixtures=[], failures=[])
    for key in keys:
        for layout in layouts:
            try:
                result = prepare_one(clickhouse, out / layout / key, REGISTRY[key], layout,
                                     args.rows, args.granularity)
                results["fixtures"].append(result)
                print("prepared", layout, key, result["bytes"], flush=True)
            except (ValueError, OSError, subprocess.TimeoutExpired) as exc:
                results["failures"].append(dict(layout=layout, key=key, error=str(exc)))
                print("FAILED", layout, key, str(exc)[:250], file=sys.stderr, flush=True)
    (out / "manifest.json").write_text(json.dumps(results, indent=2) + "\n")
    if results["failures"]:
        raise SystemExit("incomplete fixture set, see manifest.json")


def host():
    key = platform.system(), platform.machine()
    require(key in HOSTS, f"unsupported OS or architecture: {key}")
    if key[0] == "Darwin":
        # Reject Rosetta even if this check is called through a launcher.
        result = subprocess.run(["sysctl", "-in", "sysctl.proc_translated"], capture_output=True)
        require(result.stdout.strip() != b"1", "translated process")
        cpu = run_command(["sysctl", "-n", "machdep.cpu.brand_string"]).strip()
    else:
        cpu = next(line.split(":", 1)[1].strip() for line in Path("/proc/cpuinfo").read_text().splitlines()
                   if line.startswith("model name"))
    return dict(platform=HOSTS[key], cpu=cpu, os=platform.platform(), python=platform.python_version())


def check_binary(path, expected):
    # A native Python launcher can still execute a translated x86 binary on Darwin.
    with path.open("rb") as f:
        head = f.read(20)
    if expected == "macos-arm64":
        good = head[:8] == bytes.fromhex("cffaedfe0c000001")
    else:
        good = head[:6] == b"\x7fELF\x02\x01" and head[18:20] == b"\x3e\x00"
    require(good, f"{path.name} is not a native {expected} executable")


def numeric(record, positive, nonnegative=()):
    for k in (*positive, *nonnegative):
        require(type(record[k]) is int and record[k] >= (1 if k in positive else 0), f"invalid {k}")


def crystal(args, meta, part, oracle, rows, granularity, reject=None):
    cmd = [args.crystal, part, "v", oracle, str(rows), str(0 if reject else args.warmups),
           str(1 if reject else args.samples), meta["key"]]
    result = run_command(cmd, reject=reject)
    if reject:
        return
    answer = json.loads(result)
    require(answer["rows"] == rows and answer["bytes"] == meta["bytes"]
            and answer["type_id"] == meta["key"] and answer["sql_type"] == meta["sql_type"]
            and len(answer["samples"]) == args.samples,
            f"Crystal scan contract mismatch: {answer.get('sql_type')!r}, expected {meta['sql_type']!r}")
    for sample in answer["samples"]:
        numeric(sample, ("open_ns", "scan_ns", "read_ns", "write_ns"), ("allocated_bytes", "gc_cycles"))
        require(sample["scan_ns"] == sample["read_ns"] + sample["write_ns"], "inconsistent Crystal intervals")
    return answer["reader"], answer["samples"]


def native(args, meta, part, oracle, rows, granularity, reject=None):
    marks = list(range(rows // granularity))
    with tempfile.TemporaryDirectory(dir=args.work) as tmp:
        cmd = [args.cpp, "--part", part, "--layout", meta["layout"], "--schema", "matrix",
               "--type", meta["sql_type"], "--marks", ",".join(map(str, marks)), "--mark-rows",
               str(granularity), "--workers", "1", "--oracle", oracle, "--work-dir", tmp]
        count = 1 if reject else args.samples + args.warmups
        answer = run_command(cmd, stdin=b"scan\n" * count + b"quit\n", reject=reject)
        if reject:
            return
        lines = answer.splitlines()
        require(len(lines) == count + 1 and lines[0] == "READY", "incomplete native scans")
        require((Path(tmp) / "rowbinary.bin").read_bytes() == oracle.read_bytes(), "native export mismatch")
        samples = []
        for line in lines[1:]:
            row = json.loads(line)
            check_native_revision(row, args.source)
            require(row["effective_workers"] == 1 and row["worker_marks"] == [marks] and row["rows"] == rows
                    and row["checksum_on_read_policy"] == "enabled" and row["rowbinary_bytes"] == meta["bytes"]
                    and "profile" not in row and "native_read_requested_bytes" not in row,
                    "native scan contract mismatch")
            numeric(row, ("prepare_ns", "read_ns", "write_ns"))
            samples.append({k: row[k] for k in ("prepare_ns", "read_ns", "write_ns")})
    return "readRows", samples[args.warmups:]


def controls(args, meta, part, oracle, rows, granularity, reader):
    with tempfile.TemporaryDirectory(dir=args.work) as tmp:
        damaged = Path(tmp) / part.relative_to(part.parents[3])
        shutil.copytree(part, damaged)
        # Flip checksum bytes only. Hashed Wide names can include pk, which is never selected.
        streams = [damaged / "data.bin"] if meta["layout"] == "compact" else [
            p for p in damaged.glob("*.bin") if p.name != "pk.bin" and p.stat().st_size]
        require(streams, "no selected data stream")
        for stream in streams:
            with stream.open("r+b") as out:
                pos = 0
                while pos < stream.stat().st_size:
                    out.seek(pos)
                    header = out.read(25)
                    size = int.from_bytes(header[17:21], "little")
                    require(len(header) == 25 and size >= 9 and pos + size + 16 <= stream.stat().st_size,
                            "invalid source frame")
                    out.seek(pos)
                    out.write(bytes([header[0] ^ 1]))
                    pos += 16 + size
        reader(args, meta, damaged, oracle, rows, granularity, "checksum mismatch")
        wrong = Path(tmp) / "wrong.rowbinary"
        wire = bytearray(oracle.read_bytes())
        wire[-1] ^= 1
        wrong.write_bytes(wire)
        reader(args, meta, part, wrong, rows, granularity, "RowBinary differs")


def checked_inputs(base, item):
    root = base / item["layout"] / item["key"]
    part = (root / item["part"]).resolve(strict=True)
    oracle = (root / "oracle.rowbinary").resolve(strict=True)
    require(part.parents[2] == root / "db/store" and part.name == "all_1_1_0", "unexpected part location")
    require(oracle.parent == root and digest(oracle) == item["oracle"]
            and oracle.stat().st_size == item["bytes"], "oracle mismatch")
    require(manifest(part) == item["files"], "part manifest mismatch")
    require(item["definition"] == fingerprint(asdict(REGISTRY[item["key"]])), "case definition drift")
    return part, oracle


def benchmark_fingerprint():
    root = Path(__file__).resolve().parents[1]
    paths = [*sorted((root / "src").rglob("*.cr")), *sorted((root / "benchmarks").glob("mergetree_types*.cr")),
             root / "benchmarks/clickhouse_read_rows/read_rows.cpp",
             root / "benchmarks/clickhouse_read_rows/CMakeLists.txt",
             root / "scripts/mergetree_types_cases.py", Path(__file__).resolve()]
    return fingerprint({str(p.relative_to(root)): digest(p) for p in paths})


def measure(args, meta, base, rows, granularity, index):
    part, oracle = checked_inputs(base, meta)
    call = args, meta, part, oracle, rows, granularity
    row = {k: meta[k] for k in ("sql_type", "key", "layout", "oracle", "bytes", "definition")}
    row.update(files_sha256=fingerprint(meta["files"]), native=[], crystal=[], order=[])
    for pair in range(args.pairs):
        order = (crystal, native) if (index + pair) % 2 == 0 else (native, crystal)
        row["order"].append(order[0].__name__)
        for reader in order:
            name, samples = reader(*call)
            if reader is crystal:
                require(row.setdefault("reader", name) == name, "reader changed between pairs")
            row[reader.__name__].extend(samples)
    for reader in (native, crystal):
        controls(*call, reader)
    checked_inputs(base, meta)
    row["controls"] = ["native.checksum", "native.oracle", "crystal.checksum", "crystal.oracle"]
    return row


def run(args):
    machine = host()
    require(machine["platform"] == args.expect_host, "wrong benchmark host")
    require(1 <= args.pairs <= 100 and 1 <= args.samples <= 1000 and 0 <= args.warmups <= 1000,
            "invalid iteration counts")
    base = args.fixtures.resolve(strict=True)
    spec = json.loads((base / "manifest.json").read_text())
    require(not spec["failures"], "incomplete fixture set")
    rows, granularity = spec["rows"], spec["granularity"]
    check_counts(rows, granularity)
    fixtures = {(f["key"], f["layout"]): f for f in spec["fixtures"]}
    require(len(fixtures) == len(spec["fixtures"]) and
            set(fixtures) == {(k, layout) for k in spec["cases"] for layout in spec["layouts"]},
            "duplicate or missing fixture")
    keys = selected(args.cases, spec["cases"])
    layouts = selected(args.layouts, spec["layouts"])
    require(set(keys) <= REGISTRY.keys() and set(layouts) <= set(LAYOUTS), "unknown fixtures")
    args.cpp, args.crystal = args.cpp.resolve(strict=True), args.crystal.resolve(strict=True)
    for binary in (args.cpp, args.crystal):
        check_binary(binary, args.expect_host)
    args.work = args.work.resolve()
    args.work.mkdir(parents=True, exist_ok=False)
    report = dict(format=1, host=machine, source=args.source, revision=SOURCE_REVISIONS[args.source],
                  started=datetime.now(timezone.utc).isoformat(timespec="seconds"),
                  benchmark_sha256=benchmark_fingerprint(), cpp_sha256=digest(args.cpp),
                  crystal_sha256=digest(args.crystal), generator=spec["generator"],
                  generator_sha256=spec["generator_sha256"], rows=rows, granularity=granularity,
                  pairs=args.pairs, samples=args.samples, warmups=args.warmups,
                  cases=keys, layouts=layouts, results=[], failures=[])
    for index, (key, layout) in enumerate((k, v) for k in keys for v in layouts):
        try:
            row = measure(args, fixtures[key, layout], base, rows, granularity, index)
            report["results"].append(row)
            print("OK", key, layout, row["reader"], flush=True)
        except (OSError, ValueError, subprocess.TimeoutExpired, KeyError) as exc:
            print("FAIL", key, layout, str(exc)[:250], file=sys.stderr, flush=True)
            report["failures"].append(dict(key=key, layout=layout, error=str(exc)))
    report["finished"] = datetime.now(timezone.utc).isoformat(timespec="seconds")
    (args.work / "run.json").write_text(json.dumps(report, separators=(",", ":")) + "\n")
    if report["failures"]:
        raise SystemExit("incomplete measurement, see run.json")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    cmds = parser.add_subparsers(dest="action", required=True)
    gen = cmds.add_parser("prepare", help="create a new directory of tested native parts")
    gen.add_argument("--clickhouse", type=Path, required=True)
    gen.add_argument("--generator-version", default="26.12.3.7")
    gen.add_argument("--rows", type=int, default=8192)
    gen.add_argument("--granularity", type=int, default=2048)
    bench = cmds.add_parser("run", help="compare the selected fixtures, verify both negative controls")
    bench.add_argument("--work", type=Path, required=True, help="new output directory")
    bench.add_argument("--cpp", type=Path, required=True, help="uninstrumented clickhouse-read-rows")
    bench.add_argument("--crystal", type=Path, required=True, help="release build of mergetree_types.cr")
    bench.add_argument("--source", choices=SOURCE_REVISIONS, required=True)
    bench.add_argument("--expect-host", choices=HOSTS.values(), required=True)
    bench.add_argument("--samples", type=int, default=10, help="recorded scans per process")
    bench.add_argument("--warmups", type=int, default=3, help="untimed samples per process")
    bench.add_argument("--pairs", type=int, default=2, help="fresh process pairs, alternating first reader")
    for sub in (gen, bench):
        sub.add_argument("--fixtures", type=Path, required=True)
        sub.add_argument("--cases", help="comma-separated registry keys, default all")
        sub.add_argument("--layouts", help="wide,compact or one of them")
    args = parser.parse_args()
    (prepare if args.action == "prepare" else run)(args)


if __name__ == "__main__":
    main()
