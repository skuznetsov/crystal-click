#!/usr/bin/env python3
"""Test the 27.1 short and long match interventions inside a warm-cache readRows call."""
import argparse
from functools import partial
import json
from pathlib import Path
import subprocess

import benchmark_wide_first_use as first
import mergetree_types as matrix
import wide_cache_build as cache
import wide_phase_build as build
from mergetree_types import digest, fingerprint, require

SERIES = "27.1"
DECODER = "src/Compression/LZ4_decompress_faster.cpp"
ARMS = ("stock", "short", "grow", "both")


def order(index):
    return [ARMS[(index + i) % 4] for i in (0, 1, 3, 2)]


def short_copy(text):
    """Change one short-match branch in an isolated copy of the pinned decoder."""
    anchor = """            if (has_byte_shuffle)
                store16(op, shuffle(load16(match), repeat_tables.masks[offset < 16 ? offset : 16]));"""
    # length holds the low nibble here. True match size is 4 + length.
    return build.replace_once(text, anchor, """            if (offset >= 8 && length <= 4)
                memcpy(op, match, 8);
            else if (has_byte_shuffle)
                store16(op, shuffle(load16(match), repeat_tables.masks[offset < 16 ? offset : 16]));""")


def grow_copy(text):
    """Replace only the long overlapping match dispatch in the pinned source."""
    anchor = "        if (likely(offset >= 32))"
    require(text.count(anchor) == 1, "cannot locate CH long-match branch")
    return text.replace(anchor, """        if (length >= 1024 && offset > 0 && offset < length)
        {
            memcpy(op, match, offset);
            size_t copied = offset;
            while (copied < length)
            {
                const size_t take = copied < length - copied ? copied : length - copied;
                memcpy(op + copied, op, take);
                copied += take;
            }
        }
        else if (likely(offset >= 32))""")


def compile_variants(ch, tree, destination):
    revision = matrix.SOURCE_REVISIONS[SERIES]
    require(build.run(ch, "git", "rev-parse", "HEAD").strip() == revision, "wrong source revision")
    source = build.run(ch, "git", "show", revision + ":" + DECODER)
    require((ch / DECODER).read_text() == source, "modified decoder")
    settings = (tree / "CMakeCache.txt").read_text().splitlines()
    require("CMAKE_BUILD_TYPE:STRING=Release" in settings and
            f"CMAKE_HOME_DIRECTORY:INTERNAL={ch}" in settings, "wrong build tree")
    lines = build.run(tree, "ninja", "-t", "commands", "clickhouse-read-rows").splitlines()
    require(not any("CLICKHOUSE_READ_ROWS_PROFILE=1" in line for line in lines), "use unprofiled inputs")
    destination.mkdir(parents=True, exist_ok=False)
    harness = build.compile_one(lines, tree, destination, "read_rows.cpp", cache.harness_source())
    for arm, text in zip(ARMS, [source, short_copy(source), grow_copy(source), grow_copy(short_copy(source))]):
        out = destination / arm
        out.mkdir()
        decoder = build.compile_one(lines, tree, out, DECODER, text)
        subprocess.run(build.link_command(lines, out, [harness, decoder]), cwd=tree, check=True)


def measurement():
    return fingerprint([digest(Path(__file__)), first.measurement("cache")])


def validate(run):
    require(run["revision"] == matrix.SOURCE_REVISIONS[SERIES] and run["controls"] == list(ARMS)
            and len(run["rounds"]) == first.ROUNDS, "incomplete match-copy comparison")
    for i, group in enumerate(run["rounds"]):
        require(list(group) == order(i), "incorrect decoder order")
        for process in group.values():
            first.ownership.check_reuse(process["reuse"], run["bytes"])
            require(len(process["samples"]) == first.SAMPLES, "missing paired samples")
            for j, sample in [(0, process["first"]), *enumerate(process["samples"], first.WARMUPS)]:
                first.cache_events(sample, "warm", j)
                first.ownership.wide.check_writer(sample, j)


def measure(args):
    args.work, args.source = None, SERIES
    machine = matrix.host()
    require(machine["platform"] == args.expect_host and not args.output.exists(), "wrong host or output exists")
    fixtures = args.fixtures.resolve(strict=True)
    manifest = fixtures / "manifest.json"
    spec = json.loads(manifest.read_text())
    require(spec["rows"] == spec["granularity"] == first.ROWS and not spec["failures"], "incomplete mark")
    meta, = [m for m in spec["fixtures"] if m["key"] == "uint64" and m["layout"] == "wide"]
    part, oracle = matrix.checked_inputs(fixtures, meta)
    paths = {k: (args.variants / k / "clickhouse-read-rows").resolve(strict=True) for k in ARMS}
    for path in paths.values():
        matrix.check_binary(path, args.expect_host)
    hashes = {k: digest(p) for k, p in paths.items()}
    require(len(set(hashes.values())) == len(ARMS), "identical binaries")
    result = dict(host=machine, revision=matrix.SOURCE_REVISIONS[SERIES], fixtures=digest(manifest),
                  files_sha256=fingerprint(meta["files"]), bytes=meta["bytes"], oracle=meta["oracle"],
                  binaries=hashes, script=measurement(), rounds=[], controls=[])
    call = args, meta, part, oracle, first.ROWS, first.ROWS
    for i in range(first.ROUNDS):
        group = {}
        for arm in order(i):
            args.cache = paths[arm]
            group[arm] = first.native(*call, arm="warm")
        result["rounds"].append(group)
    for arm in ARMS:
        args.cache = paths[arm]
        matrix.controls(*call, partial(first.native, arm="warm"))
        result["controls"].append(arm)
    matrix.checked_inputs(fixtures, meta)
    require(result["script"] == measurement() and hashes == {k: digest(p) for k, p in paths.items()},
            "measurement inputs changed")
    validate(result)
    with args.output.open("x") as out:
        json.dump(result, out, separators=(",", ":"), allow_nan=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="action", required=True)
    for action in ("build", "run"):
        mode = modes.add_parser(action)
        opts = ("clickhouse", "build-dir") if action == "build" else ("fixtures", "output")
        for opt in ("variants", *opts):
            mode.add_argument("--" + opt, type=Path, required=True)
        if action == "run":
            mode.add_argument("--expect-host", required=True)
    arguments = parser.parse_args()
    if arguments.action == "build":
        compile_variants(arguments.clickhouse.resolve(strict=True), arguments.build_dir.resolve(strict=True),
                     arguments.variants.resolve())
    else:
        measure(arguments)
