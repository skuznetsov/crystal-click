#!/usr/bin/env python3
"""Validate and summarize the numeric Wide A/B runs and real loopback server checks."""
import argparse
import csv
from dataclasses import asdict
from datetime import datetime
import gzip
from io import StringIO
import json
from pathlib import Path
import re
from statistics import median

import benchmark_wide_rowbinary as experiment
import mergetree_rowbinary_server as http
from mergetree_types import SOURCE_REVISIONS, REGISTRY, fingerprint, numeric, require
from report_mergetree_types import CAMPAIGNS, NUMERIC_KEYS, NUMERIC_ARCHIVE, ROOT, quantiles

DIRECTORY = ROOT / "benchmarks/mergetree_types"
ARCHIVE = DIRECTORY / "wide-rowbinary.json.gz"
DOC = ROOT / "docs/mergetree-wide-rowbinary.md"
MARKER = "## Measured results\n"
VERSIONS = {"26.12": "26.12.3.7", "27.1": "27.1.1.2425"}
OFFICIAL = {"26.12": "0d6d6687454bc41200e042634eb386d1bb6313fc",
            "27.1": "dc798493df4fcd61e9c13a697366dfb1f3fdb331"}
CELLS = [(host, source, rows) for host, source in CAMPAIGNS for rows, _ in experiment.SHAPES]
IDENTITY = ("sql_type", "definition", "files_sha256", "oracle", "bytes")


def sha(value):
    return isinstance(value, str) and re.fullmatch("[0-9a-f]{64}", value) is not None


def validate_cell(cell, index, samples, rows):
    key = NUMERIC_KEYS[index]
    require(cell["key"] == key and cell["sql_type"] == REGISTRY[key].sql_type
            and cell["definition"] == fingerprint(asdict(REGISTRY[key]))
            and cell["bytes"] == rows * http.CASES[key][1]
            and sha(cell["files_sha256"]) and sha(cell["oracle"]), "invalid numeric witness")
    require(cell["controls"] == experiment.CONTROLS and len(cell["rounds"]) == 6, "missing controls or rounds")
    for i, group in enumerate(cell["rounds"]):
        require(group["order"] == experiment.process_order(i + index), "wrong process order")
        for arm in experiment.ARMS:
            require(len(group[arm]) == samples, "unexpected scan count")
            for j, sample in enumerate(group[arm]):
                if arm == "cpp":
                    experiment.check_writer(sample, j)
                else:
                    numeric(sample, ("read_ns", "write_ns", "scan_ns", "open_ns"), ("allocated_bytes", "gc_cycles"))
                    require(sample["scan_ns"] == sample["read_ns"] + sample["write_ns"], "invalid scan interval")


def validate(data, check_source=False):
    require(data["format"] == 1 and len(data["runs"]) == len(CELLS), "incomplete archive")
    original = json.loads(gzip.decompress(NUMERIC_ARCHIVE.read_bytes()))["runs"][0]
    witnesses = {(original["rows"], r["key"]): tuple(r[k] for k in IDENTITY) for r in original["results"]}
    require(len(witnesses) == len(NUMERIC_KEYS), "incomplete S9 reference")
    common = {}
    for (host, source, rows), pair in zip(CELLS, data["runs"]):
        direct, server = pair["direct"], http.validate_report(pair["http"])
        require(direct["format"] == 1 and direct["source"] == source and direct["revision"] == SOURCE_REVISIONS[source]
                and direct["host"]["platform"] == host and server["host"] == direct["host"]
                and all(direct["host"][k] for k in ("cpu", "os", "python")), "unexpected host or source")
        require(datetime.fromisoformat(direct["finished"]) >= datetime.fromisoformat(direct["started"]),
                "reversed measurement")
        require(direct["rows"] == server["rows"] == rows and (rows, direct["granularity"]) in experiment.SHAPES
                and direct["generator"] == original["generator"]
                and direct["generator_sha256"] == original["generator_sha256"], "fixture geometry or generator differs")
        require(direct["baseline"] == experiment.BASELINE and direct["baseline_src"] == experiment.BASELINE_SRC
                and sha(direct["candidate_src"]) and direct["candidate_src"] != direct["baseline_src"]
                and sha(direct["measurement_sha256"]), "invalid sources")
        require(len(direct["results"]) == len(NUMERIC_KEYS) and server["cases"] == NUMERIC_KEYS
                and server["server_version"] == VERSIONS[source] and server["server_revision"] == OFFICIAL[source], "wrong server or cases")
        binaries = direct["binaries"]
        require(set(binaries) == set(experiment.ARMS) and all(sha(v) for v in binaries.values())
                and len(set(binaries.values())) == len(binaries), "invalid binaries")
        experiment.verify(direct["builds"], host, direct["candidate_src"], binaries)
        numeric(direct, ("samples", "warmups"))
        require((direct["samples"], direct["warmups"], server["samples"], server["warmups"]) == (12, 6, 40, 6),
                "unexpected sampling protocol")
        for k, v in [("sdk", direct["candidate_src"]), ("suite", direct["measurement_sha256"]),
                     (host, direct["host"]), ((host, source), [binaries["cpp"], server["server_sha256"]]),
                     ((host, "builds"), direct["builds"])]:
            require(common.setdefault(k, v) == v, f"mismatched campaign setting {k}")
        for index, cell in enumerate(direct["results"]):
            validate_cell(cell, index, direct["samples"], rows)
            key = cell["key"]
            identity = tuple(cell[k] for k in IDENTITY)
            require(witnesses.setdefault((rows, key), identity) == identity, "part or oracle changed")
            real = server["results"][key]
            require(real["oracle_sha256"] == cell["oracle"] and real["files_sha256"] == cell["files_sha256"],
                    "HTTP inputs differ")
    if check_source:
        require(common["sdk"] == experiment.sources(ROOT) and common["suite"] == experiment.measurement_source(),
                "measured SDK or benchmark sources changed")


def metric(out, name, values):
    p50, p95 = quantiles(list(values))
    out[name + "_p50"], out[name + "_p95"] = p50, p95


def describe(pair, cell):
    direct, server = pair["direct"], pair["http"]
    out = dict(host=direct["host"]["platform"], source=direct["source"], server=server["server_version"],
               rows=direct["rows"], granularity=direct["granularity"], sql_type=cell["sql_type"],
               rowbinary_bytes=cell["bytes"], scans=6 * direct["samples"], http_pairs=server["samples"])
    for arm in experiment.ARMS:
        scans = [sample for group in cell["rounds"] for sample in group[arm]]
        if arm == "cpp":
            for key in ("read_ns", "prepare_ns"):
                metric(out, "cpp_" + key, (s[key] for s in scans))
            for writer in ("server", "per_value", "bulk"):
                metric(out, writer + "_ns", (s["write_comparison"][writer + "_ns"] for s in scans))
                metric(out, "cpp_" + writer + "_scan_ns",
                       (s["read_ns"] + s["write_comparison"][writer + "_ns"] for s in scans))
            metric(out, "server_minus_bulk_ns",
                   (s["write_comparison"]["server_ns"] - s["write_comparison"]["bulk_ns"] for s in scans))
        else:
            for key in ("read_ns", "write_ns", "scan_ns", "open_ns", "allocated_bytes"):
                metric(out, arm + "_" + key, (s[key] for s in scans))
            out[arm + "_gc_cycles"] = sum(s["gc_cycles"] for s in scans)
    for arm in experiment.READERS:
        out[arm + "_round_wins"] = sum(
            median(s["scan_ns"] for s in g[arm + "_before"]) > median(s["scan_ns"] for s in g[arm + "_after"])
            for g in cell["rounds"])
    pairs = server["results"][cell["key"]]["samples"][server["warmups"]:]
    for clock in ("server_ns", "wall_ns"):
        for fmt in ("RowBinary", "Null"):
            metric(out, "http_" + fmt.lower() + "_" + clock, (p[fmt][clock] for p in pairs))
        metric(out, "http_paired_delta_" + clock, (p["RowBinary"][clock] - p["Null"][clock] for p in pairs))
    return out


def csv_text(rows):
    out = StringIO()
    writer = csv.DictWriter(out, fieldnames=list(rows[0]), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)
    return out.getvalue()


def ratio(row, arm, key="scan_ns", quantile="p50"):
    return row[f"{arm}_before_{key}_{quantile}"] / row[f"{arm}_after_{key}_{quantile}"]


def time_pair(row, field):
    return " / ".join(f"{row[field + '_' + q] / 1000:,.1f}" for q in ("p50", "p95"))


def render(rows):
    lines = ["", "Each row summarizes ten types. Speedups are medians of the ten before/after",
             "p50 ratios for a full scan. Values above 1 favor the new build. The two",
             "win counts compare scan p50 and p95 separately. The final column counts",
             "types where the new typed read alone had a lower p50 than C++ readRows.", "",
             "| Platform | Source | Rows | Typed | Typed wins | Generic | Generic wins | Typed read wins |",
             "|---|---|---|---|---|---|---|---|"]
    for host, source, count in CELLS:
        group = [r for r in rows if (r["host"], r["source"], r["rows"]) == (host, source, count)]
        fields = [host, source, f"{count:,}"]
        for arm in experiment.READERS:
            fields.append(f"{median(ratio(r, arm) for r in group):.2f}×")
            fields.append(" / ".join(str(sum(ratio(r, arm, quantile=q) > 1 for r in group)) for q in ("p50", "p95")))
        fields.append(str(sum(r["typed_after_read_ns_p50"] < r["cpp_read_ns_p50"] for r in group)))
        lines.append("| " + " | ".join(fields) + " |")
    lines.extend(["", "### UInt64 scan and allocation costs", "",
                  "Time is p50 / p95 in µs, including output. Allocation is median bytes per",
                  "row before → after inside a scan. The CSV includes separate open, read,",
                  "write and GC measurements, plus wins across the six process rounds.", "",
                  "| Platform | Source | Rows | Path | Before | After | Bytes per row |",
                  "|---|---|---|---|---|---|---|"])
    for row in rows:
        if row["sql_type"] != "UInt64":
            continue
        for arm in experiment.READERS:
            alloc = " → ".join(f"{row[arm + '_' + build + '_allocated_bytes_p50'] / row['rows']:.1f}"
                               for build in ("before", "after"))
            lines.append(f"| {row['host']} | {row['source']} | {row['rows']:,} | {arm} | "
                         f"{time_pair(row, arm + '_before_scan_ns')} | {time_pair(row, arm + '_after_scan_ns')} | {alloc} |")
    lines.extend(["", "### UInt64 on ClickHouse", "",
                  "Times are p50 / p95 in µs. Only the first three writer columns measure",
                  "serialization on materialized blocks. HTTP Δ is the median of paired",
                  "RowBinary minus Null server times, in µs. The CSV also has wall times.", "",
                  "| Platform | Source | Rows | Formatter | Per value | Bulk | HTTP RowBinary | HTTP Null | HTTP Δ |",
                  "|---|---|---|---|---|---|---|---|---|"])
    for row in rows:
        if row["sql_type"] == "UInt64":
            times = " | ".join(time_pair(row, k + "_ns") for k in
                               ("server", "per_value", "bulk", "http_rowbinary_server", "http_null_server"))
            lines.append(f"| {row['host']} | {row['source']} | {row['rows']:,} | {times} | "
                         f"{row['http_paired_delta_server_ns_p50'] / 1000:,.1f} |")
    lines.extend(["", "### 27.1 by type at 65,536 rows", "",
                  "Read p50 excludes writing. The typed and generic columns show before/after",
                  "scan ratios at p50 / p95. Ratios below 1 indicate regressions. GC counts",
                  "are cycles inside all 72 generic scans before → after. The last two",
                  "columns show writer-only p50. All times are in µs.", "",
                  "| Platform | Type | Typed read | C++ read | Typed p50 / p95 | Generic p50 / p95 | Generic GC | Formatter | Bulk |",
                  "|---|---|---|---|---|---|---|---|---|"])
    for row in rows:
        if row["source"] != "27.1" or row["rows"] != 65536:
            continue
        fields = [row["host"], row["sql_type"]]
        fields += [f"{row[k + '_read_ns_p50'] / 1000:,.1f}" for k in ("typed_after", "cpp")]
        fields += [" / ".join(f"{ratio(row, arm, quantile=q):.2f}×" for q in ("p50", "p95"))
                   for arm in experiment.READERS]
        fields.append(f"{row['generic_before_gc_cycles']} → {row['generic_after_gc_cycles']}")
        fields += [f"{row[k + '_ns_p50'] / 1000:,.1f}" for k in ("server", "bulk")]
        lines.append("| " + " | ".join(fields) + " |")
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--import-dir", type=Path, help="directory with direct- and http-HOST-SOURCE-ROWS.json")
    mode.add_argument("--check", action="store_true", help="recompute tables offline")
    parser.add_argument("--check-source", action="store_true", help="also require the measured code")
    args = parser.parse_args()
    if args.import_dir:
        data = dict(format=1, runs=[{kind: json.loads((args.import_dir / f"{kind}-{h}-{v}-{n}.json").read_text())
                                    for kind in ("direct", "http")} for h, v, n in CELLS])
    else:
        data = json.loads(gzip.decompress(ARCHIVE.read_bytes()))
    validate(data, args.check_source or bool(args.import_dir))
    rows = [describe(pair, cell) for pair in data["runs"] for cell in pair["direct"]["results"]]
    intro, marker, _ = DOC.read_text().partition(MARKER)
    require(marker, "missing results heading")
    outputs = {DIRECTORY / "wide-rowbinary.csv": csv_text(rows), DOC: intro + marker + render(rows)}
    if args.import_dir:
        ARCHIVE.write_bytes(gzip.compress(json.dumps(data, separators=(",", ":")).encode(), mtime=0))
    for path, text in outputs.items():
        if args.check:
            require(path.read_text() == text, f"stale {path.name}")
        else:
            path.write_text(text)
    print(f"{len(CELLS)} matched campaigns, {len(rows)} Wide comparisons, {sum(r['http_pairs'] for r in rows)} HTTP pairs")


if __name__ == "__main__":
    main()
