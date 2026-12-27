#!/usr/bin/env python3
"""Validate the four S9 campaigns and derive comparable per-type tables."""
import argparse
import csv
from dataclasses import asdict
from datetime import datetime
import gzip
import io
import json
import math
from pathlib import Path
import re
from statistics import median

from mergetree_types import (HOSTS, LAYOUTS, REGISTRY, SOURCE_REVISIONS, benchmark_fingerprint,
                             check_counts, digest, fingerprint, numeric, require)

ROOT = Path(__file__).resolve().parents[1]
ARCHIVE = ROOT / "benchmarks/mergetree_types"
CAMPAIGNS = [(host, source) for host in ("linux-x86_64", "macos-arm64") for source in SOURCE_REVISIONS]
CONTROLS = ["native.checksum", "native.oracle", "crystal.checksum", "crystal.oracle"]
IDENTITY = ("sql_type", "definition", "files_sha256", "oracle", "bytes", "reader")
SHAPE = ("generator", "generator_sha256", "rows", "granularity", "pairs", "samples", "warmups", "benchmark_sha256")
NUMERIC_KEYS = ["uint8", "uint16", "uint32", "uint64", "int8", "int16", "int32", "int64", "float32", "float64"]
NUMERIC_SOURCE = ROOT / "benchmarks/mergetree_wide_numeric.cr"
NUMERIC_ARCHIVE = ARCHIVE / "wide-numeric.json.gz"
PRIMARY_READERS = {
    "wide_binary_bulk", "wide_object", "wide_recursive_json", "wide_dynamic",
    "compact_recursive_json", "compact_dynamic", "compact_qbit_bulk", "compact_aggregate_bulk",
    "compact_columnar", "compact_binary_bulk", "compact_normalized_bulk",
}


def validate_run(run, *, full=True):
    source, host = run["source"], run["host"]["platform"]
    require((host, source) in CAMPAIGNS and run["revision"] == SOURCE_REVISIONS[source], "unexpected build")
    require(run["format"] == 1 and not run["failures"], "incomplete report")
    require(datetime.fromisoformat(run["finished"]) >= datetime.fromisoformat(run["started"]), "reversed run")
    require(all(run["host"][key] for key in ("cpu", "os", "python")), "missing host details")
    for field in ("benchmark_sha256", "cpp_sha256", "crystal_sha256", "generator_sha256"):
        require(re.fullmatch("[0-9a-f]{64}", run[field]), f"invalid {field}")
    check_counts(run["rows"], run["granularity"])
    numeric(run, ("rows", "granularity", "pairs", "samples"), ("warmups",))
    keys, layouts = run["cases"], run["layouts"]
    require(keys and layouts and len(keys) == len(set(keys)) and set(keys) <= REGISTRY.keys()
            and len(layouts) == len(set(layouts)) and set(layouts) <= set(LAYOUTS), "invalid case roster")
    if full:
        require(keys == list(REGISTRY) and layouts == list(LAYOUTS), "incomplete case roster")
        require(run["pairs"] % 2 == 0 and run["samples"] * run["pairs"] >= 20 and run["warmups"] > 0,
                "insufficient or unbalanced measurement")
    expected = [(key, layout) for key in keys for layout in layouts]
    require([(r["key"], r["layout"]) for r in run["results"]] == expected, "missing, duplicate or reordered cell")
    oracles = {}
    for index, row in enumerate(run["results"]):
        case = REGISTRY[row["key"]]
        require(row["definition"] == fingerprint(asdict(case)) and row["sql_type"] == case.sql_type,
                f"changed type witness {case.key}")
        require(row["controls"] == CONTROLS and row["reader"].startswith(row["layout"] + "_"),
                "invalid reader or negative controls")
        if full:
            require(row["reader"] in PRIMARY_READERS, "unexpected primary reader")
        require(all(re.fullmatch("[0-9a-f]{64}", row[k]) for k in ("files_sha256", "oracle")), "invalid digest")
        require(oracles.setdefault(case.key, row["oracle"]) == row["oracle"], "oracle differs by layout")
        numeric(row, ("bytes",))
        require(row["order"] == [("crystal", "native")[(index + i) % 2] for i in range(run["pairs"])],
                "invalid process order")
        for arm in ("crystal", "native"):
            require(len(row[arm]) == run["samples"] * run["pairs"], "unexpected sample count")
            for item in row[arm]:
                numeric(item, ("read_ns", "write_ns"))
                if arm == "crystal":
                    numeric(item, ("open_ns", "scan_ns"), ("allocated_bytes", "gc_cycles"))
                    require(item["scan_ns"] == item["read_ns"] + item["write_ns"], "inconsistent scan time")
                else:
                    numeric(item, ("prepare_ns",))
    return host, source


def aligned(runs, *, full=True):
    by_campaign = {}
    first = runs[0]
    for run in runs:
        campaign = validate_run(run, full=full)
        require(campaign not in by_campaign, "duplicate campaign")
        by_campaign[campaign] = run
        require(all(run[k] == first[k] for k in (*SHAPE, "cases", "layouts")), "campaign inputs differ")
        for original, current in zip(first["results"], run["results"]):
            require(all(original[k] == current[k] for k in IDENTITY), f"unmatched fixture {current['key']}")
    require(set(by_campaign) == set(CAMPAIGNS), "missing platform or source")
    for host in HOSTS.values():
        group = [run for (platform, _), run in by_campaign.items() if platform == host]
        require(all(r["host"] == group[0]["host"] and r["crystal_sha256"] == group[0]["crystal_sha256"]
                    for r in group), "host or Crystal executable changed")
        require(len({r["cpp_sha256"] for r in group}) == len(group), "identical C++ binaries for different pins")
    return by_campaign


def match_numeric(campaigns, runs):
    """Keep the typed control separate while requiring the same work and native binary."""
    controls = aligned(runs, full=False)
    for campaign, run in controls.items():
        primary = campaigns[campaign]
        require(run["cases"] == NUMERIC_KEYS and run["layouts"] == ["wide"], "wrong numeric roster")
        require(all(run[k] == primary[k] for k in (*SHAPE, "host", "cpp_sha256")), "numeric setup differs")
        require(run["crystal_sha256"] != primary["crystal_sha256"], "expected a separate numeric executable")
        wide = {r["key"]: r for r in primary["results"] if r["layout"] == "wide"}
        for row in run["results"]:
            require(row["reader"] == "wide_numeric", "unexpected numeric reader")
            require(all(row[k] == wide[row["key"]][k] for k in IDENTITY if k != "reader"),
                    f"numeric control uses different inputs for {row['key']}")
    return controls


def quantiles(data):
    return median(data), sorted(data)[math.ceil(.95 * len(data)) - 1]


def describe(run, row):
    result = {k: row[k] for k in ("key", "sql_type", "layout", "reader")}
    result.update(platform=run["host"]["platform"], source=run["source"], rows=run["rows"],
                  rowbinary_bytes=row["bytes"])
    for arm in ("crystal", "native"):
        samples = row[arm]
        setup = "open_ns" if arm == "crystal" else "prepare_ns"
        for kind in (setup, "read_ns", "write_ns", "total_ns"):
            values = [x["read_ns"] + x["write_ns"] if kind == "total_ns" else x[kind] for x in samples]
            p50, p95 = quantiles(values)
            result[f"{arm}_{kind}_p50"] = p50
            result[f"{arm}_{kind}_p95"] = p95
        seconds = result[f"{arm}_total_ns_p50"] / 1e9
        result[f"{arm}_rows_per_s"] = round(run["rows"] / seconds)
        result[f"{arm}_output_mib_per_s"] = round(row["bytes"] / (1024 ** 2 * seconds), 3)
    def pair_total(arm, offset):
        batch = row[arm][offset:offset + run["samples"]]
        return median(s["read_ns"] + s["write_ns"] for s in batch)

    result["pairs"] = run["pairs"]
    result["crystal_lower_total_pairs"] = sum(
        pair_total("crystal", i) < pair_total("native", i)
        for i in range(0, run["pairs"] * run["samples"], run["samples"])
    )
    for phase in ("read", "total"):
        result[f"ch_over_cc_{phase}"] = (result[f"native_{phase}_ns_p50"] / result[f"crystal_{phase}_ns_p50"])
    result["crystal_allocated_bytes_per_row_p50"] = median(s["allocated_bytes"] for s in row["crystal"]) / run["rows"]
    result["crystal_gc_cycles_sum"] = sum(s["gc_cycles"] for s in row["crystal"])
    return result


def tables(campaigns, controls):
    data = {c: {(r["key"], r["layout"]): describe(campaigns[c], r) for r in campaigns[c]["results"]}
            for c in CAMPAIGNS}
    typed = {c: {r["key"]: describe(controls[c], r) for r in controls[c]["results"]} for c in CAMPAIGNS}
    buffer = io.StringIO()
    writer = csv.DictWriter(buffer, fieldnames=list(next(iter(data[CAMPAIGNS[0]].values()))), lineterminator="\n")
    writer.writeheader()
    for campaign in CAMPAIGNS:
        for record in (*data[campaign].values(), *typed[campaign].values()):
            writer.writerow({k: round(v, 6) if type(v) is float else v for k, v in record.items()})
    lines = [
        "## Results by platform and reader",
        "",
        "Read and combined counts use the number of cases with a lower CrystalClick median.",
        "The **Both percentiles** column requires lower combined times at p50 and p95.",
        "The **All pairs** column counts cases with a lower combined median in every process pair.",
        "The two rightmost columns show the smallest and largest **ClickHouse / CrystalClick** ratios",
        "for the combined interval. Ratios above 1 favor CrystalClick. The counts include close calls.",
        "",
        "| Host | ClickHouse | Part | Read | Read + write | Both percentiles | All pairs | Lowest ratio | Highest ratio |",
        "|---|---|---|---:|---:|---:|---:|---|---|",
    ]
    for campaign in CAMPAIGNS:
        for layout in LAYOUTS:
            group = [r for r in data[campaign].values() if r["layout"] == layout]
            wins = [sum(r[f"ch_over_cc_{phase}"] > 1 for r in group) for phase in ("read", "total")]
            both = sum(r["ch_over_cc_total"] > 1 and r["crystal_total_ns_p95"] < r["native_total_ns_p95"]
                       for r in group)
            stable = sum(r["crystal_lower_total_pairs"] == r["pairs"] for r in group)
            ordered = sorted(group, key=lambda r: r["ch_over_cc_total"])
            extremes = [f"`{r['key']}` {r['ch_over_cc_total']:.3f}×" for r in (ordered[0], ordered[-1])]
            lines.append(f"| {campaign[0]} | {campaign[1]} | {layout.title()} | {wins[0]}/{len(group)} | "
                         f"{wins[1]}/{len(group)} | {both}/{len(group)} | {stable}/{len(group)} | {extremes[0]} | {extremes[1]} |")
    lines.extend(["", "## Selected latencies", "",
                  "The 27.1 times are **p50 / p95 in µs** for a complete read and buffered write.",
                  "B/row is the median Crystal heap allocation per input row. GC counts collections",
                  "during the recorded Crystal scans. The full CSV covers both revisions.", "",
                  "| Host | Part | Type | ClickHouse µs | CrystalClick µs | B/row | GC |",
                  "|---|---|---|---:|---:|---:|---:|"])
    for campaign in (c for c in CAMPAIGNS if c[1] == "27.1"):
        group = data[campaign]
        records = [group["uint64", "wide"], typed[campaign]["uint64"]]
        records.extend(group[key, "compact"] for key in ("uint8", "uint64", "string", "nested", "aggregate_min"))
        for record in records:
            name = "Wide typed" if record["reader"] == "wide_numeric" else record["layout"].title()
            cells = [f"{record[arm + '_total_ns_p50'] / 1000:,.1f} / {record[arm + '_total_ns_p95'] / 1000:,.1f}"
                     for arm in ("native", "crystal")]
            lines.append(f"| {campaign[0]} | {name} | `{record['sql_type']}` | {cells[0]} | {cells[1]} | "
                         f"{record['crystal_allocated_bytes_per_row_p50']:,.1f} | {record['crystal_gc_cycles_sum']} |")
    lines.extend(["", "## Wide numeric control", "",
                  "Each cell shows **ClickHouse / typed CrystalClick** for read and combined medians, then",
                  "**generic / typed CrystalClick** for the combined median. The last ratio compares",
                  "separate Crystal runs on identical inputs. The CSV marks these controls as `wide_numeric`.",
                  "", "| SQL type | Linux 26.12 | Linux 27.1 | macOS 26.12 | macOS 27.1 |",
                  "|---|---:|---:|---:|---:|"])
    for key in NUMERIC_KEYS:
        cells = []
        for c in CAMPAIGNS:
            r = typed[c][key]
            reduction = data[c][key, "wide"]["crystal_total_ns_p50"] / r["crystal_total_ns_p50"]
            cells.append(f"{r['ch_over_cc_read']:.3f} / {r['ch_over_cc_total']:.3f} · {reduction:.1f}×")
        lines.append(f"| `{typed[CAMPAIGNS[0]][key]['sql_type']}` | " + " | ".join(cells) + " |")
    for layout in LAYOUTS:
        lines.extend(["", f"## {layout.title()} per type", "",
                      "Each cell gives the **read / combined** median ratios, in that order. Both ratios divide",
                      "ClickHouse time by CrystalClick time. The CSV includes absolute p50 and p95 values in ns.",
                      "", "| SQL type | Linux 26.12 | Linux 27.1 | macOS 26.12 | macOS 27.1 |",
                      "|---|---:|---:|---:|---:|"])
        for key in campaigns[CAMPAIGNS[0]]["cases"]:
            records = [data[c][key, layout] for c in CAMPAIGNS]
            cells = [f"{r['ch_over_cc_read']:.3f} / {r['ch_over_cc_total']:.3f}" for r in records]
            lines.append(f"| `{records[0]['sql_type']}` | " + " | ".join(cells) + " |")
    return buffer.getvalue(), "\n".join(lines) + "\n"


def archive_path(campaign):
    return ARCHIVE / ("-".join(campaign) + ".json.gz")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--import-runs", nargs=4, type=Path, metavar="RUN", help="archive four run.json files with sibling numeric.json controls")
    parser.add_argument("--check", action="store_true", help="verify committed tables without changing them")
    parser.add_argument("--check-source", action="store_true", help="also compare the measured SDK and harness sources")
    args = parser.parse_args()
    if args.check and args.import_runs:
        parser.error("choose --check or --import-runs")
    if args.import_runs:
        runs = [json.loads(p.read_bytes()) for p in args.import_runs]
        extra = dict(source_sha256=digest(NUMERIC_SOURCE),
                     runs=[json.loads(p.with_name("numeric.json").read_bytes()) for p in args.import_runs])
    else:
        runs = [json.loads(gzip.decompress(archive_path(c).read_bytes())) for c in CAMPAIGNS]
        require([(r["host"]["platform"], r["source"]) for r in runs] == CAMPAIGNS,
                "wrong campaign file name")
        extra = json.loads(gzip.decompress(NUMERIC_ARCHIVE.read_bytes()))
    campaigns = aligned(runs)
    controls = match_numeric(campaigns, extra["runs"])
    require(re.fullmatch("[0-9a-f]{64}", extra["source_sha256"]), "invalid numeric source digest")
    if args.check_source or args.import_runs:
        require(runs[0]["benchmark_sha256"] == benchmark_fingerprint(), "measured source differs from checkout")
        require(extra["source_sha256"] == digest(NUMERIC_SOURCE), "numeric source differs from checkout")
    csv_text, md = tables(campaigns, controls)
    doc = ROOT / "docs/mergetree-types.md"
    head, separator, _ = doc.read_text().partition("<!-- generated results -->\n")
    require(separator, "missing results marker")
    outputs = {ARCHIVE / "summary.csv": csv_text, doc: head + separator + "\n" + md}
    if args.import_runs:
        ARCHIVE.mkdir(parents=True, exist_ok=True)
        for campaign, report in campaigns.items():
            data = json.dumps(report, separators=(",", ":")).encode()
            archive_path(campaign).write_bytes(gzip.compress(data, mtime=0))
        extra["runs"] = [controls[c] for c in CAMPAIGNS]
        NUMERIC_ARCHIVE.write_bytes(gzip.compress(json.dumps(extra, separators=(",", ":")).encode(), mtime=0))
    for path, text in outputs.items():
        if args.check:
            require(path.read_text() == text, f"stale table in {path.name}")
        else:
            path.write_text(text)
    print(f"{len(campaigns)} campaigns, {sum(len(r['results']) for r in runs)} matched comparisons, "
          f"{sum(len(r['results']) for r in controls.values())} numeric controls")


if __name__ == "__main__":
    main()
