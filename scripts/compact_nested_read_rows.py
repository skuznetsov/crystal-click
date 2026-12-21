#!/usr/bin/env python3
"""Pair the immutable Crystal probe with a direct, single-reader Compact scan."""
import argparse
import csv
import hashlib
import json
import math
import shutil
import statistics
import subprocess
import tempfile
from pathlib import Path

LAYOUTS = {"marks4": 4, "marks64": 64, "dense64": 64}
WARMUPS = 6
# system.build_options VERSION_GITHASH from the official 26.12.4.8 binary.
SOURCE_REVISION = "4eee6cbf676da4861116da8b739389ae5e73c9a6"


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def layout_files(root, name):
    folder = (root / name).resolve()
    part = Path((folder / "part.path").read_text().strip()).resolve(strict=True)
    require(part.is_relative_to(folder) and part.parents[2].name == "store"
            and part.name == "all_1_1_0", "expected a generated local MergeTree fixture")
    oracle = folder / "oracle.rowbinary"
    files = [part / "data.bin", part / "data.mrk4", oracle]
    hashes = [digest(f) for f in files]
    require(hashes == [line.split()[0] for line in (folder / "sha256.txt").read_text().splitlines()],
            f"{name}: changed data, marks or oracle")
    return part, oracle, hashes


def checked_run(cmd, stdin="", error=None, expected_status=None):
    result = subprocess.run(cmd, input=stdin, capture_output=True, text=True, timeout=180)
    if error:
        require(result.returncode > 0 and (expected_status is None or result.returncode == expected_status)
                and error in result.stderr.lower(),
                f"expected {error!r}, got status {result.returncode}: {result.stderr[-1000:]}")
    elif result.returncode:
        raise RuntimeError(f"{cmd[0]} exited {result.returncode}: {result.stderr[-2000:]}")
    return result.stdout.splitlines()


def crystal(args, part, oracle, count, error=None):
    lines = checked_run([args.crystal, part, "items", oracle, str(args.samples), "immutable"], error=error)
    if error:
        return
    for entry in ("release_build=true", "gc=default Boehm via GC.stats.total_bytes",
                  "columnar_physical_mode=immutable", "rows=8192", f"positive_marks={count}",
                  f"measured_samples={args.samples} warmup_samples={WARMUPS}"):
        require(entry in lines, f"unexpected Crystal probe metadata: {entry}")
    samples = []
    for record in csv.reader(lines):
        if not record or not record[0].isdigit():
            continue
        index, mode, read, write, total, rb, wb, tb, size = record
        require(int(index) == len(samples) and mode == "immutable" and int(size) == oracle.stat().st_size,
                "invalid Crystal sample order or length")
        require(math.isclose(float(read) + float(write), float(total)), "inconsistent Crystal timer")
        samples.append(dict(read_ms=float(read), write_ms=float(write), total_ms=float(total),
                            read_bytes=int(rb), write_bytes=int(wb), total_bytes=int(tb)))
    require(len(samples) == args.samples, "incomplete Crystal series")
    return samples


def native(args, part, oracle, count, allocations=False, error=None):
    with tempfile.TemporaryDirectory(dir=args.scratch) as tmp:
        marks = list(range(count))
        cmd = [args.cpp, "--schema", "nested", "--part", part, "--layout", "compact",
               "--marks", ",".join(map(str, marks)), "--mark-rows", str(8192 // count),
               "--workers", "1", "--oracle", oracle, "--work-dir", tmp]
        if allocations:
            cmd.extend(["--native-read-allocations", "1"])
        scans = 1 if error else WARMUPS + args.samples
        lines = checked_run(cmd, "scan\n" * scans + "quit\n", error, 3 if error == "checksum mismatch" else 1)
        require(lines and lines[0] == "READY", "C++ did not admit the part")
        if error:
            require(len(lines) == 1, "C++ published a sample for an invalid input")
            return
        require(len(lines) == scans + 1, "incomplete C++ series")
        require((Path(tmp) / "rowbinary.bin").read_bytes() == oracle.read_bytes(),
                "C++ exported RowBinary differs from the oracle")
        samples = []
        for line in lines[1:]:
            row = json.loads(line)
            require(row["source_revision"] == SOURCE_REVISION and row["version"].startswith("26.12."),
                    "unexpected ClickHouse source revision")
            require(row["effective_workers"] == 1 and row["worker_marks"] == [marks]
                    and row["rows"] == 8192 and row["checksum_on_read_policy"] == "enabled"
                    and row["rowbinary_bytes"] == oracle.stat().st_size, "C++ scan contract mismatch")
            if allocations:
                sample = {f"{stage}_{label}": row[f"native_{stage}_{field}"]
                          for stage in ("read", "write", "total")
                          for label, field in (("bytes", "requested_bytes"), ("requests", "allocation_requests"))}
                require(sample["read_bytes"] > 0 and sample["total_bytes"] >= sample["read_bytes"]
                        + sample["write_bytes"] + row["rowbinary_bytes"], "missing native allocation data")
            else:
                require("native_read_requested_bytes" not in row, "allocation logger distorted timing")
                sample = dict(prepare_ms=row["prepare_ns"] / 1e6, read_ms=row["read_ns"] / 1e6, write_ms=row["write_ns"] / 1e6,
                              total_ms=(row["read_ns"] + row["write_ns"]) / 1e6)
            samples.append(sample)
        return samples[WARMUPS:]


def controls(args, part, oracle, count):
    # Flip only the checksum of the last frame (items, not the leading pk).
    with tempfile.TemporaryDirectory(dir=args.scratch) as tmp:
        bad = Path(tmp) / part.relative_to(part.parents[3])
        shutil.copytree(part, bad)
        data = bad / "data.bin"
        raw = bytearray(data.read_bytes())
        pos = 0
        while pos < len(raw):
            last = pos
            size = int.from_bytes(raw[pos + 17:pos + 21], "little")
            require(size >= 9 and pos + 16 + size <= len(raw), "invalid frame geometry")
            pos += 16 + size
        raw[last] ^= 1
        data.write_bytes(raw)
        wrong = Path(tmp) / "wrong.rowbinary"
        wire = bytearray(oracle.read_bytes())
        wire[-1] ^= 1
        wrong.write_bytes(wire)
        for runner in (crystal, native):
            runner(args, bad, oracle, count, error="checksum mismatch")
            runner(args, part, wrong, count, error="rowbinary differs" if runner is native else "rowbinary output differs")


def summarize(rows):
    result = {}
    for key in rows[0]:
        values = sorted(row[key] for row in rows)
        require(all(math.isfinite(v) and v >= 0 for v in values), "invalid metric")
        result[key] = [statistics.median(values), values[math.ceil(len(values) * 0.95) - 1]]
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for field in ("crystal", "cpp", "fixtures", "scratch", "output"):
        parser.add_argument("--" + field, required=True, type=Path)
    parser.add_argument("--pairs", type=int, default=20)
    parser.add_argument("--samples", type=int, default=20)
    args = parser.parse_args()
    require(20 <= args.samples <= 10000 and args.pairs >= 2 and args.pairs % 2 == 0,
            "use 20..10000 samples and an even number of process pairs")
    require(not args.output.exists(), "output already exists")
    result = {"source_revision": SOURCE_REVISION, "crystal_sha256": digest(args.crystal), "cpp_sha256": digest(args.cpp),
              "pairs": args.pairs, "warmups": WARMUPS, "samples": args.samples, "layouts": {}}
    for name, count in LAYOUTS.items():
        part, oracle, hashes = layout_files(args.fixtures, name)
        controls(args, part, oracle, count)
        series = {"crystal": [], "cpp": [], "cpp_allocations": []}
        for pair in range(args.pairs):
            arms = [("crystal", crystal), ("cpp", native)]
            for label, runner in (arms if pair % 2 == 0 else reversed(arms)):
                series[label].extend(runner(args, part, oracle, count))
        for _ in range(args.pairs):
            series["cpp_allocations"].extend(native(args, part, oracle, count, allocations=True))
        require(layout_files(args.fixtures, name) == (part, oracle, hashes), "fixture changed")
        stats = {label: summarize(samples) for label, samples in series.items()}
        print(name, json.dumps(stats), flush=True)
        result["layouts"][name] = dict(sha256=hashes, summary=stats, samples=series)
    with args.output.open("x") as output:
        json.dump(result, output, indent=2)
        output.write("\n")


if __name__ == "__main__":
    main()
