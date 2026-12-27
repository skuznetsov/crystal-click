#!/usr/bin/env python3
"""Measure public S7 method entries and source documentation in a disposable copy.

Use --gate with a repeatable --clickhouse PATH and optional --report PATH.
The counter, signature parser and visibility rules are shared with S6. Each
explicit public concrete overload counts separately. Generated members,
abstract methods, private/protected and :nodoc: declarations are excluded.
This measures entries and adjacent doc comments, not line or branch coverage.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from check_s6_coverage import HELPER, instrument

ROOT = Path(__file__).resolve().parents[1]
SCOPE = {
    "transfer.cr": None,
    "batch_file.cr": None,
    "client_transfers.cr": None,
    "row_binary.cr": None,
    "part_source.cr": None,
    "embedded_batches.cr": None,
    "batch.cr": {"Schema": {"initialize", "empty_batch"}},
    "offline_table.cr": {"OfflineTable": {"scan_typed"}},
}
CHECKS = ("row_binary", "part_source", "embedded_batches", "transfers")


def prepare(base: Path) -> tuple[set[str], set[str]]:
    for directory in ("src", "spec/sdk", "spec/integration", "test/fixtures/public", "scripts"):
        shutil.copytree(ROOT / directory, base / directory,
                        ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
    (base / "src/s6_method_coverage.cr").write_text('require "set"\n' + HELPER)
    (base / "spec/sdk/zz_s7_coverage_spec.cr").write_text(
        'require "spec"\nrequire "../../src/s6_method_coverage"\n'
        'Spec.after_suite { S6MethodCoverage.flush }\n')
    methods, undocumented = set(), set()
    for relative, selection in SCOPE.items():
        path = base / "src/crystal-click/internal" / relative
        lines = path.read_text().splitlines()
        for label, location in instrument(path, relative, selection).items():
            methods.add(label)
            line = int(location.rsplit(":", 1)[1])
            if line < 2 or not lines[line - 2].strip().startswith("# "):
                undocumented.add(label)
    return methods, undocumented


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--clickhouse", action="append", type=Path, help="Executable, repeatable")
    parser.add_argument("--report", type=Path, help="Write a JSON report with source lines")
    parser.add_argument("--gate", action="store_true", help="Require all methods exercised and documented")
    parser.add_argument("--list-only", action="store_true", help="Print the discovered scope without executing it")
    args = parser.parse_args()
    if args.gate and args.list_only:
        parser.error("--gate requires executing the suites and integration checks")
    if not args.list_only and not args.clickhouse:
        parser.error("supply at least one --clickhouse PATH")
    with tempfile.TemporaryDirectory(prefix="crystal-s7-coverage-") as tmp:
        base = Path(tmp).resolve()
        methods, undocumented = prepare(base)
        if args.list_only:
            print("\n".join(sorted(methods)))
            return 0
        logs = base / "hits"
        logs.mkdir()
        env = dict(os.environ, CRYSTAL_CACHE_DIR=str(base / "cache"), S6_COVERAGE_DIR=str(logs))
        binaries = [str(path.resolve(strict=True)) for path in args.clickhouse]
        versions = [subprocess.check_output([binary, "local", "--version"], text=True).strip()
                    for binary in binaries]
        options = [arg for binary in binaries for arg in ("--clickhouse", binary)]
        commands = [["crystal", "spec", "spec/sdk", "spec/integration"]]
        commands += [[sys.executable, "-B", f"scripts/check_{name}.py", *options] for name in CHECKS]
        for command in commands:
            print("Running", " ".join(command), flush=True)
            subprocess.run(command, cwd=base, env=env, check=True)
        hits = {line for log in logs.glob("*.hits") for line in log.read_text().splitlines() if line}
        if hits - methods:
            raise RuntimeError("Unrecognized method IDs in instrumented run")
        uncovered = methods - hits
        report = {"metric": "Explicit public concrete method entries and adjacent doc comments",
                  "versions": versions, "checks": CHECKS, "methods": sorted(methods),
                  "hit": sorted(hits), "uncovered": sorted(uncovered), "undocumented": sorted(undocumented)}
        print(f"Method entries {len(hits)}/{len(methods)}, documented {len(methods)-len(undocumented)}/{len(methods)}")
        for item in sorted(uncovered):
            print("UNCOVERED", item)
        for item in sorted(undocumented):
            print("UNDOCUMENTED", item)
        if args.report:
            args.report.parent.mkdir(parents=True, exist_ok=True)
            args.report.write_text(json.dumps(report, indent=2) + "\n")
        return int(args.gate and bool(uncovered or undocumented))


if __name__ == "__main__":
    raise SystemExit(main())
