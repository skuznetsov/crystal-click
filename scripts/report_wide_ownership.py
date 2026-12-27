#!/usr/bin/env python3
"""Validate and summarize the measured Wide ownership campaign."""
import argparse
import csv
from datetime import datetime
import gzip
from io import StringIO
import json
from pathlib import Path

import benchmark_wide_ownership as bench
import report_wide_direct as prior
import report_wide_rowbinary as rowbinary
from mergetree_types import SOURCE_REVISIONS, numeric, require
from report_mergetree_types import CAMPAIGNS, NUMERIC_KEYS, ROOT, quantiles

DIRECTORY = prior.ARCHIVE.parent
ARCHIVE = DIRECTORY / "wide-ownership.json.gz"
CSV = DIRECTORY / "wide-ownership.csv"
DOC = ROOT / "docs/mergetree-wide-ownership.md"
MARKER = rowbinary.MARKER
ROWS = 65536
HOSTS = tuple(dict.fromkeys(host for host, _ in CAMPAIGNS))
IDENTITY = rowbinary.IDENTITY

PAIRS = (
    ("cpp_reuse_read", "cpp_reuse", "read_ns", "cpp", "read_ns"),
    ("into_cpp_reuse_read", "into", "read_ns", "cpp_reuse", "read_ns"),
    ("into_cpp_reuse_server_scan", "into", "scan_ns", "cpp_reuse", "server_scan_ns"),
    ("into_cpp_reuse_bulk_scan", "into", "scan_ns", "cpp_reuse", "bulk_scan_ns"),
    ("owned_sink_iteration", "owned_sink", "iteration_ns", "owned", "iteration_ns"),
    ("owned_heap_iteration", "owned_heap", "iteration_ns", "owned", "iteration_ns"),
    ("owned_sink_heap_iteration", "owned_sink_heap", "iteration_ns", "owned", "iteration_ns"),
    ("into_iteration", "into", "iteration_ns", "owned", "iteration_ns"),
    ("into_sink_iteration", "into_sink", "iteration_ns", "owned", "iteration_ns"),
    ("into_sink_vs_into_iteration", "into_sink", "iteration_ns", "into", "iteration_ns"),
)


def cells_for(hosts):
    require(hosts and len(hosts) == len(set(hosts)) and set(hosts) <= set(HOSTS), "invalid host selection")
    return [(host, source, ROWS) for host, source in CAMPAIGNS if host in hosts]


def host_set(data):
    require(data.get("format") == 1 and isinstance(data.get("runs"), list) and data["runs"],
            "incomplete ownership archive")
    recorded = set()
    for pair in data["runs"]:
        host = pair.get("direct", {}).get("host", {}).get("platform")
        require(host in HOSTS, "unknown recorded host")
        recorded.add(host)
    return [host for host in HOSTS if host in recorded]


def samples_for(group, arm):
    return group[arm]["samples"]


def sample_values(group, arm, field):
    samples = samples_for(group, arm)
    if field in ("server_scan_ns", "bulk_scan_ns"):
        writer = field.removesuffix("_scan_ns")
        return [sample["read_ns"] + sample["write_comparison"][writer + "_ns"] for sample in samples]
    return [sample[field] for sample in samples]


def round_wins(cell, left_arm, left_field, right_arm, right_field):
    wins = {"p50": 0, "p95": 0}
    for group in cell["rounds"]:
        left = quantiles(sample_values(group, left_arm, left_field))
        right = quantiles(sample_values(group, right_arm, right_field))
        wins["p50"] += left[0] < right[0]
        wins["p95"] += left[1] < right[1]
    return wins


def validate_cell(cell, original, server):
    key = original["key"]
    require(cell["layout"] == "wide" and cell["key"] == key
            and all(cell[k] == original[k] for k in IDENTITY), "different Wide part, type or oracle")
    real = server["results"][key]
    require((real["files_sha256"], real["oracle_sha256"]) == (cell["files_sha256"], cell["oracle"]),
            "different HTTP input")
    require(cell["controls"] == bench.CONTROLS and len(cell["rounds"]) == bench.ROUNDS,
            "missing controls or rounds")
    for i, group in enumerate(cell["rounds"]):
        require(group["order"] == bench.order(i), "wrong process order")
        bench.check_group(group, i, cell["bytes"])


def validate(data, hosts, check_source=False):
    expected = cells_for(hosts)
    require(data["format"] == 1 and len(data["runs"]) == len(expected), "incomplete ownership campaign")

    history = json.loads(gzip.decompress(prior.ARCHIVE.read_bytes()))
    prior.validate(history)
    references = {}
    for pair in history["runs"]:
        direct = pair["direct"]
        key = (direct["host"]["platform"], direct["source"], direct["rows"])
        references[key] = pair

    common = {}
    cpp_by_host = {}
    for (host, source, rows), pair in zip(expected, data["runs"]):
        direct, server = pair["direct"], rowbinary.http.validate_report(pair["http"])
        reference = references[(host, source, rows)]
        original, old_server = reference["direct"], rowbinary.http.validate_report(reference["http"])
        require(direct["format"] == 1 and direct["host"]["platform"] == host
                and direct["source"] == source and direct["revision"] == SOURCE_REVISIONS[source]
                and direct["host"] == server["host"] and server["rows"] == rows
                and direct["rows"] == rows and direct["granularity"] == original["granularity"],
                "different host, source or part geometry")
        require(direct["sdk_sha256"] == original["candidate_src"], "SDK differs from direct reference")
        require(all(direct[key] == original[key] for key in ("generator", "generator_sha256"))
                and len(direct["results"]) == len(NUMERIC_KEYS) and server["cases"] == NUMERIC_KEYS,
                "different generator or numeric case set")
        require((direct["rounds"], direct["samples"], direct["warmups"], direct["heap_bytes"])
                == (bench.ROUNDS, bench.SAMPLES, bench.WARMUPS, bench.HEAP), "wrong ownership sampling protocol")
        require((server["samples"], server["warmups"]) == (old_server["samples"], old_server["warmups"]),
                "different HTTP sampling protocol")
        require(all(server[key] == old_server[key]
                    for key in ("server_version", "server_revision", "server_sha256")),
                "different official ClickHouse server")
        numeric(direct, ("rows", "granularity", "rounds", "samples", "warmups", "heap_bytes"))
        require(datetime.fromisoformat(direct["finished"]) >= datetime.fromisoformat(direct["started"]),
                "reversed measurement")
        binaries = direct["binaries"]
        require(set(binaries) == {"cpp", "crystal"} and all(rowbinary.sha(value) for value in binaries.values())
                and len(set(binaries.values())) == 2, "invalid benchmark binaries")
        require(rowbinary.sha(direct["sdk_sha256"]) and rowbinary.sha(direct["benchmark_sha256"])
                and rowbinary.sha(direct["fixtures_sha256"]) and isinstance(direct["compiler"], str)
                and direct["compiler"], "invalid measured source or compiler identity")
        require(common.setdefault("sdk", direct["sdk_sha256"]) == direct["sdk_sha256"]
                and common.setdefault("benchmark", direct["benchmark_sha256"]) == direct["benchmark_sha256"],
                "inconsistent benchmark sources")
        require(common.setdefault((host, "host"), direct["host"]) == direct["host"]
                and common.setdefault((host, "fixtures"), direct["fixtures_sha256"]) == direct["fixtures_sha256"]
                and common.setdefault((host, "compiler"), direct["compiler"]) == direct["compiler"]
                and common.setdefault((host, "crystal"), binaries["crystal"]) == binaries["crystal"],
                "inconsistent host, fixture, compiler or Crystal binary identity")
        cpp_by_host.setdefault(host, {})[source] = binaries["cpp"]

        for cell, original_cell in zip(direct["results"], original["results"]):
            validate_cell(cell, original_cell, server)
        if check_source:
            require(direct["sdk_sha256"] == bench.sources(ROOT)
                    and direct["benchmark_sha256"] == bench.source_fingerprint(),
                    "measured sources changed")
    for host, builds in cpp_by_host.items():
        require(len(builds) == len(SOURCE_REVISIONS) and len(set(builds.values())) == len(builds),
                f"C++ builds are not distinct across series for {host}")


def metric(out, name, values):
    p50, p95 = quantiles(list(values))
    out[name + "_p50"], out[name + "_p95"] = p50, p95


def describe(pair, cell):
    direct, server = pair["direct"], pair["http"]
    out = dict(host=direct["host"]["platform"], source=direct["source"], server=server["server_version"],
               rows=direct["rows"], sql_type=cell["sql_type"], fixture_bytes=cell["bytes"],
               scans=bench.ROUNDS * bench.SAMPLES, http_pairs=server["samples"])
    for arm in bench.ARMS:
        groups = [group[arm] for group in cell["rounds"]]
        scans = [sample for group in groups for sample in group["samples"]]
        metric(out, arm + "_read_ns", (sample["read_ns"] for sample in scans))
        if arm in ("cpp", "cpp_reuse"):
            for writer in ("server", "bulk"):
                metric(out, arm + "_" + writer + "_scan_ns",
                       (sample["read_ns"] + sample["write_comparison"][writer + "_ns"] for sample in scans))
            continue
        for field in ("scan_ns", "iteration_ns", "allocated_bytes", "iteration_bytes"):
            metric(out, arm + "_" + field, (sample[field] for sample in scans))
        out[arm + "_gc_cycles"] = sum(sample["gc_cycles"] for sample in scans)
        out[arm + "_iteration_gc"] = sum(sample["iteration_gc"] for sample in scans)
        out[arm + "_max_heap_bytes"] = max(sample["heap_bytes"] for sample in scans)
        metric(out, arm + "_cpu_ns_per_iteration",
               (group["cpu_ns"] / bench.SAMPLES for group in groups))

    for name, left_arm, left_field, right_arm, right_field in PAIRS:
        wins = round_wins(cell, left_arm, left_field, right_arm, right_field)
        out[name + "_p50_round_wins"] = wins["p50"]
        out[name + "_p95_round_wins"] = wins["p95"]
    return out


def csv_text(rows):
    output = StringIO()
    writer = csv.DictWriter(output, fieldnames=list(rows[0]), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)
    return output.getvalue()


def time_pair(row, field):
    return " / ".join(f"{row[field + '_' + q] / 1000:,.1f}" for q in ("p50", "p95"))


def byte_pair(row, field):
    return " / ".join(f"{row[field + '_' + q]:,.0f}" for q in ("p50", "p95"))


def majority_types(group, name, percentile):
    return sum(row[name + "_" + percentile + "_round_wins"] > bench.ROUNDS // 2 for row in group)


def render(rows, hosts):
    read_comparisons = (
        ("C++ reuse vs fresh read", "cpp_reuse_read"),
        ("Into read vs C++ reuse", "into_cpp_reuse_read"),
        ("Into vs C++ reuse + formatter", "into_cpp_reuse_server_scan"),
        ("Into vs C++ reuse + bulk", "into_cpp_reuse_bulk_scan"),
    )
    iteration_comparisons = (
        ("Owned sink", "owned_sink_iteration"),
        ("Owned heap", "owned_heap_iteration"),
        ("Sink and heap", "owned_sink_heap_iteration"),
        ("Into", "into_iteration"),
        ("Into sink", "into_sink_iteration"),
        ("Into sink vs into", "into_sink_vs_into_iteration"),
    )
    lines = [
        "",
        "Each cell counts types where the left path won at least five of eight paired rounds.",
        "Counts show p50 / p95 wins out of ten types.",
        "Matching scans include read and output writing for both paths.",
        "",
        "| Host | Series | Rows | " + " | ".join(label for label, _ in read_comparisons) + " |",
        "|---|---|---:|---:|---:|---:|---:|",
    ]
    for host, source, count in cells_for(hosts):
        group = [row for row in rows if (row["host"], row["source"], row["rows"]) == (host, source, count)]
        fields = [host, source, f"{count:,}"]
        for _, name in read_comparisons:
            fields.append(" / ".join(str(majority_types(group, name, q)) for q in ("p50", "p95")))
        lines.append("| " + " | ".join(fields) + " |")

    lines.extend([
        "",
        "### Iteration wins",
        "",
        "The baseline is owned except in the last column, which compares into_sink with into.",
        "Each count shows types with lower iteration time in at least five paired rounds.",
        "Counts show p50 / p95 wins out of ten types.",
        "",
        "| Host | Series | Rows | " + " | ".join(label for label, _ in iteration_comparisons) + " |",
        "|---|---|---:|---:|---:|---:|---:|---:|---:|",
    ])
    for host, source, count in cells_for(hosts):
        group = [row for row in rows if (row["host"], row["source"], row["rows"]) == (host, source, count)]
        fields = [host, source, f"{count:,}"]
        for _, name in iteration_comparisons:
            fields.append(" / ".join(str(majority_types(group, name, q)) for q in ("p50", "p95")))
        lines.append("| " + " | ".join(fields) + " |")

    lines.extend([
        "",
        "### UInt64 at 65,536 rows",
        "",
        "Times are p50 / p95 in microseconds. Allocation and iteration bytes are per sample.",
        "GC counts cover all 384 measured scans. CPU is median process CPU per iteration.",
        "Heap is the highest observed size across the measured samples.",
        "",
        "| Host | Series | Path | Read | Scan | Iteration | Scan bytes | Iteration bytes | Scan GC | Iteration GC | Max heap | CPU per iteration |",
        "|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|",
    ])
    for row in rows:
        if row["sql_type"] != "UInt64":
            continue
        for arm in bench.ARMS:
            if arm in ("cpp", "cpp_reuse"):
                scan = ("formatter " + time_pair(row, arm + "_server_scan_ns") + ", bulk "
                        + time_pair(row, arm + "_bulk_scan_ns"))
                fields = [row["host"], row["source"], arm, time_pair(row, arm + "_read_ns"),
                          scan, "—", "—", "—", "—", "—", "—", "—"]
            else:
                fields = [row["host"], row["source"], arm, time_pair(row, arm + "_read_ns"),
                          time_pair(row, arm + "_scan_ns"), time_pair(row, arm + "_iteration_ns"),
                          byte_pair(row, arm + "_allocated_bytes"), byte_pair(row, arm + "_iteration_bytes"),
                          f"{row[arm + '_gc_cycles']:,}", f"{row[arm + '_iteration_gc']:,}",
                          f"{row[arm + '_max_heap_bytes']:,}",
                          f"{row[arm + '_cpu_ns_per_iteration_p50'] / 1000:,.1f}"]
            lines.append("| " + " | ".join(fields) + " |")

    lines.extend([
        "",
        "### Matching scan comparison",
        "",
        "Into and C++ reuse scans include read and output writing.",
        "Times are p50 / p95 in microseconds and wins count paired rounds out of eight.",
        "",
        "| Host | Series | Into scan | C++ reuse formatter scan | C++ reuse bulk scan | Into wins vs bulk p50 / p95 |",
        "|---|---|---:|---:|---:|---:|",
    ])
    for row in rows:
        if row["sql_type"] != "UInt64":
            continue
        fields = [row["host"], row["source"], time_pair(row, "into_scan_ns"),
                  time_pair(row, "cpp_reuse_server_scan_ns"), time_pair(row, "cpp_reuse_bulk_scan_ns"),
                  f"{row['into_cpp_reuse_bulk_scan_p50_round_wins']} / "
                  f"{row['into_cpp_reuse_bulk_scan_p95_round_wins']}"]
        lines.append("| " + " | ".join(fields) + " |")
    return "\n".join(lines) + "\n"


def read_imports(directory, hosts):
    runs = []
    for host, source, rows in cells_for(hosts):
        runs.append({kind: json.loads((directory / f"{kind}-{host}-{source}-{rows}.json").read_text())
                     for kind in ("direct", "http")})
    return dict(format=1, runs=runs)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--import-dir", type=Path)
    mode.add_argument("--check", action="store_true")
    parser.add_argument("--check-source", action="store_true")
    parser.add_argument("--hosts", nargs="+", choices=HOSTS,
                        help="hosts to import, defaulting to all campaigns")
    args = parser.parse_args()
    if args.import_dir:
        hosts = list(args.hosts or HOSTS)
        require(len(hosts) == len(set(hosts)), "duplicate host selection")
        data = read_imports(args.import_dir, hosts)
    else:
        data = json.loads(gzip.decompress(ARCHIVE.read_bytes()))
        hosts = host_set(data)
        if args.hosts is not None:
            require(cells_for(args.hosts) == cells_for(hosts), "requested hosts differ from archived campaigns")
    validate(data, hosts, args.check_source or bool(args.import_dir))
    rows = [describe(pair, cell) for pair in data["runs"] for cell in pair["direct"]["results"]]
    intro, marker, _ = DOC.read_text().partition(MARKER)
    require(marker, "missing measured results heading")
    outputs = {CSV: csv_text(rows), DOC: intro + marker + render(rows, hosts)}
    if args.import_dir:
        ARCHIVE.write_bytes(gzip.compress(json.dumps(data, separators=(",", ":")).encode(), mtime=0))
    for path, content in outputs.items():
        if args.check:
            require(path.read_text() == content, f"stale {path.name}")
        else:
            path.write_text(content)
    print(f"{len(rows)} ownership comparisons across {len(hosts)} hosts")


if __name__ == "__main__":
    main()
