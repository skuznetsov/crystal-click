#!/usr/bin/env python3
"""Measure a shared immutable part with independent native readers and a live publisher."""

import argparse
from datetime import datetime, timezone
import gzip
import json
from math import ceil
import os
from pathlib import Path
import platform
import shutil
from statistics import median
import subprocess
from tempfile import TemporaryDirectory
import time

from build_wide_rowbinary import sources
import mergetree_types as matrix
from mergetree_types import digest, fingerprint, manifest, require

ROOT = Path(__file__).resolve().parents[1]
HOSTS = ("linux-x86_64", "macos-arm64", "linux-arm64")
COUNTS = {h: (1, 2, 4) if h == "linux-arm64" else (1, 2, 4, 8) for h in HOSTS}
CASES = ("ch64", "sdk64", "ch32")
MODES = ("idle", "writing")
ARMS = ("sdk", "cpp")
ROUNDS, SCANS, ROWS, WARMUPS = 6, 2048, 65536, 24
REVISION = matrix.SOURCE_REVISIONS["27.1"]
GENERATOR = "27.1.1.2425"
PART = Path("db/store/683/68325f38-b63b-45ed-b8c9-8a7d815fe47e/all_1_1_0")
CONTROLS = [f"{case}.{arm}.{fault}" for case in CASES for arm in ARMS for fault in ("checksum", "oracle")]
# The two ClickHouse parts and ordered wire oracles are from the original hot campaign.
PINS = {
    "manifest": "dd11a92a3c17852540bdc1988eef660045bf053ce46c2e36c3af7b204c4041d8",
    "ch64": "076b52333d6dd688f661d94e8dff4c7e3e8f6375407adf023afb2a311a4833f0",
    "ch32": "25514ada8b4af4ac7173026b1ef450f891abc4d9aa002318230d82c0377933fd",
    "oracle64": "5db67a8349eaf9b1934589d9259ef0f2648ee72eb6e61c541230f7d703f8ad41",
    "oracle32": "0f249ba470c9bda48fe100800d8bcd9681c04c33728e74a9434c7a57ffe650bc",
    "sdk64": "2282649429290caa21c92b916f069b83c469e4e7c5e1c5dbca0a7d0d1b3776e7",
}


def measurement():
    paths = [Path(__file__), ROOT / "benchmarks/mergetree_wide_scale.cr",
             ROOT / "benchmarks/mergetree_wide_scale_writer.cr", ROOT / "scripts/wide_scale_build.py",
             ROOT / "scripts/mergetree_types.py", ROOT / "scripts/build_wide_rowbinary.py"]
    return fingerprint([digest(p) for p in paths])


def schedule(host):
    # Reverse the reader-count sweep, rotate cases and balance pair order at every point.
    for index in range(ROUNDS):
        for j, case in enumerate(CASES[index % 3:] + CASES[:index % 3]):
            for count in COUNTS[host][::(-1 if index % 2 else 1)]:
                for mode in MODES[::(-1 if (index + j) % 2 else 1)]:
                    reverse = (index + CASES.index(case) + MODES.index(mode) + COUNTS[host].index(count)) % 2
                    yield dict(case=case, mode=mode, count=count, round=index,
                               order=list(reversed(ARMS)) if reverse else list(ARMS))


def sha(value):
    return isinstance(value, str) and len(value) == 64 and set(value) <= set("0123456789abcdef")


def common_interval(workers):
    return max(w["start_ns"] for w in workers), min(w["end_ns"] for w in workers)


def latest(workers, writes):
    first, last = common_interval(workers)
    common = [v for v, _, end in writes if first <= end <= last and v > 0]
    require(common and writes[0][2] < first,
            f"no publication while all readers were active ({last - first} ns, {len(writes)} writes)")
    return common[-1]


def check_arm(record, arm, case, mode, count):
    workers = record["workers"]
    require(len(workers) == count, "missing worker")
    for worker in workers:
        matrix.numeric(worker, ("start_ns", "end_ns", "read_sum_ns", "p95_ns", "verified"))
        require(worker["verified"] == SCANS and 0 < worker["p50_ns"] <= worker["p95_ns"]
                and worker["read_sum_ns"] <= worker["end_ns"] - worker["start_ns"]
                and sha(worker["samples_sha256"]), "invalid per-worker timing or verification count")
        if arm == "cpp":
            require(all(worker[k] == 0 for k in ("mark_hits", "mark_misses", "mark_loads")),
                    "a retained reader revisited the MarkCache")
            expected = {"ch64": 8, "ch32": 4, "sdk64": 1}[case]
            require(worker["blocks"] == SCANS * expected and
                    (worker["fd_reads"] == 0 if case != "sdk64" else worker["fd_reads"] > 0),
                    "wrong retained-reader block or descriptor activity")
    first, last = common_interval(workers)
    require(first < last, "the workers did not overlap")
    if mode == "idle":
        require(record["writes"] == [] and record["consumed"] is None, "unexpected writer")
        return
    writes = record["writes"]
    previous = 0
    for i, (version, start, end) in enumerate(writes):
        require(version == i and previous < start < end, "invalid writer sequence")
        previous = end
    version = latest(workers, writes)
    consumed = record["consumed"]
    require(consumed["version"] == version and consumed["arms"] == list(ARMS)
            and sha(consumed["part"]) and sha(consumed["oracle"]) and consumed["oracle"] != PINS["oracle64"]
            and consumed["part"] != PINS["sdk64"], "missing generation-specific readback")


def validate(run, check_source=False):
    host = run["host"]
    require(run["format"] == 1 and host in HOSTS and run["revision"] == REVISION
            and run["generator"] == GENERATOR and run["inputs"] == PINS
            and run["controls"] == CONTROLS and run["machine"]["platform"] == host
            and all(run["machine"].get(k) for k in ("cpu", "os", "python"))
            and (run["rounds"], run["scans"], run["rows"], run["warmups"]) == (ROUNDS, SCANS, ROWS, WARMUPS),
            "wrong campaign, part identity or controls")
    require(datetime.fromisoformat(run["started"]) < datetime.fromisoformat(run["finished"])
            and all(sha(run[k]) for k in ("sdk", "harness", "measurement"))
            and set(run["binaries"]) == {"sdk", "cpp", "writer"} and all(sha(x) for x in run["binaries"].values()),
            "invalid measured build or interval")
    require(run["affinity"] == affinity(host), "wrong processor set")
    expected = list(schedule(host))
    require(len(run["pairs"]) == len(expected), "incomplete scaling run")
    previous = 0
    for pair, spec in zip(run["pairs"], expected):
        require({k: pair[k] for k in spec} == spec, "wrong pairing, order or reader count")
        for arm in spec["order"]:
            check_arm(pair[arm], arm, spec["case"], spec["mode"], spec["count"])
            workers = pair[arm]["workers"]
            require(previous < min(w["start_ns"] for w in workers), "reader groups out of order")
            previous = max(w["end_ns"] for w in workers)
    if check_source:
        import wide_scale_build as cpp
        require(run["measurement"] == measurement() and run["sdk"] == sources(ROOT)
                and run["harness"] == fingerprint(cpp.harness_source()), "measured sources differ from checkout")


def machine(host):
    if host == "linux-arm64":
        require(platform.system() == "Linux" and platform.machine() == "aarch64", "wrong native target")
        cpu = next(line.split(":", 1)[1].strip() for line in matrix.run_command(["lscpu"]).splitlines()
                   if line.startswith("Model name:"))
        require("Neoverse-V3" in cpu and sorted(os.sched_getaffinity(0)) == [0, 1], "wrong Graviton topology")
        return dict(platform=host, cpu=cpu, os=platform.platform(), python=platform.python_version())
    info = matrix.host()
    require(info["platform"] == host, "wrong native platform")
    return info


def affinity(host):
    if host == "linux-x86_64":
        return {"readers": "8-15", "writer": "16"}
    if host == "linux-arm64":
        return {"readers": "0-1", "writer": "0-1"}
    return {"readers": None, "writer": None}


def command(args, role):
    pool = affinity(args.host)["writer" if role == "writer" else "readers"]
    return (["taskset", "-c", pool] if pool else []) + [args.bins[role]]



def inputs(args, root):
    spec = json.loads((args.fixtures / "manifest.json").read_text())
    require(digest(args.fixtures / "manifest.json") == PINS["manifest"]
            and spec["generator"] == GENERATOR, "wrong fixtures")
    result = {}
    for width in ("64", "32"):
        row = next(m for m in spec["fixtures"] if m["layout"] == "wide" and m["key"] == "uint" + width)
        src, oracle = matrix.checked_inputs(args.fixtures, row)
        case = "ch" + width
        target = root / case / PART
        shutil.copytree(src, target)
        result[case] = (target, oracle)
    oracle = result["ch64"][1]
    matrix.run_command([*command(args, "writer"), root / "seed", oracle, "seed"])
    result["sdk64"] = (root / "seed/0" / PART, oracle)
    check_inputs(result)
    return result


def check_inputs(parts):
    for case, (part, oracle) in parts.items():
        require(fingerprint(manifest(part)) == PINS[case] and digest(oracle) == PINS["oracle" + case[-2:]],
                "part or oracle changed")


def read(args, arm, case, part, oracle, count, scans, reject=None):
    with TemporaryDirectory(dir=args.work) as tmp:
        cmd = command(args, arm)
        typ = "UInt" + case[-2:]
        if arm == "sdk":
            cmd += [part, oracle, typ]
        else:
            cmd += ["--mark-cache", "warm", "--part", part, "--layout", "wide", "--schema", "matrix",
                    "--type", typ, "--marks", "0", "--mark-rows", str(ROWS), "--workers", "1",
                    "--oracle", oracle, "--work-dir", tmp, "--matrix-write-compare", "1",
                    "--matrix-reuse-column", "1", "--verify-bytes", "1", "--keep-reader", "1",
                    "--scale-readers", str(count), "--scale-scans", str(scans)]
        env = dict(os.environ, SCALE_READERS=str(count), SCALE_SCANS=str(scans))
        start = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
        proc = subprocess.run(cmd, env=env, capture_output=True, timeout=30)
        end = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
        err = proc.stderr.decode(errors="replace").strip()
        if reject:
            markers = ("checksum",) if "checksum" in reject else ("differ", "oracle mismatch")
            require(proc.returncode > 0 and not proc.stdout.strip() and any(x in err.lower() for x in markers),
                    f"{arm} did not reject {reject} cleanly (exit {proc.returncode}): {err[:300]}")
            return
        require(proc.returncode == 0, f"{arm} failed: {err[:500]}")
        workers = json.loads(proc.stdout)["workers"]
        require(len(workers) == count and all(
            start <= w["start_ns"] < w["end_ns"] <= end and w["verified"] == scans
            and len(w["reads"]) == scans and all(type(t) is int and t > 0 for t in w["reads"])
            for w in workers), "bad worker count, clock or verification")
        return workers


def controls(args, parts):
    for case in CASES:
        part, oracle = parts[case]
        with TemporaryDirectory(dir=args.work) as tmp:
            damaged = Path(tmp) / PART
            shutil.copytree(part, damaged)
            # Change a payload bit, leaving the header and stored checksum intact.
            # ClickHouse diagnoses single-bit errors in byte order on failure.
            for path in damaged.glob("*.bin"):
                with path.open("r+b") as stream:
                    stream.seek(25)
                    original = stream.read(1)
                    stream.seek(25)
                    stream.write(bytes([original[0] ^ 1]))
            wrong = Path(tmp) / "wrong.rowbinary"
            data = bytearray(oracle.read_bytes())
            data[-1] ^= 1
            wrong.write_bytes(data)
            for arm in ARMS:
                read(args, arm, case, damaged, oracle, 2, 1, reject="checksum")
                read(args, arm, case, part, wrong, 2, 1, reject="oracle")
    check_inputs(parts)


def concurrent(args, root, case, arm, parts, count):
    oracle = parts["ch64"][1]
    with subprocess.Popen([*command(args, "writer"), root, oracle, "stream"],
                          stdout=subprocess.PIPE, bufsize=0) as writer:
        try:
            ready = writer.stdout.readline()
            require(ready.startswith(b"0 "), "writer did not publish generation zero")
            part = root / "0" / PART if case == "sdk64" else parts[case][0]
            require(fingerprint(manifest(part)) == PINS[case], "wrong input")
            workers = read(args, arm, case, part, parts[case][1], count, SCANS)
        finally:
            (root / "stop").touch()
            rest, _ = writer.communicate(timeout=20)
        require(writer.returncode == 0 and fingerprint(manifest(part)) == PINS[case], "writer failed or part changed")
    writes = [list(map(int, line.split())) for line in (ready + rest).splitlines()]
    version = latest(workers, writes)
    data = bytearray(oracle.read_bytes())
    data[-8] ^= version
    expected = root / "version.rowbinary"
    expected.write_bytes(data)
    published = root / str(version) / PART
    stamp = fingerprint(manifest(published))
    for engine in ARMS:
        read(args, engine, "sdk64", published, expected, 2, 1)
    require(stamp == fingerprint(manifest(published)), "readback changed generation")
    consumed = dict(version=version, arms=list(ARMS), oracle=digest(expected), part=stamp)
    return workers, writes, consumed


def summarize(worker):
    samples = worker.pop("reads")
    ordered = sorted(samples)
    worker.update(p50_ns=median(ordered), p95_ns=ordered[ceil(len(ordered) * .95) - 1],
                  read_sum_ns=sum(samples), samples_sha256=fingerprint(samples))
    return worker


def measure(args, run, parts, raw):
    for spec in schedule(args.host):
        pair = dict(spec)
        case, mode, count = spec["case"], spec["mode"], spec["count"]
        for arm in spec["order"]:
            with TemporaryDirectory(dir=args.work) as tmp:
                if mode == "writing":
                    workers, writes, consumed = concurrent(args, Path(tmp), case, arm, parts, count)
                else:
                    workers, writes, consumed = read(args, arm, case, *parts[case], count, SCANS), [], None
                raw.write(json.dumps([spec, arm, workers], separators=(",", ":")) + "\n")
                record = dict(workers=[summarize(w) for w in workers], writes=writes, consumed=consumed)
                check_arm(record, arm, case, mode, count)
                pair[arm] = record
        run["pairs"].append(pair)
        print("OK", spec["round"], case, mode, count, flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", choices=HOSTS, required=True)
    for option in ("sdk", "writer", "cpp-dir", "fixtures", "work", "output"):
        parser.add_argument("--" + option, type=Path, required=True)
    parser.add_argument("--pilot", action="store_true")
    args = parser.parse_args()
    args.work.mkdir(parents=True, exist_ok=True)
    args.work = args.work.resolve()
    args.fixtures = args.fixtures.resolve(strict=True)
    args.bins = dict(sdk=args.sdk.resolve(strict=True), writer=args.writer.resolve(strict=True),
                     cpp=(args.cpp_dir / "clickhouse-read-rows").resolve(strict=True))
    info = machine(args.host)
    for path in args.bins.values():
        if args.host == "linux-arm64":
            with path.open("rb") as f:
                head = f.read(20)
            require(head[:6] == b"\x7fELF\x02\x01" and head[18:20] == b"\xb7\x00", "expected AArch64 ELF64")
        else:
            matrix.check_binary(path, args.host)
    cpp = json.loads((args.cpp_dir / "build.json").read_text())
    binaries = {k: digest(v) for k, v in args.bins.items()}
    require(cpp["revision"] == REVISION and cpp["binary"] == binaries["cpp"], "wrong 27.1 build")
    run = dict(format=1, host=args.host, machine=info, measurement=measurement(), sdk=sources(ROOT),
               revision=REVISION, harness=cpp["harness"], generator=GENERATOR, inputs=PINS, binaries=binaries,
               rounds=ROUNDS, scans=SCANS, rows=ROWS, warmups=WARMUPS, affinity=affinity(args.host),
               started=datetime.now(timezone.utc).isoformat(), pairs=[])
    with TemporaryDirectory(dir=args.work) as tmp:
        parts = inputs(args, Path(tmp))
        controls(args, parts)
        run["controls"] = CONTROLS
        if args.pilot:
            for case, count in (("ch32", 1), ("ch64", max(COUNTS[args.host])), ("sdk64", 2)):
                for arm in ARMS:
                    with TemporaryDirectory(dir=args.work) as area:
                        workers, writes, consumed = concurrent(args, Path(area), case, arm, parts, count)
                        summary = [summarize(w) for w in workers]
                        check_arm(dict(workers=summary, writes=writes, consumed=consumed), arm, case, "writing", count)
                        print(case, arm, count, len(writes), summary[0], flush=True)
            return
        require(not args.output.exists(), "output already exists")
        with gzip.open(args.output.with_suffix(".samples.gz"), "xt", compresslevel=1) as raw:
            measure(args, run, parts, raw)
        check_inputs(parts)
    run["finished"] = datetime.now(timezone.utc).isoformat()
    require(binaries == {k: digest(v) for k, v in args.bins.items()}, "binary changed")
    validate(run, check_source=True)
    with args.output.open("x") as out:
        json.dump(run, out, separators=(",", ":"), allow_nan=False)


if __name__ == "__main__":
    main()
