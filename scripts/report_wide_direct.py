#!/usr/bin/env python3
"""Cross-check direct Wide scans against the paired campaign and real servers."""
import argparse
from datetime import datetime
import gzip
import json
from pathlib import Path
from statistics import median

import benchmark_wide_direct as bench
import report_wide_rowbinary as prior
from mergetree_types import SOURCE_REVISIONS, digest, numeric, require
from report_mergetree_types import ROOT, NUMERIC_KEYS

ARCHIVE = prior.DIRECTORY / "wide-direct.json.gz"
DOC = ROOT / "docs/mergetree-wide-direct.md"


def validate_cell(cell, original, server):
    key = original["key"]
    require(cell["layout"] == "wide" and cell["key"] == key
            and all(cell[k] == original[k] for k in prior.IDENTITY), "different S9 part, type or oracle")
    real = server["results"][key]
    require((real["files_sha256"], real["oracle_sha256"]) == (cell["files_sha256"], cell["oracle"]),
            "different HTTP input")
    require(cell["controls"] == bench.CONTROLS and len(cell["rounds"]) == 8, "missing controls or rounds")
    for i, group in enumerate(cell["rounds"]):
        require(group["order"] == bench.order(i), "wrong process order")
        for arm in bench.ARMS:
            require(len(group[arm]) == 24, "missing samples")
            for j, sample in enumerate(group[arm]):
                if arm == "cpp":
                    bench.wide.check_writer(sample, j)
                    continue
                numeric(sample, ("open_ns", "read_ns", "write_ns", "scan_ns", "iteration_ns"),
                        ("allocated_bytes", "gc_cycles", "iteration_bytes", "iteration_gc"))
                require(sample["read_ns"] + sample["write_ns"] == sample["scan_ns"]
                        and sample["iteration_ns"] >= sample["open_ns"] + sample["scan_ns"]
                        and sample["iteration_bytes"] >= sample["allocated_bytes"]
                        and sample["iteration_gc"] >= sample["gc_cycles"], "inconsistent nested measurements")


def validate(data, check_source=False):
    history = json.loads(gzip.decompress(prior.ARCHIVE.read_bytes()))
    prior.validate(history)
    require(data["format"] == 1 and len(data["runs"]) == len(prior.CELLS), "incomplete campaign")
    common = {}
    for (host, source, rows), pair, old in zip(prior.CELLS, data["runs"], history["runs"]):
        d, server, ref = pair["direct"], prior.http.validate_report(pair["http"]), old["direct"]
        require(d["format"] == 1 and d["host"]["platform"] == host and d["host"] == server["host"]
                and d["source"] == source and d["revision"] == SOURCE_REVISIONS[source]
                and d["rows"] == rows == server["rows"] and server["cases"] == NUMERIC_KEYS
                and all(d[k] == ref[k] for k in ("granularity", "generator", "generator_sha256"))
                and all(server[k] == old["http"][k] for k in ("server_version", "server_revision", "server_sha256")),
                "different host, geometry, source or server")
        require((d["rounds"], d["samples"], d["warmups"], server["samples"], server["warmups"]) == (8, 24, 6, 6, 2)
                and datetime.fromisoformat(d["finished"]) >= datetime.fromisoformat(d["started"]),
                "wrong sampling protocol")
        hashes = d["binaries"]
        require(d["baseline"] == bench.BASELINE and d["baseline_src"] == ref["candidate_src"] == bench.BASELINE_SRC
                and d["candidate_src"] != d["baseline_src"] and set(hashes) == set(bench.ARMS)
                and len(set(hashes.values())) == len(bench.ARMS)
                and all(prior.sha(h) for h in [*hashes.values(), d["candidate_src"], d["benchmark_sha256"],
                                                d["fixtures_sha256"], d["builds"]["probe_sha256"]]), "bad source identity")
        bench.verify(d["builds"], host, d["candidate_src"], hashes)
        for key, value in [("sdk", d["candidate_src"]), ("suite", d["benchmark_sha256"]),
                           ("probe", d["builds"]["probe_sha256"]), (host, (d["host"], d["builds"])),
                           ((host, source), hashes["cpp"]), ((host, rows), d["fixtures_sha256"])]:
            require(common.setdefault(key, value) == value, f"inconsistent {key}")
        require(len(d["results"]) == len(NUMERIC_KEYS), "incomplete numeric cases")
        for cell, original in zip(d["results"], ref["results"]):
            validate_cell(cell, original, server)
    if check_source:
        require(common["sdk"] == bench.sources(ROOT) and common["suite"] == bench.source_fingerprint()
                and common["probe"] == digest(bench.PROBE), "measured sources changed")


def describe(d, cell):
    row = dict(host=d["host"]["platform"], source=d["source"], rows=d["rows"], sql_type=cell["sql_type"],
               scans=d["rounds"] * d["samples"])
    for arm in bench.ARMS:
        scans = [s for group in cell["rounds"] for s in group[arm]]
        prior.metric(row, arm + "_read_ns", (s["read_ns"] for s in scans))
        if arm == "cpp":
            for writer in ("server", "bulk"):
                prior.metric(row, f"cpp_{writer}_scan_ns",
                             (s["read_ns"] + s["write_comparison"][writer + "_ns"] for s in scans))
            continue
        for key in ("open_ns", "write_ns", "scan_ns", "allocated_bytes", "iteration_ns", "iteration_bytes"):
            prior.metric(row, arm + "_" + key, (s[key] for s in scans))
        for key in ("gc_cycles", "iteration_gc"):
            row[arm + "_" + key] = sum(s[key] for s in scans)
        if arm != "base":
            row[arm + "_scan_round_wins"] = sum(median(s["scan_ns"] for s in group[arm])
                                                < median(s["scan_ns"] for s in group["base"])
                                                for group in cell["rounds"])
    row["into_cpp_read_round_wins"] = sum(median(s["read_ns"] for s in group["into"])
                                          < median(s["read_ns"] for s in group["cpp"])
                                          for group in cell["rounds"])
    return row


def render(rows):
    out = ["", "Each count is the number of types out of ten with a lower p50 / p95.",
           "The first three comparisons use the previous owned SDK as baseline.",
           "The last two compare read time alone against C++.", "",
           "| Host | Series | Rows | Owned scan | Reuse scan | Reuse iteration | Owned vs C++ read | Reuse vs C++ read |",
           "|---|---|---:|---:|---:|---:|---:|---:|"]
    for host, source, n in prior.CELLS:
        group = [r for r in rows if (r["host"], r["source"], r["rows"]) == (host, source, n)]
        fields = [host, source, f"{n:,}"]
        for arm, ref, field in [("owned", "base", "scan"), ("into", "base", "scan"),
                                ("into", "base", "iteration"), ("owned", "cpp", "read"), ("into", "cpp", "read")]:
            fields.append(" / ".join(str(sum(r[f"{arm}_{field}_ns_{q}"] < r[f"{ref}_{field}_ns_{q}"] for r in group))
                                     for q in ("p50", "p95")))
        out.append("| " + " | ".join(fields) + " |")
    out += ["", "### UInt64 at 65,536 rows", "", "Times are p50 / p95 in microseconds. GC columns count cycles across 192 scans.",
            "The iteration also includes opening the part and allocating a fresh sink.", "",
            "| Host | Series | Path | Read | Scan | Iteration | Scan bytes p50 | Scan GC | Iteration GC |",
            "|---|---|---|---:|---:|---:|---:|---:|---:|"]
    for r in rows:
        if r["rows"] != 65536 or r["sql_type"] != "UInt64":
            continue
        for arm in bench.ARMS:
            fields = [r["host"], r["source"], arm, prior.time_pair(r, arm + "_read_ns")]
            if arm == "cpp":
                fields += [prior.time_pair(r, "cpp_server_scan_ns"), "—", "—", "—", "—"]
            else:
                fields += [prior.time_pair(r, arm + "_scan_ns"), prior.time_pair(r, arm + "_iteration_ns"),
                           f"{r[arm + '_allocated_bytes_p50']:,.0f}", str(r[arm + "_gc_cycles"]), str(r[arm + "_iteration_gc"])]
            out.append("| " + " | ".join(fields) + " |")
    return "\n".join(out) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--import-dir", type=Path)
    mode.add_argument("--check", action="store_true")
    parser.add_argument("--check-source", action="store_true")
    args = parser.parse_args()
    if args.import_dir:
        data = dict(format=1, runs=[{k: json.loads((args.import_dir / f"{k}-{h}-{v}-{n}.json").read_text())
                                    for k in ("direct", "http")} for h, v, n in prior.CELLS])
    else:
        data = json.loads(gzip.decompress(ARCHIVE.read_bytes()))
    validate(data, args.check_source or bool(args.import_dir))
    rows = [describe(p["direct"], c) for p in data["runs"] for c in p["direct"]["results"]]
    intro, marker, _ = DOC.read_text().partition(prior.MARKER)
    require(marker, "missing results heading")
    outputs = {prior.DIRECTORY / "wide-direct.csv": prior.csv_text(rows), DOC: intro + marker + render(rows)}
    if args.import_dir:
        ARCHIVE.write_bytes(gzip.compress(json.dumps(data, separators=(",", ":")).encode(), mtime=0))
    for path, text in outputs.items():
        if args.check:
            require(path.read_text() == text, f"stale {path.name}")
        else:
            path.write_text(text)
    print(f"{len(rows)} matched Wide comparisons, {sum(r['scans'] for r in rows)} scans per arm")


if __name__ == "__main__":
    main()
