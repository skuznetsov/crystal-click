#!/usr/bin/env python3
"""Replay matched single-mark profiles, keeping ordinary and diagnostic timings separate."""
import argparse
import csv
import gzip
import io
import json
from pathlib import Path
from statistics import fmean, median

import benchmark_wide_phases as bench
import report_wide_ownership as prior
from mergetree_types import require
from report_mergetree_types import CAMPAIGNS, ROOT, quantiles

ARCHIVE = prior.DIRECTORY / "wide-phases.json.gz"
CSV = ARCHIVE.with_name("wide-phases.csv")
DOC = ROOT / "docs/mergetree-wide-phases.md"
ALLOC = bench.ALLOC
READ = ("reader", "prefix", "stream", "init", "data")
CRYSTAL_TIMES = ("checksum", "lz4", "transport", "io_lifecycle")


def validate(data, check_source=False, *, original_builds=True):
    require(data["format"] == 1 and len(data["runs"]) == len(CAMPAIGNS), "incomplete phase archive")
    history = json.loads(gzip.decompress(prior.ARCHIVE.read_bytes()))
    previous = {(r["direct"]["host"]["platform"], r["direct"]["source"]): r for r in history["runs"]}
    common = {}
    for key, pair in zip(CAMPAIGNS, data["runs"]):
        host, series = key
        run = pair["direct"]
        bench.validate_run(run, check_source=check_source)
        server = prior.rowbinary.http.validate_report(pair["http"])
        require((run["host"]["platform"], run["source"]) == key and run["host"] == server["host"],
                "different host or revision")
        old = previous[key]
        original = old["direct"]
        require(all(server[k] == old["http"][k] for k in ("server_version", "server_revision", "server_sha256"))
                and server["cases"] == ["uint64"] and (server["rows"], server["warmups"], server["samples"])
                == (65536, 2, 6), "wrong official server or HTTP controls")
        require(all(run[k] == original[k] for k in ("sdk_sha256", "generator",
                                                     "generator_sha256", "revision", "rows", "granularity")),
                "different inputs from the ownership study")
        cell = run["results"][0]
        ref = next(c for c in original["results"] if c["key"] == "uint64")
        require(all(cell[k] == ref[k] for k in prior.IDENTITY)
                and (cell["files_sha256"], cell["oracle"]) == tuple(
                    server["results"]["uint64"][k] for k in ("files_sha256", "oracle_sha256")),
                "different part or byte oracle")
        binaries = run["binaries"]
        require(prior.rowbinary.sha(run["fixtures_sha256"])
                and common.setdefault("fixtures", run["fixtures_sha256"]) == run["fixtures_sha256"],
                "fixture manifests differ across hosts or revisions")
        if original_builds:
            require(run["fixtures_sha256"] == original["fixtures_sha256"], "original manifest changed")
            for name in ("cpp", "crystal"):
                require(binaries[name] == original["binaries"][name], "baseline binary changed")
            check_observed_paths(cell, series)
        for name in ("cpp", "lean", "profile"):
            seen = common.setdefault((host, "C++"), set())
            require(binaries[name] not in seen, "duplicate C++ binary across revisions")
            seen.add(binaries[name])
        for name in ("crystal", "crystal_profile"):
            require(common.setdefault((host, name), binaries[name]) == binaries[name], "different Crystal binaries")
        for name in ("host", "compiler"):
            require(common.setdefault((host, name), run[name]) == run[name], "host or compiler changed")
        require(common.setdefault("benchmark", run["measurement_sha256"]) == run["measurement_sha256"],
                "mixed benchmark versions")


def check_observed_paths(cell, series):
    """Verify all-scan statements in the text only for the published snapshot."""
    for group in cell["rounds"]:
        for arm in bench.PROFILE_ARMS:
            for sample in group[arm]["samples"]:
                phases = sample["wide_phases"]
                require((phases["direct"]["calls"], phases["copy"]["calls"]) ==
                        ((8, 0) if series == "27.1" else (7, 1)), "unexpected output path")
                require(phases["staging"]["bytes"] == 1289 and phases["pread"]["calls"] == 2
                        and phases["pread"]["bytes"] == 10362,
                        "unexpected input byte path")
        for fresh, reuse in zip(group["profile_fresh"]["samples"], group["profile_reuse"]["samples"]):
            require(fresh["wide_phases"]["alloc"]["bytes"] - reuse["wide_phases"]["alloc"]["bytes"]
                    == 1048576, "unexpected fresh column request")


def split(sample, crystal=False):
    """Exclusive intervals in ns. Only means of these vectors are additive."""
    if crystal:
        result = {op: sample[op + "_ns"] for op in CRYSTAL_TIMES}
    else:
        result = {op: stat["ns"] for op, stat in sample["wide_phases"].items()}
    result["other"] = sample["read_ns"] - sum(result.values())
    require(result["other"] >= 0, "timed phases exceed read")
    return result


def times(row, key, values):
    p50, p95 = quantiles(values)
    row[key + "_p50_ns"], row[key + "_p95_ns"] = p50, p95
    row[key + "_mean_ns"] = round(fmean(values), 3)


def summary(run):
    groups = run["results"][0]["rounds"]
    row = {"host": run["host"]["platform"], "source": run["source"]}
    for arm in bench.ARMS:
        scans = [s for group in groups for s in group[arm]["samples"]]
        times(row, arm, [s["read_ns"] for s in scans])
        if arm in ("plain_reuse", "crystal"):
            setup = "open_ns" if arm == "crystal" else "prepare_ns"
            times(row, arm + "_setup", [s[setup] for s in scans])
            times(row, arm + "_with_setup", [s[setup] + s["read_ns"] for s in scans])
        if arm == "crystal_profile":
            phases = [split(s, True) for s in scans]
        elif "wide_phases" in scans[0]:
            phases = [split(s) for s in scans]
            for op in scans[0]["wide_phases"]:
                if arm.startswith("lean") and op in ALLOC:
                    continue
                for field in ("calls", "bytes"):
                    values = [s["wide_phases"][op][field] for s in scans]
                    for agg in (min, median, max):
                        row[f"{arm}_{op}_{field}_{agg.__name__}"] = agg(values)
            for p in phases:
                p["allocation"] = sum(p[k] for k in ALLOC)
                p["bookkeeping"] = sum(p[k] for k in READ)
        else:
            continue
        for op in phases[0]:
            if arm.startswith("lean") and op in (*ALLOC, "allocation"):
                continue
            times(row, arm + "_" + op, [p[op] for p in phases])
    for arm, ref in (("plain_reuse", "crystal"), ("lean_reuse", "plain_reuse"),
                     ("profile_reuse", "plain_reuse"), ("plain_fresh", "plain_reuse")):
        diffs = [median(s["read_ns"] for s in g[arm]["samples"])
                 - median(s["read_ns"] for s in g[ref]["samples"]) for g in groups]
        key = arm + "_minus_" + ref
        row[key + "_positive_rounds"] = sum(v > 0 for v in diffs)
        row[key + "_round_median_ns"] = median(diffs)
    return row


def attribution(row):
    def mean(arm, op=""):
        return row[arm + ("_" + op if op else "") + "_mean_ns"]

    def cpp(op):
        return mean("lean_reuse", op)

    def crystal(op):
        return mean("crystal_profile", op)

    result = dict(
        decoder=cpp("lz4") - crystal("lz4"),
        checksum=cpp("checksum") - crystal("checksum"),
        copies=cpp("copy") + cpp("staging"),
        estimate=cpp("estimate"),
        pipeline=cpp("pipeline"),
        io=cpp("pread") - crystal("transport") - crystal("io_lifecycle"),
        reader=cpp("bookkeeping") + cpp("other") - crystal("other"),
        probe=(mean("plain_reuse") - mean("lean_reuse")) + (mean("crystal_profile") - mean("crystal")),
    )
    gap = mean("plain_reuse") - mean("crystal")
    require(abs(sum(result.values()) - gap) < 0.1, "inconsistent additive attribution")
    result["gap"] = gap
    return result


def csv_text(rows):
    buf = io.StringIO()
    writer = csv.writer(buf, lineterminator="\n")
    writer.writerow(("host", "source", "metric", "p50_ns", "p95_ns", "mean_ns", "min_calls", "median_calls",
                     "max_calls", "min_bytes", "median_bytes", "max_bytes"))
    for row in rows:
        for name in sorted(k.removesuffix("_p50_ns") for k in row if k.endswith("_p50_ns")):
            writer.writerow([row["host"], row["source"], name,
                             *(row[name + "_" + f + "_ns"] for f in ("p50", "p95", "mean")),
                             *(row.get(f"{name}_{f}_{a}", "") for f in ("calls", "bytes")
                               for a in ("min", "median", "max"))])
        for name, value in attribution(row).items():
            writer.writerow([row["host"], row["source"], "delta_" + name, "", "", round(value, 3)] + [""] * 6)
    return buf.getvalue()


def render(rows):
    out = []

    def table(labels, fields):
        out.extend(["", "| Host | Source | " + " | ".join(labels) + " |",
                    "|---|---|" + "---:|" * len(labels)])
        for row in rows:
            host = "Linux" if row["host"].startswith("linux") else "macOS"
            values = [host, row["source"], *fields(row)]
            out.append("| " + " | ".join(map(str, values)) + " |")

    def times_table(labels, keys, precision=2):
        table(labels, lambda r: [" / ".join(f"{r[k + '_' + q + '_ns']/1000:.{precision}f}" for q in ("p50", "p95"))
                                 for k in keys])

    out.extend(["", "### Ordinary read time", "",
                "Each pair is p50 / p95 in µs. The gap subtracts the two pooled reuse medians. "
                "The last column counts rounds in which C++ had the larger median."])
    table(["C++ fresh", "C++ reuse", "Crystal reuse", "Gap", "Rounds"], lambda r: [
        *[f"{r[arm + '_p50_ns']/1000:.2f} / {r[arm + '_p95_ns']/1000:.2f}"
          for arm in ("plain_fresh", "plain_reuse", "crystal")],
        f"{(r['plain_reuse_p50_ns'] - r['crystal_p50_ns'])/1000:+.2f}",
        f"{r['plain_reuse_minus_crystal_positive_rounds']}/{bench.ROUNDS}"])
    out.extend(["", "### Sensitivity to setup", "",
                "Ordinary p50 / p95 in µs. C++ prepares a reader on an already loaded part. "
                "CrystalClick opens the part from its path. Each sum is computed per scan."])
    times_table(["C++ prepare", "C++ prepare + read", "Crystal open", "Crystal open + read"],
                ["plain_reuse_setup", "plain_reuse_with_setup", "crystal_setup", "crystal_with_setup"])
    out.extend(["", "### Probe effect", "",
                "Read time in µs, p50 / p95. Lean keeps the ordinary allocator objects. "
                "Full adds per-request allocation timers."])
    times_table(["Lean reuse", "Full reuse", "Lean fresh", "Full fresh", "Crystal profile"],
                ["lean_reuse", "profile_reuse", "lean_fresh", "profile_fresh", "crystal_profile"])
    out.extend(["", "### Decoder and checksum", "",
                "Time in µs per mark, p50 / p95. Each covers eight calls. C++ uses the lean build."])
    times_table(["C++ LZ4", "Crystal LZ4", "C++ CityHash", "Crystal CityHash"],
                ["lean_reuse_lz4", "crystal_profile_lz4", "lean_reuse_checksum", "crystal_profile_checksum"])
    out.extend(["", "### Byte paths", "",
                "Median bytes per mark. Only the first two columns partition the decoded output. "
                "Compressed staging counts bytes passing through the staging path, including the frame header."])
    table(["Direct", "Buffered copy", "Staged compressed", "pread"], lambda r: [
        f"{r['lean_reuse_' + op + '_bytes_median']:,.0f}" for op in ("direct", "copy", "staging", "pread")])
    out.extend(["", "Exclusive times in µs, p50 / p95. The copy column times buffered reads into the output."])
    times_table(["Buffered copy", "Staging", "pread", "Crystal mapping", "Crystal file operations"],
                ["lean_reuse_copy", "lean_reuse_staging", "lean_reuse_pread", "crystal_profile_transport",
                 "crystal_profile_io_lifecycle"])
    out.extend(["", "### Stream and reader", "",
                "Lean C++ build, exclusive µs per mark, p50 / p95. Reader sums the remaining "
                "readRows, prefix, getStream, init and readData intervals within each scan."])
    times_table(["Estimate mark ranges", "Build read buffer", "Reader", "Outside reader"],
                ["lean_reuse_estimate", "lean_reuse_pipeline", "lean_reuse_bookkeeping", "lean_reuse_other"])
    out.extend(["", "### Allocation requests", "",
                "Full build, median calls / requested bytes. Release counts are calls only. "
                "Fresh and reuse differ in how the result column is obtained."])
    def counts(row):
        def field(arm, op):
            key = "profile_" + arm + "_" + op
            return f"{row[key + '_calls_median']:,.0f} / {row[key + '_bytes_median']:,.0f}"
        return [field("reuse", "alloc"), field("fresh", "alloc"), field("reuse", "realloc"),
                field("reuse", "new_alloc"), int(row["profile_reuse_free_calls_median"]),
                int(row["profile_reuse_new_free_calls_median"])]
    table(["Alloc reuse", "Alloc fresh", "Realloc reuse", "new reuse", "Free", "delete"], counts)
    out.extend(["", "Full build, exclusive µs per mark, p50 / p95. Totals add all five sites within each scan."])
    times_table(["Alloc", "Free", "Realloc", "new", "delete", "Total reuse", "Total fresh"],
                [*("profile_reuse_" + op for op in ALLOC), "profile_reuse_allocation", "profile_fresh_allocation"])
    out.extend(["", "### Accounting for the mean difference", "",
                "Signed µs, C++ minus CrystalClick. See the method above for the scopes. "
                "The last column is the ordinary mean gap. Rounding can move the displayed sum."])
    table(["Δ LZ4", "Δ hash", "Copies", "Estimate", "Buffer", "Δ I/O", "Rest", "Probe adjustment", "Gap"],
          lambda r: [f"{v/1000:+.2f}" for v in attribution(r).values()])
    return "\n".join(out) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true")
    mode.add_argument("--import-dir", type=Path)
    mode.add_argument("--summarize-dir", type=Path, help="print fresh runs without replacing the original archive")
    parser.add_argument("--check-source", action="store_true")
    args = parser.parse_args()
    directory = args.summarize_dir or args.import_dir
    if directory:
        data = {"format": 1, "runs": [
            {kind: json.loads((directory / f"{kind}-{host}-{series}.json").read_text())
             for kind in ("direct", "http")} for host, series in CAMPAIGNS]}
    else:
        data = json.loads(gzip.decompress(ARCHIVE.read_bytes()))
    validate(data, args.check_source or bool(directory), original_builds=not args.summarize_dir)
    rows = [summary(r["direct"]) for r in data["runs"]]
    if args.summarize_dir:
        print(render(rows))
        return
    intro, marker, _ = DOC.read_text().partition(prior.MARKER)
    require(marker, "missing results heading")
    document = intro + marker + render(rows)
    csv_data = csv_text(rows)
    if args.import_dir:
        ARCHIVE.write_bytes(gzip.compress(json.dumps(data, separators=(",", ":"), allow_nan=False).encode(), mtime=0))
        CSV.write_text(csv_data)
        DOC.write_text(document)
    else:
        require(DOC.read_text() == document and CSV.read_text() == csv_data, "stale phase tables or CSV")
    scans = len(rows) * bench.ROUNDS * bench.SAMPLES * len(bench.ARMS)
    print(f"Checked {len(rows)} campaigns, {scans} scans, {len(rows)*len(bench.ARMS)*2} rejections, "
          f"{len(rows)*6} server pairs")


if __name__ == "__main__":
    main()
