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
REUSED_PROFILE_KEYS = {
    "mapping_ns", "mapping_calls", "storage_ns", "storage_calls", "lz4_ns", "lz4_calls",
    "disjoint_padded_calls", "lz4_bytes", "checksum_ns", "checksum_calls", "checksum_bytes",
    "direct_decode_calls", "direct_decode_bytes", "slice_copy_ns", "slice_copy_calls",
    "slice_copy_bytes", "offset_ns", "offset_calls", "offset_bytes", "null_ns",
    "null_calls", "null_bytes", "physical_ns", "physical_calls", "physical_bytes",
}


def validate_reused_profile(counters):
    require(isinstance(counters, dict) and REUSED_PROFILE_KEYS <= counters.keys()
            and all(type(v) is int and v >= 0 for v in counters.values()),
            "missing or invalid reusable mapping profile counters")


class ScanSamples(list):
    """Samples with separately reported per-process preparation measurements."""

    def __init__(self):
        super().__init__()
        self.preparation = {}


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def digest(path):
    sha = hashlib.sha256()
    with path.open("rb") as data:
        for chunk in iter(lambda: data.read(1024 * 1024), b""):
            sha.update(chunk)
    return sha.hexdigest()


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


def add_profile(sample, counters):
    require(isinstance(counters, dict) and counters, "missing stage profile")
    for key, value in counters.items():
        require(type(value) is int and value >= 0, f"invalid profile counter {key}")
        sample["profile_" + key] = value


def crystal(args, part, oracle, count, error=None):
    expected_mode = getattr(args, "crystal_mode", "immutable")
    lines = checked_run([args.crystal, part, "items", oracle, str(args.samples), expected_mode], error=error)
    if error:
        return
    for entry in ("release_build=true", "gc=default Boehm via GC.stats.total_bytes",
                  f"columnar_physical_mode={expected_mode}", "rows=8192", f"positive_marks={count}",
                  f"measured_samples={args.samples} warmup_samples={WARMUPS}"):
        require(entry in lines, f"unexpected Crystal probe metadata: {entry}")
    preparation = {}
    if expected_mode in ("reused", "reused-slab"):
        require("mapping_scope=one_prepared_mapping_per_process,fresh_scan_per_sample" in lines
                and "reader_open_scope=one_reader_per_process,columnar:true,descriptor_preparation_excluded" in lines,
                "missing reusable mapping scope")
        require(f"transport_budget_operations={args.samples + WARMUPS + 2}" in lines,
                "missing bounded transport budget")
        for key, parse in (("preparation_ms", float), ("preparation_gc_bytes", int),
                           ("first_scan_read_ms", float)):
            values = [line.split("=", 1)[1] for line in lines if line.startswith(key + "=")]
            require(len(values) == 1, f"missing or duplicate {key}")
            value = parse(values[0])
            require(math.isfinite(value) and value > 0, f"invalid {key}")
            preparation[key] = value
        first_bytes = [line.split("=", 1)[1] for line in lines if line.startswith("first_scan_read_gc_bytes=")]
        require(len(first_bytes) <= 1 and (not first_bytes or int(first_bytes[0]) >= 0),
                "invalid first scan allocation")
        require(first_bytes or not getattr(args, "require_first_scan_bytes", False),
                "missing first scan allocation")
        if first_bytes:
            preparation["first_scan_read_gc_bytes"] = int(first_bytes[0])
        prep_profiles = [json.loads(line[len("preparation_profile="):]) for line in lines
                         if line.startswith("preparation_profile=")]
        require(len(prep_profiles) == int(args.profile), "unexpected preparation profile count")
        if args.profile:
            prep = prep_profiles[0]
            validate_reused_profile(prep)
            require(prep["mapping_calls"] == 1 and prep["mapping_ns"] > 0
                    and prep["lz4_calls"] == prep["checksum_calls"] == prep["physical_calls"]
                    == prep["storage_calls"] == 0 and prep["checksum_bytes"] == 0,
                    "invalid mapping preparation profile")
            preparation["profile"] = prep
    samples = ScanSamples()
    samples.preparation = preparation
    for record in csv.reader(lines):
        if not record or not record[0].isdigit():
            continue
        index, mode, read, write, total, rb, wb, tb, size = record
        require(int(index) == len(samples) and record[1] == expected_mode and int(size) == oracle.stat().st_size,
                "invalid Crystal sample order or length")
        require(math.isclose(float(read) + float(write), float(total)), "inconsistent Crystal timer")
        samples.append(dict(read_ms=float(read), write_ms=float(write), total_ms=float(total),
                            read_bytes=int(rb), write_bytes=int(wb), total_bytes=int(tb)))
    require(len(samples) == args.samples, "incomplete Crystal series")
    profiles = [json.loads(line[len("profile="):]) for line in lines if line.startswith("profile=")]
    require(len(profiles) == (args.samples if args.profile else 0), "unexpected Crystal profile count")
    if expected_mode in ("reused", "reused-slab"):
        warm = [json.loads(line[len("scan_profile="):]) for line in lines if line.startswith("scan_profile=")]
        require(len(warm) == (WARMUPS if args.profile else 0), "unexpected warmup profile count")
        if args.profile:
            for counters in warm + profiles:
                validate_reused_profile(counters)
                require(counters["mapping_calls"] == counters["mapping_ns"] == 0,
                        "reused scan remapped data")
                require(counters["checksum_calls"] == counters["lz4_calls"] == counters["physical_calls"]
                        == counters["storage_calls"] == counters["direct_decode_calls"] == count
                        and counters["checksum_bytes"] > 0 and counters["lz4_bytes"] > 0,
                        "reused scan has incomplete checksum, decode or storage work")
    for sample, counters in zip(samples, profiles):
        add_profile(sample, counters)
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
            require(("profile" in row) == args.profile, "unexpected native profile mode")
            if args.profile:
                add_profile(sample, row["profile"])
            samples.append(sample)
        return samples[WARMUPS:]


def controls(args, part, oracle, count, runners=(crystal, native)):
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
        for runner in runners:
            runner(args, bad, oracle, count, error="checksum mismatch")
            runner(args, part, wrong, count, error="rowbinary differs" if runner is native else "rowbinary output differs")


def validate_profiles(series, layout, marks, require_disjoint_padded=False, reuse_mapping=False,
                      baseline_reuse_mapping=False):
    # The pinned LZ4 layout alternates pk and items frames. Only the latter
    # should be decoded. Derive physical extents independently of the probes.
    elements = sum(i % 5 + 8 if layout == "dense64" else i % 6 for i in range(8192))
    payload = elements * 9
    items = 8192 * 8 + payload
    for arm in ("profile_crystal", "profile_cpp", "profile_baseline"):
        if arm == "profile_baseline" and arm not in series:
            continue
        for row in series[arm]:
            p = {k[8:]: v for k, v in row.items() if k.startswith("profile_")}
            require(p["lz4_calls"] == p["checksum_calls"] == marks and p["lz4_bytes"] == items,
                    f"{arm}: unexpected decoded frames or physical bytes")
            require(p["lz4_ns"] > 0 and p["checksum_ns"] > 0, f"{arm}: missing codec or hash timer")
            if require_disjoint_padded and arm == "profile_crystal":
                require(p.get("disjoint_padded_calls") == marks,
                        f"{arm}: expected every selected frame to use disjoint padded decoding")
            if arm != "profile_cpp":
                # Earlier Crystal baselines predate these two intervals.
                if any(k in p for k in ("mapping_ns", "mapping_calls", "storage_ns", "storage_calls")):
                    reused = ((reuse_mapping and arm == "profile_crystal")
                              or (baseline_reuse_mapping and arm == "profile_baseline"))
                    expected_mappings = 0 if reused else 1
                    require(p.get("mapping_calls") == expected_mappings and p.get("storage_calls") == marks
                            and "mapping_ns" in p and "storage_ns" in p,
                            f"{arm}: unexpected mapping or output allocation count")
                require(p["offset_bytes"] == 2 * 8192 * 8 and p["null_bytes"] == elements
                        and p["physical_bytes"] == items and p["physical_calls"] == marks
                        and p["direct_decode_bytes"] == items and p["direct_decode_calls"] == marks
                        and p["slice_copy_bytes"] == p["slice_copy_calls"] == 0,
                        "incomplete Crystal validation profile")
            else:
                require(p["payload_copy_bytes"] == payload and p["array_offsets_calls"] == marks
                        and p["tuple_validate_calls"] == marks and p["nullable_validate_calls"] == 2 * marks,
                        f"incomplete ClickHouse payload or nested profile: {p}")
            duration = sum(value for key, value in p.items() if key.endswith("_ns"))
            require(duration <= round(row["read_ms"] * 1e6), f"{arm}: stage time exceeds read time")
            row["unattributed_ns"] = round(row["read_ms"] * 1e6) - duration


def summarize(rows):
    result = {}
    require(all(row.keys() == rows[0].keys() for row in rows), "inconsistent sample keys")
    for key in rows[0]:
        values = sorted(row[key] for row in rows)
        require(all(math.isfinite(v) and v >= 0 for v in values), "invalid metric")
        result[key] = [statistics.median(values), values[math.ceil(len(values) * 0.95) - 1]]
    return result


def crystal_mode(reuse_mapping, slab):
    if slab:
        return "reused-slab"
    return "reused" if reuse_mapping else "immutable"


def baseline_options(args, profiled):
    baseline = argparse.Namespace(**vars(args))
    baseline.crystal = args.baseline_crystal
    baseline.crystal_mode = crystal_mode(args.baseline_reuse_mapping, args.baseline_slab)
    baseline_profile = argparse.Namespace(**vars(profiled))
    baseline_profile.crystal = args.baseline_profile_crystal
    baseline_profile.crystal_mode = baseline.crystal_mode
    return baseline, baseline_profile


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for field in ("crystal", "cpp", "fixtures", "scratch", "output"):
        parser.add_argument("--" + field, required=True, type=Path)
    parser.add_argument("--profile-crystal", type=Path)
    parser.add_argument("--profile-cpp", type=Path)
    parser.add_argument("--baseline-crystal", type=Path)
    parser.add_argument("--baseline-profile-crystal", type=Path)
    parser.add_argument("--reuse-mapping", action="store_true",
                        help="use one prepared immutable mapping for candidate Crystal scans")
    parser.add_argument("--baseline-reuse-mapping", action="store_true",
                        help="also reuse the baseline mapping across scans")
    parser.add_argument("--candidate-slab", action="store_true",
                        help="use the candidate's scoped reusable columnar scan")
    parser.add_argument("--baseline-slab", action="store_true",
                        help="use the same scoped scan on both Crystal builds")
    parser.add_argument("--require-disjoint-padded", action="store_true",
                        help="require the candidate profile to use padded decoding on every selected frame")
    parser.add_argument("--reverse-layouts", action="store_true")
    parser.add_argument("--skip-native-allocations", action="store_true",
                        help="omit the separate macOS malloc_logger replay")
    parser.add_argument("--pairs", type=int, default=20)
    parser.add_argument("--samples", type=int, default=20)
    args = parser.parse_args()
    require(20 <= args.samples <= 10000 and args.pairs >= 2 and args.pairs % 2 == 0,
            "use 20..10000 samples and an even number of process pairs")
    require(not args.require_disjoint_padded or args.profile_crystal,
            "padded decoding verification requires a profiled candidate")
    require(not args.reuse_mapping or (args.profile_crystal and args.profile_cpp),
            "mapping reuse requires profiled candidate and native arms")
    require(not args.baseline_reuse_mapping or (args.reuse_mapping and args.baseline_crystal
            and args.baseline_profile_crystal), "baseline mapping reuse requires paired reuse and baseline arms")
    require(not args.candidate_slab or (args.reuse_mapping and args.baseline_reuse_mapping),
            "candidate slab comparison requires reused mapping on both Crystal arms")
    require(not args.baseline_slab or args.candidate_slab,
            "baseline slab comparison requires a scoped candidate")
    require(not args.output.exists(), "output already exists")
    result = {"source_revision": SOURCE_REVISION, "crystal_sha256": digest(args.crystal), "cpp_sha256": digest(args.cpp),
              "pairs": args.pairs, "warmups": WARMUPS, "samples": args.samples, "layouts": {},
              "crystal_mode": crystal_mode(args.reuse_mapping, args.candidate_slab)}
    args.profile = False
    args.require_first_scan_bytes = args.candidate_slab
    args.crystal_mode = result["crystal_mode"]
    arms = [("crystal", crystal, args), ("cpp", native, args)]
    if args.profile_crystal or args.profile_cpp:
        require(args.profile_crystal and args.profile_cpp,
                "provide both profile binaries")
        profiled = argparse.Namespace(**vars(args))
        profiled.profile = True
        profiled.crystal, profiled.cpp = args.profile_crystal, args.profile_cpp
        arms.extend([("profile_crystal", crystal, profiled), ("profile_cpp", native, profiled)])
        result.update(profile_crystal_sha256=digest(profiled.crystal), profile_cpp_sha256=digest(profiled.cpp))
    if args.baseline_crystal or args.baseline_profile_crystal:
        require(args.baseline_crystal and args.baseline_profile_crystal and args.profile_crystal,
                "baseline comparison requires plain and profiled versions of both readers")
        baseline, baseline_profile = baseline_options(args, profiled)
        arms.extend([("baseline", crystal, baseline), ("profile_baseline", crystal, baseline_profile)])
        result.update(baseline_sha256=digest(baseline.crystal), profile_baseline_sha256=digest(baseline_profile.crystal))
        result["baseline_crystal_mode"] = baseline.crystal_mode
    # Each arm appears in every position and follows every other arm once per cycle.
    first = {2: (0, 1), 4: (0, 1, 3, 2), 6: (0, 1, 5, 2, 4, 3)}[len(arms)]
    orders = [[(i + shift) % len(arms) for i in first] for shift in range(len(arms))]
    require(args.pairs % len(arms) == 0, f"use a multiple of {len(arms)} rounds")
    result["orders"] = [[arms[i][0] for i in order] for order in orders]
    for name, count in (reversed(LAYOUTS.items()) if args.reverse_layouts else LAYOUTS.items()):
        part, oracle, hashes = layout_files(args.fixtures, name)
        controls(args, part, oracle, count)
        if args.profile_crystal:
            controls(profiled, part, oracle, count)
        if args.baseline_crystal:
            controls(baseline, part, oracle, count, (crystal,))
            controls(baseline_profile, part, oracle, count, (crystal,))
        series = {label: [] for label, _, _ in arms}
        preparations = {}
        for pair in range(args.pairs):
            for index in orders[pair % len(orders)]:
                label, runner, options = arms[index]
                samples = runner(options, part, oracle, count)
                series[label].extend(samples)
                if isinstance(samples, ScanSamples) and samples.preparation:
                    preparations.setdefault(label, []).append(samples.preparation)
        if not args.skip_native_allocations:
            series["cpp_allocations"] = []
            for _ in range(args.pairs):
                series["cpp_allocations"].extend(native(args, part, oracle, count, allocations=True))
        require(layout_files(args.fixtures, name) == (part, oracle, hashes), "fixture changed")
        if args.profile_crystal:
            validate_profiles(series, name, count, args.require_disjoint_padded, args.reuse_mapping,
                              args.baseline_reuse_mapping)
        stats = {label: summarize(samples) for label, samples in series.items()}
        print(name, json.dumps(stats), flush=True)
        result["layouts"][name] = dict(sha256=hashes, summary=stats, samples=series)
        if preparations:
            result["layouts"][name]["process_preparations"] = preparations
    with args.output.open("x") as output:
        json.dump(result, output, indent=2)
        output.write("\n")


if __name__ == "__main__":
    main()
