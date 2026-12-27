#!/usr/bin/env python3
"""Attribute one matched Wide UInt64 scan across ownership and profile paths."""

import argparse
from collections import Counter
from datetime import datetime, timezone
from functools import partial
import gzip
import json
from itertools import permutations
from pathlib import Path
import re
import tempfile

import benchmark_wide_ownership as ownership
import benchmark_wide_rowbinary as wide
import mergetree_types as matrix
import report_wide_ownership as ownership_report
from build_wide_rowbinary import sources
from mergetree_types import digest, fingerprint, numeric, require
from report_mergetree_types import ROOT
import wide_phase_build

ARMS = ("plain_reuse", "profile_reuse", "plain_fresh", "profile_fresh",
        "lean_reuse", "lean_fresh", "crystal", "crystal_profile")
CPP_ARMS = ARMS[:6]
REUSE_ARMS = frozenset(("plain_reuse", "profile_reuse", "lean_reuse"))
PROFILE_ARMS = frozenset(("profile_reuse", "profile_fresh", "lean_reuse", "lean_fresh"))
CONTROLS = [f"{arm}.{check}" for arm in ARMS for check in ("checksum", "oracle")]
ROWS = GRANULARITY = 65536
WARMUPS, SAMPLES, ROUNDS = 12, 48, 16
STREAM_BYTES = 10314
CHECKSUM_BYTES = STREAM_BYTES - 8 * 16
FRAME_COUNT = 8
PHASE_KEYS = ("checksum", "lz4", "copy", "staging", "pread", "direct", "alloc", "free", "realloc",
              "new_alloc", "new_free", "reader", "prefix", "stream", "init", "data", "estimate", "pipeline")
PROFILE_STAT_KEYS = ("ns", "calls", "bytes")
SHA256 = re.compile(r"^[0-9a-f]{64}$")
PROBE = ownership.PROBE
ALLOC = ("alloc", "free", "realloc", "new_alloc", "new_free")


def order(index):
    """Return one row in a two-block, eight-treatment Williams design."""
    require(type(index) is int and index in range(ROUNDS), "round outside the balanced design")
    row = [(value + index % len(ARMS)) % len(ARMS) for value in (0, 1, 7, 2, 6, 3, 5, 4)]
    if index >= len(ARMS):
        row.reverse()
    return [ARMS[value] for value in row]


def check_williams_design():
    rows = [order(index) for index in range(ROUNDS)]
    require(all(all(position.count(arm) == 2 for arm in ARMS) for position in zip(*rows)),
            "Williams position balance failed")
    neighbors = [pair for row in rows for pair in zip(row, row[1:])]
    require(Counter(neighbors) == Counter({pair: 2 for pair in permutations(ARMS, 2)}),
            "Williams neighbor balance failed")


def input_reference(host, source):
    """Load the pinned prior ownership result for this host and source."""
    archive = ownership_report.ARCHIVE
    data = json.loads(gzip.decompress(archive.read_bytes()))
    matches = [pair for pair in data["runs"] if pair["direct"]["host"]["platform"] == host
               and pair["direct"]["source"] == source and pair["direct"]["rows"] == ROWS]
    require(len(matches) == 1, "need one pinned ownership run for the host and source")
    direct = matches[0]["direct"]
    cells = [cell for cell in direct["results"] if cell["key"] == "uint64" and cell["layout"] == "wide"]
    require(len(cells) == 1, "ownership archive lacks one Wide UInt64 cell")
    return direct, cells[0], digest(archive)


def frame_count(path):
    data = path.read_bytes()
    offset = count = 0
    while offset < len(data):
        require(offset + 25 <= len(data), "truncated Wide compressed frame")
        compressed = int.from_bytes(data[offset + 17:offset + 21], "little")
        require(data[offset+16] == 0x82 and int.from_bytes(data[offset+21:offset+25], "little") == 65536,
                "expected 64 KiB LZ4 frames")
        require(compressed >= 9 and offset + 16 + compressed <= len(data), "invalid Wide compressed frame")
        offset += 16 + compressed
        count += 1
    return count


def check_phase_object(phases, read_ns, output_bytes):
    require(isinstance(phases, dict) and set(phases) == set(PHASE_KEYS), "unexpected wide_phases keys")
    for key in PHASE_KEYS:
        item = phases[key]
        require(isinstance(item, dict) and set(item) == set(PROFILE_STAT_KEYS), f"invalid {key} profile shape")
        numeric(item, (), PROFILE_STAT_KEYS)
        require(item["calls"] or not (item["ns"] or item["bytes"]), f"work without calls in {key}")
    require(phases["checksum"]["calls"] == FRAME_COUNT and phases["checksum"]["bytes"] == CHECKSUM_BYTES,
            "checksum did not cover each compressed frame")
    require(phases["lz4"]["calls"] == FRAME_COUNT and phases["lz4"]["bytes"] == output_bytes,
            "LZ4 profile does not cover the output")
    require(phases["direct"]["ns"] == 0
            and phases["direct"]["bytes"] + phases["copy"]["bytes"] == output_bytes,
            "direct and copied output bytes do not match the decoded output")
    require(all(phases[key]["bytes"] == 0 for key in
                ("reader", "prefix", "stream", "init", "data", "estimate", "pipeline")),
            "reader interval counters must not report bytes")
    require(all(phases[k]["calls"] == 1 for k in ("reader", "estimate", "pipeline", "data"))
            and phases["pread"]["calls"] > 0, "missing read or stream setup")
    require(all(phases[k]["calls"] * 65536 == phases[k]["bytes"] for k in ("direct", "copy")),
            "expected whole output frames")
    require(sum(phases[key]["ns"] for key in PHASE_KEYS) <= read_ns,
            "exclusive phase timers exceed the C++ read interval")


def check_crystal_profile(sample):
    numeric(sample, ("checksum_ns", "lz4_ns"), ("checksum_calls", "lz4_calls", "transport_ns",
                                                 "io_lifecycle_ns", "mmap_calls", "munmap_calls"))
    require(sample["checksum_calls"] == FRAME_COUNT and sample["lz4_calls"] == FRAME_COUNT
            and sample["mmap_calls"] == 1 and sample["munmap_calls"] == 1,
            "Crystal profile did not observe one mapped scan and eight frames")


def check_native_row(row, source, arm, scan_index, output_bytes):
    matrix.check_native_revision(row, source)
    reuse, profiled = arm in REUSE_ARMS, arm in PROFILE_ARMS
    require(row["worker_marks"] == [[0]] and row["effective_workers"] == 1
            and row["rows"] == ROWS and row["rowbinary_bytes"] == output_bytes
            and row["checksum_on_read_policy"] == "enabled", "native scan contract mismatch")
    require(("matrix_reuse" in row) == reuse, "unexpected native column ownership witness")
    require("profile" not in row and "native_read_requested_bytes" not in row,
            "unexpected native profile field")
    require(("wide_phases" in row) == profiled, "wide_phases must appear only in profile executable output")
    wide.check_writer(row, scan_index)
    if profiled:
        phases = row["wide_phases"]
        check_phase_object(phases, row["read_ns"], output_bytes)
        if arm.startswith("lean"):
            require(not any(phases[k]["calls"] for k in ALLOC), "unexpected allocation timers in lean build")
        else:
            require(all(phases[k]["calls"] for k in ("alloc", "free", "new_alloc", "new_free")),
                    "missing allocator probes")
    if reuse:
        ownership.check_reuse(row["matrix_reuse"], output_bytes)


def check_crystal_sample(sample, profile):
    numeric(sample, ("open_ns", "read_ns", "write_ns", "scan_ns", "iteration_ns", "heap_bytes"),
            ("allocated_bytes", "gc_cycles", "iteration_bytes", "iteration_gc"))
    require(sample["scan_ns"] == sample["read_ns"] + sample["write_ns"]
            and sample["iteration_ns"] >= sample["open_ns"] + sample["scan_ns"]
            and sample["iteration_bytes"] >= sample["allocated_bytes"]
            and sample["iteration_gc"] >= sample["gc_cycles"], "inconsistent Crystal sample intervals")
    if profile:
        check_crystal_profile(sample)
    else:
        extra = {"checksum_ns", "checksum_calls", "lz4_ns", "lz4_calls", "transport_ns",
                 "io_lifecycle_ns", "mmap_calls", "munmap_calls"}
        require(not extra.intersection(sample), "plain Crystal sample contains profile fields")


def allocation_totals(run):
    requests = payload = 0
    for sample in run["samples"]:
        phases = sample["wide_phases"]
        requests += phases["alloc"]["calls"] + phases["new_alloc"]["calls"]
        payload += phases["alloc"]["bytes"] + phases["new_alloc"]["bytes"]
    return requests, payload


def check_allocator_shape(group):
    reuse_requests, reuse_payload = allocation_totals(group["profile_reuse"])
    fresh_requests, fresh_payload = allocation_totals(group["profile_fresh"])
    require(reuse_requests + fresh_requests > 0, "allocator instrumentation observed no allocation requests")
    require(fresh_payload > reuse_payload, "fresh and reused columns lack an allocation payload differential")
    return dict(reuse_requests=reuse_requests, reuse_payload_bytes=reuse_payload,
                fresh_requests=fresh_requests, fresh_payload_bytes=fresh_payload)


def check_group(group, index, source, output_bytes):
    require(set(group) == {"order", *ARMS} and group["order"] == order(index), "wrong process order")
    for arm in CPP_ARMS:
        run = group[arm]
        require(isinstance(run, dict) and set(run) == {"samples"}, "unexpected C++ run fields")
        samples = run["samples"]
        require(isinstance(samples, list) and len(samples) == SAMPLES, "missing C++ scans")
        first_witness = None
        for sample_index, sample in enumerate(samples):
            check_native_row(sample, source, arm, WARMUPS + sample_index, output_bytes)
            if arm in REUSE_ARMS:
                witness = sample["matrix_reuse"]
                first_witness = witness if first_witness is None else first_witness
                require(witness == first_witness, "reused column witness changed during a process")

    for arm in ("crystal", "crystal_profile"):
        run = group[arm]
        require(isinstance(run, dict) and set(run) == {"samples", "cpu_ns", "initial_heap"},
                "unexpected Crystal run fields")
        numeric(run, ("cpu_ns", "initial_heap"))
        require(len(run["samples"]) == SAMPLES, "missing Crystal scans")
        for sample in run["samples"]:
            check_crystal_sample(sample, arm == "crystal_profile")

    for plain, profiled in (("plain_reuse", "profile_reuse"), ("plain_fresh", "profile_fresh")):
        for plain_row, profile_row in zip(group[plain]["samples"], group[profiled]["samples"]):
            require(set(profile_row) - {"wide_phases"} == set(plain_row),
                    "profile executable changed fields beyond wide_phases")
    check_allocator_shape(group)


def native(args, meta, part, oracle, rows, granularity, reject=None, *, arm):
    reuse, profile = arm in REUSE_ARMS, arm in PROFILE_ARMS
    binary = args.lean if arm.startswith("lean") else args.profile if profile else args.cpp
    count = 1 if reject else WARMUPS + SAMPLES
    with tempfile.TemporaryDirectory(prefix="wide-phases-") as work:
        cmd = [str(binary), "--part", str(part), "--layout", "wide", "--schema", "matrix",
               "--type", meta["sql_type"], "--marks", "0", "--mark-rows", str(granularity),
               "--workers", "1", "--oracle", str(oracle), "--work-dir", work,
               "--matrix-write-compare", "1"]
        if reuse:
            cmd.extend(("--matrix-reuse-column", "1"))
        output = matrix.run_command(cmd, stdin=b"scan\n" * count + b"quit\n", reject=reject)
        if reject:
            return
        lines = output.splitlines()
        require(len(lines) == count + 1 and lines[0] == "READY", "incomplete C++ process")
        require((Path(work) / "rowbinary.bin").read_bytes() == oracle.read_bytes(), "C++ export differs from oracle")
        samples = []
        for i, line in enumerate(lines[1:]):
            row = json.loads(line)
            check_native_row(row, args.source, arm, i, meta["bytes"])
            if i >= WARMUPS:
                samples.append(row)
        return {"samples": samples}


def crystal(args, meta, part, oracle, rows, granularity, reject=None, *, arm):
    profile = arm == "crystal_profile"
    binary = args.crystal_profile if profile else args.crystal
    command = ["env", "-u", "GC_INITIAL_HEAP_SIZE", str(binary), str(part), "v", str(oracle), str(rows), str(0 if reject else WARMUPS),
               str(1 if reject else SAMPLES), meta["key"], "into"]
    output = matrix.run_command(command, reject=reject)
    if reject:
        return
    row = json.loads(output)
    require(row["rows"] == rows and row["bytes"] == meta["bytes"] and row["type_id"] == meta["key"]
            and row["sql_type"] == meta["sql_type"] and row["reader"] == "into", "Crystal reader mismatch")
    require(len(row["samples"]) == SAMPLES, "incomplete Crystal process")
    samples = row["samples"]
    for sample in samples:
        check_crystal_sample(sample, profile)
    run = {"samples": samples, "initial_heap": row["initial_heap"], "cpu_ns": row["cpu_ns"]}
    numeric(run, ("initial_heap", "cpu_ns"))
    return run


def arm_reader(arm):
    return partial(native if arm in CPP_ARMS else crystal, arm=arm)


def check_cell_identity(cell, reference):
    keys = ("key", "layout", "sql_type", "definition", "bytes", "oracle", "files_sha256")
    require(all(cell[key] == reference[key] for key in keys),
            "fixture identity differs from the prior Wide UInt64 ownership run")


def validate_run(report, *, check_source=False):
    """Replay all structural, timing, ownership, control and pinned-input checks."""
    require(report.get("format") == 1, "unsupported wide phases format")
    require(report["source"] in matrix.SOURCE_REVISIONS
            and report["revision"] == matrix.SOURCE_REVISIONS[report["source"]], "wrong pinned ClickHouse revision")
    direct, reference, archive_hash = input_reference(report["host"]["platform"], report["source"])
    require(report["ownership_archive_sha256"] == archive_hash, "ownership reference archive changed")
    require(report["revision"] == direct["revision"] and report["sdk_sha256"] == direct["sdk_sha256"]
            and report["generator"] == direct["generator"]
            and report["generator_sha256"] == direct["generator_sha256"],
            "SDK, generator or revision differs from ownership reference")
    numeric(report, ("rows", "granularity", "rounds", "samples", "warmups"))
    require((report["rows"], report["granularity"], report["rounds"], report["samples"], report["warmups"])
            == (ROWS, GRANULARITY, ROUNDS, SAMPLES, WARMUPS), "wrong sampling geometry")
    require(datetime.fromisoformat(report["finished"]) >= datetime.fromisoformat(report["started"]),
            "reversed measurement interval")
    for key in ("measurement_sha256", "sdk_sha256", "probe_sha256", "script_sha256",
                "builder_sha256", "ownership_archive_sha256"):
        require(isinstance(report[key], str) and SHA256.fullmatch(report[key]), "invalid source fingerprint")
    binaries = report["binaries"]
    require(len(set(binaries.values())) == 5 and set(binaries) == {"cpp", "profile", "lean", "crystal", "crystal_profile"}
            and all(isinstance(value, str) and SHA256.fullmatch(value) for value in binaries.values()),
            "invalid binary fingerprint set")
    require(isinstance(report["results"], list) and len(report["results"]) == 1, "expected one fixture result")
    cell = report["results"][0]
    check_cell_identity(cell, reference)
    require(cell["stream_bytes"] == STREAM_BYTES and cell["frame_count"] == FRAME_COUNT,
            "different compressed input geometry")
    require(cell["controls"] == CONTROLS and len(cell["rounds"]) == ROUNDS, "missing arm controls or rounds")
    for index, group in enumerate(cell["rounds"]):
        check_group(group, index, report["source"], cell["bytes"])
    if check_source:
        scripts = {"script_sha256": digest(Path(__file__).resolve()),
                   "builder_sha256": digest(ROOT / "scripts/wide_phase_build.py")}
        require(all(report[key] == value for key, value in scripts.items()), "benchmark scripts changed")
        require(report["measurement_sha256"] == wide_phase_build.fingerprint()
                and report["sdk_sha256"] == sources(ROOT)
                and report["probe_sha256"] == digest(PROBE), "measured source changed")
    return True


def measure(args, meta, part, oracle):
    cell = {key: meta[key] for key in ("key", "layout", "sql_type", "definition", "bytes", "oracle")}
    cell["files_sha256"] = fingerprint(meta["files"])
    # The pinned Wide fixture uses hashed stream names for both pk and v.
    candidates = [p for p in part.glob("*.bin") if p.stat().st_size == STREAM_BYTES]
    require(len(candidates) == 1, "expected a single matching compressed stream")
    data_path = candidates[0]
    cell.update(stream_bytes=data_path.stat().st_size, frame_count=frame_count(data_path), rounds=[])
    require(cell["stream_bytes"] == STREAM_BYTES and cell["frame_count"] == FRAME_COUNT,
            "expected eight LZ4 frames in one Wide mark")
    call = args, meta, part, oracle, ROWS, GRANULARITY
    readers = {arm: arm_reader(arm) for arm in ARMS}
    for index in range(ROUNDS):
        print(args.expect_host, args.source, "round", index + 1, flush=True)
        group = {"order": order(index)}
        for arm in group["order"]:
            group[arm] = readers[arm](*call)
        check_group(group, index, args.source, meta["bytes"])
        cell["rounds"].append(group)
    for arm in ARMS:
        matrix.controls(*call, readers[arm])
    matrix.checked_inputs(args.fixtures, meta)
    cell["controls"] = CONTROLS
    return cell


def run(args):
    args.work = None
    check_williams_design()
    machine = matrix.host()
    require(machine["platform"] == args.expect_host, "unexpected host")
    require(not args.output.exists(), "output already exists")
    for name in ("cpp", "profile", "lean", "crystal", "crystal_profile"):
        path = getattr(args, name)
        require(path.is_absolute(), f"--{name.replace('_', '-')} must be an absolute path")
        setattr(args, name, path.resolve(strict=True))
        matrix.check_binary(getattr(args, name), args.expect_host)
    args.fixtures = args.fixtures.resolve(strict=True)
    manifest = args.fixtures / "manifest.json"
    manifest_hash = digest(manifest)
    spec = json.loads(manifest.read_text())
    require(not spec["failures"] and spec["rows"] == spec["granularity"] == ROWS
            and "wide" in spec["layouts"] and "uint64" in spec["cases"], "unexpected fixture shape")
    matches = [item for item in spec["fixtures"] if item["layout"] == "wide" and item["key"] == "uint64"]
    require(len(matches) == 1 and matches[0]["sql_type"] == "UInt64", "expected one Wide UInt64 fixture")
    meta = matches[0]
    part, oracle = matrix.checked_inputs(args.fixtures, meta)
    direct, reference, archive_hash = input_reference(args.expect_host, args.source)
    require(all(spec[k] == direct[k] for k in ("generator", "generator_sha256")),
            "different fixture generator")
    check_cell_identity({**meta, "files_sha256": fingerprint(meta["files"])}, reference)
    sdk = sources(ROOT)
    require(sdk == direct["sdk_sha256"], "fixture SDK differs from the ownership reference")
    probe_hash = digest(PROBE)
    script_hashes = {"script_sha256": digest(Path(__file__).resolve()),
                     "builder_sha256": digest(ROOT / "scripts/wide_phase_build.py")}
    benchmark_hash = wide_phase_build.fingerprint()
    binaries = {name: digest(getattr(args, name)) for name in ("cpp", "profile", "lean", "crystal", "crystal_profile")}
    report = dict(format=1, host=machine, source=args.source, revision=matrix.SOURCE_REVISIONS[args.source],
                  rows=ROWS, granularity=GRANULARITY, rounds=ROUNDS, samples=SAMPLES, warmups=WARMUPS,
                  compiler=matrix.run_command(["crystal", "--version"]).strip(), fixtures_sha256=manifest_hash,
                  generator=direct["generator"], generator_sha256=direct["generator_sha256"], sdk_sha256=sdk,
                  probe_sha256=probe_hash, measurement_sha256=benchmark_hash, **script_hashes,
                  ownership_archive_sha256=archive_hash, binaries=binaries,
                  started=datetime.now(timezone.utc).isoformat(), results=[])
    report["results"].append(measure(args, meta, part, oracle))
    matrix.checked_inputs(args.fixtures, meta)
    require(digest(manifest) == manifest_hash and binaries == {name: digest(getattr(args, name)) for name in binaries}
            and sdk == sources(ROOT) and probe_hash == digest(PROBE)
            and benchmark_hash == wide_phase_build.fingerprint(), "benchmark inputs changed")
    report["finished"] = datetime.now(timezone.utc).isoformat()
    validate_run(report, check_source=True)
    with args.output.open("x") as output:
        json.dump(report, output, separators=(",", ":"), allow_nan=False)
        output.write("\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("fixtures", "cpp", "profile", "lean", "crystal", "crystal-profile", "output"):
        parser.add_argument("--" + name, type=Path, required=True)
    parser.add_argument("--source", choices=matrix.SOURCE_REVISIONS, required=True)
    parser.add_argument("--expect-host", choices=matrix.HOSTS.values(), required=True)
    run(parser.parse_args())


if __name__ == "__main__":
    main()
