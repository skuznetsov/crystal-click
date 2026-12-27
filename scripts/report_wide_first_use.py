#!/usr/bin/env python3
"""Validate native and SQL evidence and regenerate the Wide first-use report."""
import argparse
import csv
import gzip
from io import StringIO
import json
import math
from pathlib import Path
from statistics import median

import benchmark_wide_first_use as bench
import benchmark_wide_server_cache as sql
import benchmark_wide_match_copy as match_copy
import mergetree_rowbinary_server as http
import wide_lz4_compare as lz4
from mergetree_types import SOURCE_REVISIONS, digest, require
from report_mergetree_types import CAMPAIGNS, NUMERIC_KEYS, ROOT, quantiles
import report_wide_ownership as prior
from report_wide_rowbinary import MARKER, sha

ARCHIVE = prior.DIRECTORY / "wide-first-use.json.gz"
CSV = ARCHIVE.with_suffix("").with_suffix(".csv")
DOC = ROOT / "docs/mergetree-wide-first-use.md"
HOSTS = prior.HOSTS
SERVER = ("server_version", "server_revision", "server_sha256")
IDENTITY = ("files_sha256", "oracle", "bytes")
LABELS = {"linux-x86_64": "Linux", "macos-arm64": "macOS"}


def load(directory):
    def read(name):
        return json.loads((directory / (name + ".json")).read_text())

    data = {"format": 1, "hosts": {}}
    for host in HOSTS:
        item = data["hosts"][host] = {k: read(f"{k}-{host}") for k in ("sdk", "match")}
        item["lz4"] = [json.loads(line) for line in (directory / f"lz4-{host}.jsonl").read_text().splitlines()]
        for series in SOURCE_REVISIONS:
            item[series] = {k: read(f"{k}-{host}-{series}") for k in ("cache", "http", "sql")}
    return data


def same(left, right, fields, reason):
    require(all(left[k] == right[k] for k in fields), reason)


def validate(data, current=False, original=True):
    require(data["format"] == 1 and set(data["hosts"]) == set(HOSTS), "missing host")
    history = json.loads(gzip.decompress(prior.ARCHIVE.read_bytes()))
    refs = {(p["direct"]["host"]["platform"], p["direct"]["source"]): p for p in history["runs"]}
    shared = {}

    def consistent(key, value):
        require(sha(value) and shared.setdefault(key, value) == value, f"different {key} hashes")

    def executable(run, keys, kind):
        require(set(run["binaries"]) == set(keys) and all(map(sha, run["binaries"].values()))
                and len(set(run["binaries"].values())) == len(keys), "wrong binary pair")
        consistent(kind, run["script"])
        if current:
            expect = match_copy.measurement() if kind == "match" else bench.measurement(kind)
            require(run["script"] == expect, "measurement code changed")

    for host in HOSTS:
        group = data["hosts"][host]
        sdk, pair = group["sdk"], group["match"]
        require(sdk["kind"] == "sdk" and sdk["host"]["platform"] == host, "wrong SDK host")
        executable(sdk, bench.SDK, "sdk")
        bench.check_builds(sdk["builds"], sdk["binaries"], host)
        consistent("SDK", sdk["builds"]["after"]["sdk_sha256"])
        consistent("probe", sdk["builds"]["after"]["probe_sha256"])
        consistent("generator", sdk["generator"])
        if current:
            require(sdk["builds"]["after"]["sdk_sha256"] == bench.sources(ROOT)
                    and sdk["builds"]["after"]["probe_sha256"] == digest(bench.ownership.PROBE),
                    "candidate source changed")
        require([c["key"] for c in sdk["results"]] == NUMERIC_KEYS, "incomplete type matrix")
        cells = {c["key"]: c for c in sdk["results"]}
        for cell in cells.values():
            bench.validate_cell("sdk", cell)
        executable(pair, match_copy.ARMS, "match")
        match_copy.validate(pair)
        same(pair, sdk, ("host", "fixtures"), "different intervention host or fixture")
        same(pair, cells["uint64"], IDENTITY, "wrong decoder part")
        meta = group["lz4"][0]
        consistent("decoder", meta["script"])
        require(meta["shapes"] == shared.setdefault("shapes", meta["shapes"]), "different LZ4 inputs")
        validate_lz4(group["lz4"], sdk, current)
        for series in SOURCE_REVISIONS:
            old = refs[host, series]
            ref = old["direct"]
            item = group[series]
            direct, logged = item["cache"], sql.validate(item["sql"])
            server = http.validate_report(item["http"])
            for run in (direct, server, logged):
                require(run["host"] == sdk["host"], "host mismatch")
            for run in (server, logged):
                same(run, old["http"], SERVER, "wrong official build")
            consistent("SQL", logged["script"])
            if current:
                require(logged["script"] == digest(Path(sql.__file__)), "SQL runner changed")
            require(server["cases"] == NUMERIC_KEYS and (server["rows"], server["warmups"], server["samples"])
                    == (bench.ROWS, 2, 6), "wrong server cases or samples")
            require(direct["kind"] == "cache" and direct["source"] == series
                    and direct["revision"] == SOURCE_REVISIONS[series], "wrong direct build")
            executable(direct, ("original", "cache"), "cache")
            same(direct, sdk, ("fixtures", "generator"), "different fixture set")
            consistent("manifest", sdk["fixtures"])
            if original:
                require(sdk["fixtures"] == ref["fixtures_sha256"] and sdk["generator"] == ref["generator_sha256"]
                        and sdk["binaries"]["before"] == ref["binaries"]["crystal"]
                        and direct["binaries"]["original"] == ref["binaries"]["cpp"], "changed baseline")
            for ref_cell in ref["results"]:
                key = ref_cell["key"]
                cell, official = cells[key], server["results"][key]
                same(cell, ref_cell, IDENTITY, "different files from ownership study")
                same(cell, official, ("files_sha256", "sql_type", "bytes"), "different server files")
                require(cell["oracle"] == official["oracle_sha256"], "different HTTP oracle")
            cell, = direct["results"]
            require(cell["key"] == "uint64" and cell["sql_type"] == "UInt64", "wrong cache fixture")
            same(cell, cells["uint64"], IDENTITY, "different cache part")
            same(logged, cell, ("files_sha256", "oracle"), "different SQL part")
            bench.validate_cell("cache", cell)


NATIVE = ("ch_custom", "ch_shortcopy", "ch_grow", "ch_both", "library")
CRYSTAL = ("crystal_exact", "crystal_disjoint_padded")


def validate_lz4(records, sdk, current):
    meta, *samples = records
    same(meta, sdk, ("host", "fixtures"), "different decoder host or fixtures")
    require(meta["format"] == 1 and meta["record"] == "meta" and meta["label"] == sdk["host"]["platform"]
            and meta["source_revision"] == SOURCE_REVISIONS["27.1"] and meta["rounds"] == 30
            and meta["iterations"] == 1000 and meta["types"] == list(lz4.VALUE_WIDTHS)
            and set(meta["shapes"]) == set(NUMERIC_KEYS) and len(samples) == 300, "wrong decoder matrix")
    require(set(meta["binaries"]) == {"native", "crystal"} and all(map(sha, meta["binaries"].values()))
            and len(set(meta["binaries"].values())) == 2, "wrong decoder binaries")
    if current:
        require(meta["script"] == lz4.source_hash(), "decoder probe changed")
    cells = {c["key"]: c for c in sdk["results"]}
    for pos, row in enumerate(samples):
        index, i = divmod(pos, meta["rounds"])
        key = meta["types"][index]
        cell, shape = cells[key], meta["shapes"][key]
        require(shape["bytes"] == shape["frames"] * 65536 == cell["bytes"] and sha(shape["sha256"])
                and 0 <= shape["one_eight_seven"] <= shape["eligible"] <= shape["matches"] - shape["long_count"]
                and 4 * shape["eligible"] <= shape["eligible_bytes"] <= 8 * shape["eligible"]
                and 0 <= 1024 * shape["long_count"] <= shape["long_bytes"] <= cell["bytes"] - shape["eligible_bytes"],
                "impossible match geometry")
        require(row["type"] == key and row["record"] == "pair" and row["round"] == i
                and row["oracle_sha256"] == cell["oracle"] and row["stream"] == lz4.VALUE_STREAM,
                "wrong decoder stream or round")
        step = -1 if i % 2 else 1
        order = [NATIVE[(i + j) % 5] for j in (0, 1, 4, 2, 3)]
        cpp, crystal = row["native"], row["crystal"]
        require(row["order"] == ["native", "crystal"][::step] and
                cpp["order"] == (order if i % 10 < 5 else order[::-1])
                and tuple(c["mode"] for c in crystal) == CRYSTAL[::step], "wrong decoder order")
        for result in [cpp, *crystal]:
            require(result["outputs_match_oracle"] is True and result["iterations"] == meta["iterations"]
                    and result["decoded_bytes"] == cell["bytes"] and result["frames"] == shape["frames"],
                    "unchecked decoder output")
        require(all(type(n) in (float, int) and math.isfinite(n) and n > 0 for n in timings(row).values()),
                "invalid decoder timing")


def timings(row):
    return {**{k: row["native"][k + "_ns_per_pass"] for k in NATIVE},
            **{c["mode"]: c["ns_per_pass"] for c in row["crystal"]}}


def check_streams(data, directory):
    """Reparse the exact value streams when the large, untracked fixtures are available."""
    for group in data["hosts"].values():
        meta = group["lz4"][0]
        require(digest(directory / "manifest.json") == meta["fixtures"], "wrong fixture manifest")
        for key, shape in meta["shapes"].items():
            stream, oracle, _ = lz4.find_case(directory, key)
            oracle_hash = digest(oracle)
            require(lz4.shape(stream) == shape and
                    all(r["oracle_sha256"] == oracle_hash for r in group["lz4"][1:] if r["type"] == key),
                    "stream geometry or oracle changed")


def summary(data):
    rows = []

    def add(series, study, sql_type, metric, groups, arms, reference, unit="us"):
        # Compute sums per scan first, then quantiles over all retained samples.
        scale = 1000 if unit == "us" else 1
        for arm in arms:
            baseline = reference(arm) if callable(reference) else reference
            samples = [n for g in groups for n in g[arm]]
            p50, p95 = quantiles(samples)
            saved = [median(g[baseline]) - median(g[arm]) for g in groups]
            compare = arm != baseline
            rows.append(dict(platform=host, source=series, study=study, sql_type=sql_type, metric=metric,
                             arm=arm, unit=unit, samples=len(samples), p50=round(p50 / scale, 6),
                             p95=round(p95 / scale, 6), reference=baseline if compare else "",
                             rounds=len(groups), wins=sum(n > 0 for n in saved) if compare else "",
                             median_paired_saving=round(median(saved) / scale, 6) if compare else ""))

    def direct(series, study, cell, arms, baseline, sdk=False):
        start = "open" if sdk else "prepare"
        metrics = {start: (start + "_ns",), "read": ("read_ns",),
                   start + "+read": (start + "_ns", "read_ns")}
        if sdk:
            metrics.update(iteration=("iteration_ns",), allocated=("iteration_bytes",))
        for name, fields in metrics.items():
            groups = [{a: [sum(s[k] for k in fields) for s in g[a]["samples"]] for a in arms}
                      for g in cell["rounds"]]
            add(series, study, cell.get("sql_type", "UInt64"), name, groups, arms, baseline,
                "bytes" if name == "allocated" else "us")

    for host in HOSTS:
        h = data["hosts"][host]
        for cell in h["sdk"]["results"]:
            direct("SDK", "sdk", cell, bench.SDK, "before", True)
            decodes = [{a: [n] for a, n in timings(r).items()} for r in h["lz4"][1:] if r["type"] == cell["key"]]
            add("27.1", "decoder", cell["sql_type"], "decode", decodes, NATIVE + CRYSTAL, "ch_custom")
        direct("27.1", "match", h["match"], match_copy.ARMS, "stock")
        for series in SOURCE_REVISIONS:
            item = h[series]
            direct(series, "cache", item["cache"]["results"][0], bench.CACHE, "null")
            for field in ("server", "wall"):
                samples = [{arm: [s[field + "_ns"]] for arm, s in g.items()}
                           for g in item["sql"]["rounds"][sql.WARMUPS:]]
                add(series, "sql", "UInt64", field, samples, sql.ARMS, lambda a: a.replace("hit_", "miss_"))
    return rows


def csv_text(rows):
    output = StringIO()
    writer = csv.DictWriter(output, fieldnames=rows[0], lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)
    return output.getvalue()


def render(rows, shapes):
    lookup = {(r["platform"], r["source"], r["study"], r["sql_type"], r["metric"], r["arm"]): r for r in rows}
    out = ["", "All times below are **µs**. Slashes separate p50 and p95. Wins compare round medians."]

    def table(heading, columns):
        out.extend(["", "### " + heading, "", "| " + " | ".join(columns) + " |",
                    "|---|" + "---:|" * (len(columns) - 1)])

    def write(*values):
        out.append("| " + " | ".join(map(str, values)) + " |")

    def cell(study, metric, arm, kind="both"):
        r = lookup[host, series, study, name, metric, arm]
        if kind == "wins":
            return f"{r['wins']} of {r['rounds']}"
        if kind == "p50":
            return f"{r['p50']:.3f}"
        return f"{r['p50']:.2f} / {r['p95']:.2f}"

    table("Mark cache and first read", ["Host and source", "Original", "Null", "Miss", "Hit", "Hit wins vs null"])
    name = "UInt64"
    for host, series in CAMPAIGNS:
        write(LABELS[host] + " " + series, *(cell("cache", "read", a) for a in bench.CACHE),
              cell("cache", "read", "warm", "wins"))
    table("Reader preparation plus read", ["Host and source", "Null", "Miss", "Hit", "Hit wins vs null"])
    for host, series in CAMPAIGNS:
        write(LABELS[host] + " " + series, *(cell("cache", "prepare+read", a) for a in bench.CACHE[1:]),
              cell("cache", "prepare+read", "warm", "wins"))
    series = "27.1"
    table("Decoder changes inside readRows", ["Host", "Stock", "Short", "Grow", "Both", "Both wins vs stock"])
    for host in HOSTS:
        for metric in ("read", "prepare+read"):
            write(LABELS[host] + " " + metric, *(cell("match", metric, a) for a in match_copy.ARMS),
                  cell("match", metric, "both", "wins"))
    table("Official server elapsed time", ["Host and server", "Custom miss", "Custom hit", "Library miss", "Library hit"])
    for host, series in CAMPAIGNS:
        write(LABELS[host] + " " + series, *(cell("sql", "server", a) for a in sql.ARMS))
    types = list(dict.fromkeys(r["sql_type"] for r in rows if r["study"] == "sdk"))
    series = "SDK"
    for host in HOSTS:
        table(LABELS[host] + " WidePart open", ["Type", "Before", "After", "Open wins", "Before + read", "After + read"])
        for name in types:
            write(name, *(cell("sdk", "open", a) for a in bench.SDK), cell("sdk", "open", "after", "wins"),
                  *(cell("sdk", "open+read", a) for a in bench.SDK))
    table("LZ4 match distribution", ["Type", "All", "Short", "Short bytes", "Grow", "Grow bytes", "Output bytes"])
    for name in types:
        s = shapes[name.lower()]
        write(name, *(f"{s[k]:,}" for k in ("matches", "eligible", "eligible_bytes", "long_count", "long_bytes", "bytes")))
    series = "27.1"
    for host in HOSTS:
        table(LABELS[host] + " isolated decoder p50",
              ["Type", "Stock", "Short", "Grow", "Both", "Library", "Exact", "Padded"])
        for name in types:
            write(name, *(cell("decoder", "decode", a, "p50") for a in NATIVE + CRYSTAL))
    return "\n".join(out) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true")
    mode.add_argument("--import-dir", type=Path)
    mode.add_argument("--summarize-dir", type=Path, help="read fresh runs without requiring original executable hashes")
    parser.add_argument("--check-source", action="store_true")
    parser.add_argument("--fixtures", type=Path, help="also recompute LZ4 shapes from the original fixtures")
    args = parser.parse_args()
    directory = args.summarize_dir or args.import_dir
    data = load(directory) if directory else json.loads(gzip.decompress(ARCHIVE.read_bytes()))
    validate(data, args.check_source or bool(directory), original=not args.summarize_dir)
    if args.fixtures:
        check_streams(data, args.fixtures.resolve(strict=True))
    rows = summary(data)
    tables = render(rows, data["hosts"][HOSTS[0]]["lz4"][0]["shapes"])
    if args.summarize_dir:
        print(tables)
        return
    intro, marker, _ = DOC.read_text().partition(MARKER)
    require(marker, "missing results heading")
    document, csv_data = intro + marker + tables, csv_text(rows)
    if args.import_dir:
        ARCHIVE.write_bytes(gzip.compress(json.dumps(data, separators=(",", ":"), allow_nan=False).encode(), mtime=0))
        CSV.write_text(csv_data)
        DOC.write_text(document)
    else:
        require(DOC.read_text() == document and CSV.read_text() == csv_data, "stale first-use tables or CSV")
    print(f"Checked {len(rows)} rows, {len(HOSTS)} native hosts, {len(CAMPAIGNS)} server campaigns")


if __name__ == "__main__":
    main()
