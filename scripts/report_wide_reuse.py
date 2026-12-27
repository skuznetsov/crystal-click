#!/usr/bin/env python3
"""Validate, package, and summarize the reusable numeric WidePart campaign."""

import argparse
import csv
from dataclasses import asdict
from datetime import datetime
import gzip
from io import StringIO
import json
import math
from pathlib import Path
from statistics import median

import benchmark_wide_reuse as bench
import benchmark_wide_reuse_batches as batches
import mergetree_rowbinary_server as http
import report_wide_rowbinary as rowbinary
from mergetree_types import REGISTRY, checked_inputs, digest, fingerprint, require
from report_mergetree_types import NUMERIC_KEYS, ROOT, quantiles

HOSTS = ("linux-x86_64", "macos-arm64")
VERSIONS = ("26.12", "27.1")
ROUNDS, WARMUPS, SAMPLES = 12, 12, 48
ARCHIVE = ROOT / "benchmarks/mergetree_types/wide-reuse.json.gz"
CSV = ROOT / "benchmarks/mergetree_types/wide-reuse.csv"
BATCH_CSV = CSV.with_name("wide-reuse-batches.csv")
IDENTITY = ("sql_type", "definition", "bytes", "oracle", "files_sha256")


def sha(value):
    return isinstance(value, str) and len(value) == 64 and all(c in "0123456789abcdef" for c in value)


def load(directory):
    """Read the twelve raw input files by their stable campaign names."""

    def read(name):
        return json.loads((directory / (name + ".json")).read_text())

    return {
        "format": 1,
        "hosts": {host: read(f"reuse-{host}") for host in HOSTS},
        "batches": {host: read(f"batches-{host}") for host in HOSTS},
        "generated27": {
            "hosts": {host: read(f"generated27-{host}") for host in HOSTS},
            "http": {host: {"27.1": read(f"generated27-http-{host}")} for host in HOSTS},
        },
        "http": {host: {version: read(f"http-{host}-{version}") for version in VERSIONS} for host in HOSTS},
    }


def validate(data, check_source=False):
    require(data.get("format") == 1 and set(data.get("batches", {})) == set(HOSTS)
            and "generated27" in data, "incomplete reuse archive")
    validate_runs(data, "26.12", VERSIONS, (ROUNDS, WARMUPS, SAMPLES), check_source)
    supplemental = data["generated27"]
    validate_runs(supplemental, "27.1", ("27.1",), (2, 1, 3), False)
    for host in HOSTS:
        run = data["hosts"][host]
        batch = data["batches"][host]
        batches.validate(batch, run, check_source)
        require(batch["probe_sha256"] == data["batches"][HOSTS[0]]["probe_sha256"],
                "different batch probes across hosts")
        smoke = supplemental["hosts"][host]
        require(smoke["host"] == run["host"] and smoke["build"] == run["build"]
                and supplemental["http"][host]["27.1"]["server_sha256"]
                == data["http"][host]["27.1"]["server_sha256"], "different 27.1 control binaries")
        paired = list(zip(run["results"], smoke["results"]))
        require(smoke["fixtures_sha256"] != run["fixtures_sha256"]
                and any(left["files_sha256"] != right["files_sha256"] for left, right in paired)
                and all(left["oracle"] == right["oracle"] for left, right in paired),
                "expected independent 27.1 parts with the same ordered outputs")


def validate_runs(data, generator, versions, protocol, check_source):
    require(set(data.get("hosts", {})) == set(HOSTS) and set(data.get("http", {})) == set(HOSTS),
            "missing native host")
    rounds, warmups, samples = protocol
    shared = {}
    identities = {}

    for host in HOSTS:
        run = data["hosts"][host]
        required = {"format", "benchmark", "host", "compiler", "baseline", "candidate", "build",
                    "sdk_sha256", "benchmark_sha256", "binaries", "started", "finished", "rows",
                    "granularity", "rounds", "warmups", "samples", "generator", "generator_sha256",
                    "fixtures_sha256", "results"}
        require(isinstance(run, dict) and required <= run.keys(), "incomplete Crystal run")
        machine = run["host"]
        require(run["format"] == 1 and run["benchmark"] == "mergetree_wide_reuse"
                and isinstance(machine, dict) and machine.get("platform") == host
                and all(machine.get(k) for k in ("cpu", "os", "python")), "wrong Crystal host")
        require(run["baseline"] == bench.BASELINE and run["candidate"] == bench.CANDIDATE,
                "wrong reader comparison")
        require((run["rows"], run["granularity"], run["rounds"], run["warmups"], run["samples"])
                == (bench.ROWS, bench.ROWS, rounds, warmups, samples)
                and run["generator"] == rowbinary.VERSIONS[generator],
                "wrong reusable-reader sampling protocol")
        require(sha(run["sdk_sha256"]) and sha(run["benchmark_sha256"])
                and sha(run["generator_sha256"]) and sha(run["fixtures_sha256"]),
                "invalid measured source or fixture identity")
        require(len(run["results"]) == len(NUMERIC_KEYS)
                and [cell.get("key") for cell in run["results"]] == NUMERIC_KEYS,
                "incomplete or reordered numeric cases")
        try:
            started, finished = datetime.fromisoformat(run["started"]), datetime.fromisoformat(run["finished"])
        except (TypeError, ValueError) as exc:
            raise ValueError("invalid Crystal run time") from exc
        require(finished >= started, "reversed Crystal measurement")

        build = run["build"]
        binaries = run["binaries"]
        require(isinstance(build, dict) and isinstance(binaries, dict)
                and build.get("platform") == host and build.get("flags") == ["--release"]
                and isinstance(build.get("compiler"), str) and build["compiler"].startswith("Crystal ")
                and run["compiler"] == build["compiler"]
                and set(binaries) == {"crystal"} and sha(binaries["crystal"])
                and build.get("binary_sha256") == binaries["crystal"]
                and build.get("sdk_sha256") == run["sdk_sha256"]
                and build.get("benchmark_sha256") == run["benchmark_sha256"]
                and sha(build.get("probe_sha256")), "invalid Crystal build identity")
        require(shared.setdefault("sdk", run["sdk_sha256"]) == run["sdk_sha256"]
                and shared.setdefault("benchmark", run["benchmark_sha256"]) == run["benchmark_sha256"]
                and shared.setdefault("probe", build["probe_sha256"]) == build["probe_sha256"],
                "Crystal inputs differ across hosts")
        for field in ("fixtures_sha256", "generator", "generator_sha256", "rows", "granularity"):
            require(shared.setdefault(field, run[field]) == run[field], f"different fixture {field}")

        for index, cell in enumerate(run["results"]):
            key = NUMERIC_KEYS[index]
            require(cell.get("layout") == "wide" and cell.get("sql_type") == REGISTRY[key].sql_type
                    and cell.get("definition") == fingerprint(asdict(REGISTRY[key]))
                    and type(cell.get("bytes")) is int and cell["bytes"] == bench.ROWS * http.CASES[key][1]
                    and sha(cell.get("oracle")) and sha(cell.get("files_sha256")), "invalid Wide fixture witness")
            identity = tuple(cell[field] for field in IDENTITY)
            require(identities.setdefault(key, identity) == identity, f"different paired fixture for {key}")
            bench.check_cell(cell, rounds, samples)

        require(set(data["http"][host]) == set(versions), "incomplete server controls")
        for version in versions:
            server = http.validate_report(data["http"][host][version])
            require(server["host"] == machine and server["rows"] == bench.ROWS
                    and server["cases"] == NUMERIC_KEYS
                    and (server["warmups"], server["samples"]) == (2, 6)
                    and server["server_version"] == rowbinary.VERSIONS[version]
                    and server["server_revision"] == rowbinary.OFFICIAL[version],
                    f"wrong ClickHouse {version} host or build")
            for cell in run["results"]:
                real = server["results"][cell["key"]]
                require(real["sql_type"] == cell["sql_type"] and real["rows"] == run["rows"]
                        and real["bytes"] == cell["bytes"] and real["oracle_sha256"] == cell["oracle"]
                        and real["files_sha256"] == cell["files_sha256"],
                        f"ClickHouse {version} uses a different {cell['key']} fixture")

    require(shared["generator_sha256"] in {data["http"][host][generator]["server_sha256"] for host in HOSTS},
            "fixture generator does not match either native server binary")
    if check_source:
        require(shared["sdk"] == bench.sources(ROOT)
                and shared["benchmark"] == bench.source_fingerprint()
                and shared["probe"] == digest(bench.PROBE), "measured Crystal sources changed")


def check_fixtures(data, directory):
    """Recheck each fixture manifest and its exact physical part when supplied."""
    directory = directory.resolve(strict=True)
    manifest_path = directory / "manifest.json"
    spec = json.loads(manifest_path.read_text())
    require(not spec["failures"] and digest(manifest_path) == data["hosts"][HOSTS[0]]["fixtures_sha256"],
            "fixture manifest changed")
    require(spec["generator"] == data["hosts"][HOSTS[0]]["generator"]
            and spec["generator_sha256"] == data["hosts"][HOSTS[0]]["generator_sha256"]
            and (spec["rows"], spec["granularity"]) == (bench.ROWS, bench.ROWS),
            "fixture generator or geometry changed")
    wide = [item for item in spec["fixtures"] if item["layout"] == "wide"]
    require(len(wide) == len(NUMERIC_KEYS) and {item["key"] for item in wide} == set(NUMERIC_KEYS),
            "incomplete Wide numeric fixtures")
    cells = {cell["key"]: cell for cell in data["hosts"][HOSTS[0]]["results"]}
    for item in wide:
        checked_inputs(directory, item)
        cell = cells[item["key"]]
        require(item["sql_type"] == cell["sql_type"] and item["bytes"] == cell["bytes"]
                and item["oracle"] == cell["oracle"]
                and fingerprint(item["files"]) == cell["files_sha256"],
                f"fixture files differ for {item['key']}")


def describe(host, cell, servers):
    fresh_values = []
    retained_values = []
    round_savings = []
    setups = []
    round_wins = 0
    for group in cell["rounds"]:
        fresh = [sample["open_ns"] + sample["read_ns"] for sample in group["fresh"]["samples"]]
        retained = [sample["read_ns"] for sample in group["retained"]["samples"]]
        fresh_p50, retained_p50 = median(fresh), median(retained)
        fresh_values.extend(fresh)
        retained_values.extend(retained)
        round_savings.append(fresh_p50 - retained_p50)
        setups.append(group["retained"]["setup_ns"])
        round_wins += fresh_p50 > retained_p50

    setup_p50 = median(setups)
    _, setup_p95 = quantiles(setups)
    saving_p50 = median(round_savings)
    fresh_p50, fresh_p95 = quantiles(fresh_values)
    retained_p50, retained_p95 = quantiles(retained_values)
    row = {
        "host": host,
        "key": cell["key"],
        "sql_type": cell["sql_type"],
        "rows": bench.ROWS,
        "fixture_bytes": cell["bytes"],
        "rounds": len(cell["rounds"]),
        "samples_per_round": SAMPLES,
        "fresh_open_read_p50_ns": fresh_p50,
        "fresh_open_read_p95_ns": fresh_p95,
        "retained_read_p50_ns": retained_p50,
        "retained_read_p95_ns": retained_p95,
        "retained_setup_p50_ns": setup_p50,
        "retained_setup_p95_ns": setup_p95,
        "paired_saving_p50_ns": saving_p50,
        "retained_round_wins": round_wins,
        "open_read_break_even_scans": math.ceil(setup_p50 / saving_p50) if saving_p50 > 0 else "",
    }
    for version in VERSIONS:
        control = servers[version]
        tag = version.replace(".", "_")
        row[f"http_{tag}_version"] = control["server_version"]
        row[f"http_{tag}_samples"] = control["samples"]
        row[f"http_{tag}_warmups"] = control["warmups"]
    return row


def summary(data):
    return [describe(host, cell, data["http"][host])
            for host in HOSTS for cell in data["hosts"][host]["results"]]


def batch_summary(data):
    rows = []
    for host in HOSTS:
        for case in data["batches"][host]["results"]:
            pairs = case["pairs"][case["warmups"]:]
            row = dict(host=host, sql_type="UInt64", rows=bench.ROWS, scans=case["scans"], pairs=len(pairs))
            for arm in bench.ARMS:
                values = [pair[f"{arm}_ns"] for pair in pairs]
                row[f"{arm}_p50_ns"], row[f"{arm}_p95_ns"] = quantiles(values)
            row["retained_pair_wins"] = sum(pair["retained_ns"] < pair["fresh_ns"] for pair in pairs)
            rows.append(row)
    return rows


def csv_text(rows):
    output = StringIO()
    writer = csv.DictWriter(output, fieldnames=list(rows[0]), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)
    return output.getvalue()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--import-dir", type=Path, help="package six Crystal runs and six HTTP controls")
    mode.add_argument("--check", action="store_true", help="replay the packaged report and CSV")
    parser.add_argument("--fixtures", type=Path, help="also rehash the exact physical Wide fixtures")
    parser.add_argument("--fixtures27", type=Path, help="also rehash the 27.1-generated fixtures")
    parser.add_argument("--check-source", action="store_true", help="compare measured sources with current sources")
    args = parser.parse_args(argv)

    if args.import_dir:
        data = load(args.import_dir.resolve(strict=True))
        validate(data, check_source=True)
    else:
        data = json.loads(gzip.decompress(ARCHIVE.read_bytes()))
        validate(data, check_source=args.check_source)
    if args.fixtures:
        check_fixtures(data, args.fixtures)

    if args.fixtures27:
        check_fixtures(data["generated27"], args.fixtures27)

    rows = summary(data)
    rendered_csv = csv_text(rows)
    batch_csv = csv_text(batch_summary(data))
    if args.import_dir:
        ARCHIVE.parent.mkdir(parents=True, exist_ok=True)
        ARCHIVE.write_bytes(gzip.compress(json.dumps(data, separators=(",", ":"), allow_nan=False).encode(), mtime=0))
        CSV.write_text(rendered_csv)
        BATCH_CSV.write_text(batch_csv)
    else:
        require(CSV.read_text() == rendered_csv, "stale reusable Wide CSV")
        require(BATCH_CSV.read_text() == batch_csv, "stale batch CSV")
    print(f"Checked {len(rows)} host/type rows, ten batch cases and six ClickHouse controls")


if __name__ == "__main__":
    main()
