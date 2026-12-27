#!/usr/bin/env python3
"""Observe cache misses, hits and decoder selection on a private loopback server."""
import argparse
import json
from pathlib import Path

import mergetree_rowbinary_server as server
from mergetree_types import check_binary, checked_inputs, digest, fingerprint, host, numeric, require

ROUNDS, WARMUPS = 32, 4
ARMS = ("miss_custom", "hit_custom", "miss_library", "hit_library")
EVENTS = ("MarkCacheHits", "MarkCacheMisses", "LoadedMarksFiles", "LoadedMarksCount",
          "ReadCompressedBytes", "CompressedReadBufferBlocks")
SETTINGS = server.SETTINGS.replace("log_queries=0", "log_queries=1") + (
    ", log_profile_events=1, enable_reads_from_columns_cache=0, enable_writes_to_columns_cache=0,"
    " load_marks_asynchronously=1")


def order(index):
    return [ARMS[(index+i) % 4] for i in (0, 1, 3, 2)]


def validate(report):
    groups = report["rounds"]
    require(len(groups) == WARMUPS + ROUNDS, "missing SQL samples")
    for i, group in enumerate(groups):
        require(list(group) == order(i), "wrong SQL order")
        for arm, sample in group.items():
            numeric(sample, ("server_ns", "wall_ns", "read_rows", "result_rows", "read_bytes"))
            require((sample["read_rows"], sample["read_bytes"], sample["result_rows"]) ==
                    (65536, 1048576, 65536), "unexpected query data")
            expected = (2, 0, 0, 0) if arm.startswith("hit") else (0, 2, 2, 4)
            require(tuple(sample["events"]) == (*expected, 272812, 16),
                    f"unexpected mark cache or compressed reads in {arm}: {sample['events']}")
    return report


def run(args):
    machine = host()
    require(machine["platform"] == args.expect_host, "wrong host")
    binary = args.clickhouse.resolve(strict=True)
    check_binary(binary, machine["platform"])
    fixtures = args.fixtures.resolve(strict=True)
    spec = json.loads((fixtures / "manifest.json").read_text())
    meta, = [m for m in spec["fixtures"] if m["key"] == "uint64" and m["layout"] == "wide"]
    part, oracle = checked_inputs(fixtures, meta)
    expected = oracle.read_bytes()
    report = dict(host=machine, server_sha256=digest(binary), server_version=args.expect_version,
                  files_sha256=fingerprint(meta["files"]), oracle=meta["oracle"], script=digest(Path(__file__)),
                  rounds=[])
    # Only the temporary server created here is a valid target for the cache reset.
    with server.server(binary, args.expect_version) as (port, base, _):
        def query(sql):
            return server.request(port, sql).decode().strip()

        report["server_revision"] = query(
            "SELECT value FROM system.build_options WHERE name='VERSION_GITHASH' FORMAT TSVRaw")
        table, rows = server.attach(port, base, "uint64", "UInt64", part)
        require(rows == 65536, "wrong fixture")
        for i in range(ROUNDS + WARMUPS):
            group = {}
            for arm in order(i):
                # Every hit has its own untimed prime, allowing balanced arm order.
                query("SYSTEM DROP MARK CACHE")
                sql = (f"SELECT v FROM {table} ORDER BY pk SETTINGS {SETTINGS}, "
                       f"use_lz4_library_decompression={int(arm.endswith('library'))}")
                if arm.startswith("hit"):
                    require(server.request(port, sql + " FORMAT RowBinary") == expected, "bad cache prime")
                data, metrics = server.request(port, sql + f", log_comment='wc_{i}_{arm}' FORMAT RowBinary", timed=True)
                require(data == expected, "wrong bytes from server")
                group[arm] = metrics
            report["rounds"].append(group)
        query("SYSTEM FLUSH LOGS")
        fields = ", ".join(f"ProfileEvents['{event}']" for event in EVENTS)
        log = query(f"SELECT log_comment, {fields} FROM system.query_log "
                    "WHERE type='QueryFinish' AND startsWith(log_comment,'wc_') FORMAT TSVRaw")
        seen = set()
        for line in log.splitlines():
            label, *values = line.split("\t")
            _, index, arm = label.split("_", 2)
            require(label not in seen, "duplicate query finish")
            seen.add(label)
            report["rounds"][int(index)][arm]["events"] = list(map(int, values))
        require(len(seen) == len(ARMS) * len(report["rounds"]), "incomplete query log")
    require(report["server_sha256"] == digest(binary), "server changed")
    checked_inputs(fixtures, meta)
    validate(report)
    with args.output.open("x") as out:
        json.dump(report, out)
    print("Checked", machine["platform"], report["server_version"], ROUNDS * len(ARMS), "SQL queries")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for opt in ("fixtures", "clickhouse", "output"):
        parser.add_argument("--" + opt, type=Path, required=True)
    parser.add_argument("--expect-version", required=True)
    parser.add_argument("--expect-host", required=True)
    run(parser.parse_args())
