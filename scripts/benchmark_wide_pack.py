#!/usr/bin/env python3
"""Time full Wide part writes and both retained readers on each producer's bytes."""

import argparse
from datetime import datetime, timezone
import gzip
import hashlib
from itertools import permutations
import json
from pathlib import Path
import shutil
import struct
import subprocess
from tempfile import TemporaryDirectory
import time

import benchmark_wide_scale as scale
from benchmark_wide_scale import ARMS, COUNTS, HOSTS, REVISION, ROOT, ROWS, SCANS, summarize
from build_wide_rowbinary import sources
from mergetree_types import check_binary, digest, fingerprint, manifest, require

BASELINE = "cf51e3cbaffcdb29f6251b9a5b1db937193847972ab8c1b961aa7f450d4930f1"
CASES = ("periodic", "entropy")
LAYOUTS = ("legacy", "packed", "native")
ROUNDS, WRITES, WARMUPS = 6, 12, 3
INPUTS = {
    "periodic": scale.PINS["oracle64"],
    "entropy": "8ea546fb8a28a81e7e7ff4f398f78b01e0e1cf7e99a2539343f38b65e87d4200",
}
KEY = "fcc8daf1be9ac27649fa2186ad926aea.bin"
VALUE = "d6b6b392fd49dc78be23ac29482f718f.bin"
CONTROLS = [f"{case}.{layout}.{arm}.{error}" for case in CASES for layout in LAYOUTS
            for arm in ARMS for error in ("checksum", "oracle")]


def measurement():
    return fingerprint([scale.measurement(), digest(Path(__file__)),
                        digest(ROOT / "benchmarks/mergetree_wide_pack.cr"),
                        digest(ROOT / "scripts/wide_pack_build.py")])


def write_schedule():
    orders = list(permutations(LAYOUTS))
    for index in range(ROUNDS):
        for case in CASES[::(-1 if index % 2 else 1)]:
            yield dict(case=case, round=index, order=list(orders[(index + 3 * CASES.index(case)) % 6]))


def schedule(host):
    for group in write_schedule():
        index, case = group["round"], group["case"]
        for count in COUNTS[host][::(-1 if index % 2 else 1)]:
            for layout in group["order"]:
                reverse = (index + CASES.index(case) + LAYOUTS.index(layout) + COUNTS[host].index(count)) % 2
                yield dict(case=case, layout=layout, mode="writing", round=index, count=count,
                           order=list(reversed(ARMS)) if reverse else list(ARMS))


def oracle_files(root):
    data = {"periodic": struct.pack(f"<{ROWS}Q", *(i % 251 for i in range(ROWS))),
            "entropy": hashlib.shake_256(b"CrystalClick WidePack UInt64 control").digest(ROWS * 8)}
    paths = {}
    for case, raw in data.items():
        path = root / f"{case}.rowbinary"
        path.write_bytes(raw)
        require(digest(path) == INPUTS[case], "changed UInt64 values")
        paths[case] = path
    return paths


def frames(path):
    data = path.read_bytes()
    cursor = total = count = 0
    while cursor < len(data):
        method, size, raw = struct.unpack_from("<BII", data, cursor + 16)
        require(method == 0x82 and size > 9 and raw > 0, "invalid LZ4 block")
        cursor += 16 + size
        total += raw
        count += 1
    require(cursor == len(data) and total == ROWS * 8, "truncated or incomplete UInt64 stream")
    return count


def describe_part(part):
    answer = dict(part_bytes=sum(f.stat().st_size for f in part.rglob("*") if f.is_file()))
    for stem, name in (("key", KEY), ("value", VALUE)):
        path = part / name
        size = path.stat().st_size
        answer[stem + "_bytes"] = size
        answer[stem + "_sha256"] = digest(path)
        answer["blocks" if stem == "value" else "key_blocks"] = frames(path)
        marks = path.with_suffix(".mrk2").read_bytes()
        require(marks == struct.pack("<6Q", 0, 0, ROWS, size, 0, 0), "unexpected Wide marks")
    return answer


def write_batch(args, layout, oracle, root, count):
    prefix = scale.command(args, "writer")[:-1]
    if layout == "native":
        cmd = [*prefix, args.bins[layout], "--oracle", oracle, "--output-root", root / "native",
               "--count", str(count), "--keep"]
    else:
        cmd = [*prefix, args.bins[layout], oracle, root, str(count)]
    before = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
    proc = subprocess.run(cmd, capture_output=True, timeout=90)
    after = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
    require(proc.returncode == 0, f"{layout} batch failed: {proc.stderr.decode(errors='replace')[-1000:]}")
    calls = json.loads(proc.stdout)["writes"]
    require(len(calls) == count, "incomplete write batch")
    paths, durations = set(), []
    for call in calls:
        start, end = call["start_ns"], call["end_ns"]
        path = Path(call["part"]).resolve(strict=True)
        require(path.is_relative_to(root) and path not in paths and before <= start < end <= after,
                "unexpected path, nonmonotonic clock or repeated write")
        paths.add(path)
        durations.append(end - start)
        before = end
    return durations, paths


def check_output(args, part, oracle):
    for arm in ARMS:
        scale.read(args, arm, "sdk64", part, oracle, 2, 1)


def write_groups(args, run, root, oracles):
    snapshots = {case: {} for case in CASES}
    for spec in write_schedule():
        case = spec["case"]
        group = dict(spec)
        for layout in spec["order"]:
            with TemporaryDirectory(dir=args.work) as temp:
                times, paths = write_batch(args, layout, oracles[case], Path(temp), WARMUPS + WRITES)
                group[layout] = times[WARMUPS:]
                for path in sorted(paths):
                    desc = describe_part(path)
                    if layout not in snapshots[case]:
                        target = root / case / layout / scale.PART
                        shutil.copytree(path, target)
                        if layout == "legacy" and case == "periodic":
                            require(fingerprint(manifest(target)) == scale.PINS["sdk64"],
                                    "baseline no longer reproduces the original part")
                        subprocess.run([args.bins["packed"], "--verify-keys", target], check=True, timeout=10)
                        check_output(args, target, oracles[case])
                        snapshots[case][layout] = target
                        run["parts"][case][layout] = desc
                    expected = run["parts"][case][layout]
                    require(all(desc[k] == v for k, v in expected.items() if k != "part_bytes"),
                            "writer changed the compressed streams between calls")
        run["write_groups"].append(group)
        print("write", spec["round"], case, flush=True)
        if args.pilot and spec["round"] == 0 and case == CASES[-1]:
            break
    return snapshots


def controls(args, snapshots, oracles):
    for case in CASES:
        for layout in LAYOUTS:
            part = snapshots[case][layout]
            with TemporaryDirectory(dir=args.work) as temp:
                damaged = Path(temp) / scale.PART
                shutil.copytree(part, damaged)
                with (damaged / VALUE).open("r+b") as stream:
                    stream.seek(25)
                    original = stream.read(1)
                    stream.seek(25)
                    stream.write(bytes([original[0] ^ 1]))
                wrong = Path(temp) / "wrong.rowbinary"
                data = bytearray(oracles[case].read_bytes())
                data[-1] ^= 1
                wrong.write_bytes(data)
                for arm in ARMS:
                    scale.read(args, arm, "sdk64", damaged, oracles[case], 2, 1, reject="checksum")
                    scale.read(args, arm, "sdk64", part, wrong, 2, 1, reject="oracle")


def concurrent(args, root, arm, part, oracle, count, packed):
    # Hold the publisher and its inputs fixed across all three reader layouts.
    with subprocess.Popen([*scale.command(args, "writer"), root, oracle, "stream"],
                          stdout=subprocess.PIPE, bufsize=0) as publisher:
        try:
            ready = publisher.stdout.readline()
            require(ready.startswith(b"0 ") and describe_part(root / "0" / scale.PART) == packed,
                    "publisher did not reproduce the current writer's input")
            workers = scale.read(args, arm, "sdk64", part, oracle, count, SCANS)
        finally:
            (root / "stop").touch()
            rest, _ = publisher.communicate(timeout=20)
        require(publisher.returncode == 0, "publisher failed")
    writes = [list(map(int, line.split())) for line in (ready + rest).splitlines()]
    version = scale.latest(workers, writes)
    expected = root / "changed.rowbinary"
    data = bytearray(oracle.read_bytes())
    data[-8] ^= version
    expected.write_bytes(data)
    published = root / str(version) / scale.PART
    stamp = fingerprint(manifest(published))
    check_output(args, published, expected)
    require(stamp == fingerprint(manifest(published)), "changed publication on readback")
    consumed = dict(version=version, part=stamp, oracle=digest(expected), arms=list(ARMS))
    return workers, writes, consumed


def check_arm(group, arm, info):
    record = group[arm]
    # The prior campaign hard-coded the C++ file reads for two layouts.
    # Validate common clock and publication rules here, then check actual block counts.
    scale.check_arm(record, "sdk", "sdk64", "writing", group["count"])
    require(record["consumed"]["oracle"] != INPUTS[group["case"]], "stale publication")
    if arm == "cpp":
        for worker in record["workers"]:
            require(all(worker[k] == 0 for k in ("mark_hits", "mark_misses", "mark_loads"))
                    and worker["blocks"] == SCANS * info["blocks"]
                    and type(worker["fd_reads"]) is int and worker["fd_reads"] >= 0,
                    "C++ reader changed lifetime or saw the wrong block count")


def measure(args, run, snapshots, oracles, raw):
    for spec in schedule(args.host):
        case, layout, count = spec["case"], spec["layout"], spec["count"]
        if args.pilot and (spec["round"] or count != max(COUNTS[args.host])):
            continue
        part, oracle = snapshots[case][layout], oracles[case]
        info = run["parts"][case][layout]
        pair = dict(spec)
        for arm in spec["order"]:
            with TemporaryDirectory(dir=args.work) as temp:
                workers, writes, consumed = concurrent(args, Path(temp), arm, part, oracle, count,
                                                      run["parts"][case]["packed"])
                raw.write(json.dumps([spec, arm, workers], separators=(",", ":")) + "\n")
                pair[arm] = dict(workers=[summarize(w) for w in workers], writes=writes, consumed=consumed)
                check_arm(pair, arm, info)
        require(describe_part(part) == info and digest(oracle) == INPUTS[case], "changed snapshot or oracle")
        run["pairs"].append(pair)
        print("read", spec["round"], case, layout, count, flush=True)


def validate(run, check_source=False):
    host = run["host"]
    require(run["format"] == 1 and host in HOSTS and run["machine"]["platform"] == host
            and all(run["machine"].get(k) for k in ("cpu", "os", "python"))
            and run["affinity"] == scale.affinity(host) and run["baseline"] == BASELINE
            and run["sdk"] != BASELINE and run["revision"] == REVISION and run["inputs"] == INPUTS
            and run["controls"] == CONTROLS
            and datetime.fromisoformat(run["started"]) < datetime.fromisoformat(run["finished"])
            and all(scale.sha(run[k]) for k in ("sdk", "measurement", "harness", "writer_harness"))
            and set(run["binaries"]) == set((*ARMS, *LAYOUTS, "writer"))
            and all(scale.sha(value) for value in run["binaries"].values()), "wrong Wide packing campaign")
    require((run["rounds"], run["scans"], run["rows"], run["warmups"], run["writes"], run["write_warmups"])
            == (ROUNDS, SCANS, ROWS, scale.WARMUPS, WRITES, WARMUPS), "wrong measurement intervals")
    require(set(run["parts"]) == set(CASES), "missing workload")
    for case, parts in run["parts"].items():
        require(set(parts) == set(LAYOUTS), "missing layout")
        for info in parts.values():
            require(all(scale.sha(info[k]) for k in ("key_sha256", "value_sha256"))
                    and info["part_bytes"] > info["key_bytes"] + info["value_bytes"]
                    and all(type(info[k]) is int and info[k] > 0 for k in
                            ("key_bytes", "value_bytes", "blocks", "key_blocks")), "invalid stream metadata")
        require(parts["native"]["blocks"] == parts["native"]["key_blocks"] == 8,
                "expected eight native blocks per UInt64 column")
        for stem in ("key", "value"):
            require(parts["legacy"][stem + "_bytes"] == 526370 and
                    parts["packed"][stem + "_bytes"] <= parts["legacy"][stem + "_bytes"],
                    "expanded literal baseline")
        if case == "periodic":
            require(parts["packed"]["value_bytes"] <= 128 * 1024, "packed frame exceeds the cache budget")
        else:
            require(parts["packed"]["value_sha256"] == parts["legacy"]["value_sha256"],
                    "unexpected change to the high-entropy control")
        require(parts["legacy"]["blocks"] == parts["packed"]["blocks"] == 1, "expected one SDK frame")
    for layout in LAYOUTS:
        a, b = (run["parts"][case][layout] for case in CASES)
        require(a["value_sha256"] != b["value_sha256"] and a["key_sha256"] == b["key_sha256"],
                "wrong key or value input")
    for spec, record in zip(write_schedule(), run["write_groups"], strict=True):
        require({k: record[k] for k in spec} == spec, "wrong writer order")
        for layout in LAYOUTS:
            calls = record[layout]
            require(len(calls) == WRITES and all(type(t) is int and t > 0 for t in calls), "invalid write batch")
    previous = 0
    publications = {}
    for spec, group in zip(schedule(host), run["pairs"], strict=True):
        require({k: group[k] for k in spec} == spec, "wrong parallel reader order")
        for arm in spec["order"]:
            check_arm(group, arm, run["parts"][spec["case"]][spec["layout"]])
            workers = group[arm]["workers"]
            require(min(w["start_ns"] for w in workers) > previous, "overlapping reader groups")
            previous = max(w["end_ns"] for w in workers)
            readback = group[arm]["consumed"]
            key = (spec["case"], readback["version"])
            identity = (readback["part"], readback["oracle"])
            require(0 < key[1] < 256 and publications.setdefault(key, identity) == identity,
                    "inconsistent publication")
    require(len(set(publications.values())) == len(publications), "reused publication")
    if check_source:
        import wide_pack_build
        import wide_scale_build
        require(run["measurement"] == measurement() and run["sdk"] == sources(ROOT)
                and run["harness"] == fingerprint(wide_scale_build.harness_source())
                and run["writer_harness"] == fingerprint(wide_pack_build.harness_source()),
                "measured sources differ from checkout")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", choices=HOSTS, required=True)
    for option in ("sdk", "writer", "legacy", "packed", "cpp-dir", "native-dir", "work", "output"):
        parser.add_argument("--" + option, type=Path, required=True)
    parser.add_argument("--pilot", action="store_true")
    args = parser.parse_args()
    args.work.mkdir(parents=True, exist_ok=True)
    args.work = args.work.resolve()
    args.bins = {key: getattr(args, key).resolve(strict=True) for key in ("sdk", "writer", "legacy", "packed")}
    args.bins["cpp"] = (args.cpp_dir / "clickhouse-read-rows").resolve(strict=True)
    args.bins["native"] = (args.native_dir / "clickhouse-wide-pack-writer").resolve(strict=True)
    for path in args.bins.values():
        if args.host == "linux-arm64":
            with path.open("rb") as stream:
                head = stream.read(20)
            require(head[:6] == b"\x7fELF\x02\x01" and head[18:20] == b"\xb7\x00", "wrong ARM64 executable")
        else:
            check_binary(path, args.host)
    binaries = {k: digest(p) for k, p in args.bins.items()}
    require(binaries["legacy"] != binaries["packed"], "same executable for both SDK writers")
    harnesses = {}
    for name, directory in (("cpp", args.cpp_dir), ("native", args.native_dir)):
        meta = json.loads((directory / "build.json").read_text())
        require(meta["revision"] == REVISION and meta["binary"] == binaries[name], "wrong ClickHouse executable")
        harnesses[name] = meta["harness"]
    run = dict(format=1, host=args.host, machine=scale.machine(args.host), affinity=scale.affinity(args.host),
               baseline=BASELINE, sdk=sources(ROOT), revision=REVISION, measurement=measurement(), inputs=INPUTS,
               harness=harnesses["cpp"], writer_harness=harnesses["native"], binaries=binaries,
               started=datetime.now(timezone.utc).isoformat(), parts={case: {} for case in CASES},
               rounds=ROUNDS, rows=ROWS, scans=SCANS, warmups=scale.WARMUPS, writes=WRITES, write_warmups=WARMUPS,
               write_groups=[], pairs=[])
    require(not args.output.exists(), "output already exists")
    with TemporaryDirectory(dir=args.work) as folder:
        root = Path(folder)
        oracles = oracle_files(root)
        snapshots = write_groups(args, run, root, oracles)
        print(json.dumps(run["parts"]), flush=True)
        controls(args, snapshots, oracles)
        run["controls"] = CONTROLS
        with gzip.open(args.output.with_suffix(".samples.gz"), "xt", compresslevel=1) as raw:
            measure(args, run, snapshots, oracles, raw)
    if args.pilot:
        return
    run["finished"] = datetime.now(timezone.utc).isoformat()
    require(binaries == {k: digest(p) for k, p in args.bins.items()}, "executables changed")
    validate(run, check_source=True)
    with args.output.open("x") as out:
        json.dump(run, out, separators=(",", ":"), allow_nan=False)


if __name__ == "__main__":
    main()
