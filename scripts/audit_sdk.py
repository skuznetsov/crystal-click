#!/usr/bin/env python3
"""Audit the SDK's generated public API, examples and method entries.

Run from a clean source snapshot. Each named ClickHouse binary runs locally in
disposable directories. A successful exit means the checks ran successfully.
The JSON separately reports gaps, including methods the tests never entered.
Use --gate to fail on any uncovered explicit public method or missing API
type/method comment. Generated accessors, private code and branch coverage
are outside this method-entry inventory.
"""
from __future__ import annotations

import argparse
from collections import defaultdict
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

from build_sdk_docs import API_TYPES, ROOT, build
from check_s6_coverage import HELPER, signature_end

CHECKS = ("native_client", "native_types", "native_inspector", "native_insert",
          "deployment", "http_client", "db_adapter", "row_binary", "part_source",
          "embedded_batches", "transfers")


def definition_line(lines: list[str], line: int, name: str) -> int:
    if line > 1 and not lines[line - 1].lstrip().startswith(("def ", "abstract def ")):
        signature = rf"^\s*def {re.escape(name)}(?=[\s(]|$)"
        if re.match(signature, lines[line - 2]):
            return line - 1
    return line


def documented_method(lines: list[str], line: int, member: dict) -> bool:
    """Require a local comment as well as compiler-visible documentation."""
    return (line > 1 and bool(member.get("doc", "").strip()) and
            lines[line - 2].lstrip().startswith("#") and bool(lines[line - 2].lstrip("# ").strip()))


def discover(program: dict) -> tuple[dict, dict]:
    """Match compiler-indexed members to explicit public defs at source locations."""
    types, methods, concrete = {}, {}, {}
    pending = [program]
    while pending:
        node = pending.pop()
        pending.extend(node.get("types", []))
        name = node.get("full_name", "")
        if not name.startswith("CrystalClick::"):
            continue
        types[name] = bool(node.get("doc", "").strip())
        for group in ("constructors", "class_methods", "instance_methods"):
            for member in node.get(group, []):
                location = member.get("location") or {}
                path = location.get("filename", "")
                line = location.get("line_number")
                if not path.startswith("src/crystal-click/internal/") or not line:
                    continue
                lines = (ROOT / path).read_text().splitlines()
                # A documented method inside a record macro can point to its
                # first body line in Crystal's index. Recover only an adjacent
                # explicit signature with the same name, never an accessor.
                line = definition_line(lines, line, member["name"])
                source = lines[line - 1].lstrip()
                if not source.startswith(("def ", "abstract def ")):
                    continue
                if (member.get("def") or {}).get("visibility") not in (None, "Public"):
                    continue
                label = f"{path}:{line} {name}#{member['name']}"
                if label in methods:
                    raise ValueError(f"duplicate definition in index: {label}")
                methods[label] = (name, documented_method(lines, line, member))
                if source.startswith("def "):
                    concrete[label] = (path, line - 1)
    landing = {"CrystalClick::" + item.replace("/", "::") for item in API_TYPES}
    if not landing <= types.keys() or not concrete:
        raise ValueError("incomplete SDK API index")

    def describe(scope):
        selected = [key for key, (name, _) in methods.items() if name in scope]
        return {"types": len(scope), "missing_type_docs": sorted(t for t in scope if not types[t]),
                "methods": len(selected), "missing_method_docs": sorted(k for k in selected if not methods[k][1])}

    return {"all": describe(types), "landing": describe(landing)}, concrete


def instrument(base: Path, methods: dict) -> None:
    for path in ("src", "spec/sdk", "spec/db_adapter", "spec/integration", "scripts", "test/fixtures/public"):
        shutil.copytree(ROOT / path, base / path, ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
    (base / "src/s6_method_coverage.cr").write_text('require "set"\n' + HELPER)
    for suite in ("sdk", "db_adapter"):
        (base / f"spec/{suite}/zz_audit_spec.cr").write_text(
            'require "spec"\nrequire "../../src/s6_method_coverage"\n'
            'Spec.after_suite { S6MethodCoverage.flush }\n')
    files = defaultdict(list)
    for label, (path, index) in methods.items():
        files[path].append((index, label))
    for path, definitions in files.items():
        file = base / path
        lines = file.read_text().splitlines(keepends=True)
        for index, label in sorted(definitions, reverse=True):
            end = signature_end(lines, index)
            indent = len(lines[index]) - len(lines[index].lstrip()) + 2
            lines.insert(end + 1, " " * indent + f"S6MethodCoverage.hit({json.dumps(label)})\n")
        helper = os.path.relpath(base / "src/s6_method_coverage", file.parent)
        file.write_text(f'require "{helper}"\n' + "".join(lines))


def audit(base: Path, db: Path, binaries: list[str]) -> dict:
    site = base / "site"
    build(site, db)
    docs, methods = discover(json.loads((site / "api/index.json").read_text())["program"])
    print(f"Indexed {len(methods)} explicit concrete methods", flush=True)
    paths = subprocess.check_output(["crystal", "env", "CRYSTAL_PATH"], text=True).strip()
    env = dict(os.environ, CRYSTAL_CACHE_DIR=str(base / "cache"))
    env["CRYSTAL_PATH"] = os.pathsep.join((str(ROOT / "src"), paths, str(db)))
    guide = (ROOT / "docs/sdk-guide.md").read_text()
    examples = re.findall(r"^```crystal\n(.*?)^```$", guide, re.M | re.S)
    for i, source in enumerate(examples, 1):
        snippet = base / f"example_{i}.cr"
        snippet.write_text(source)
        subprocess.run(["crystal", "build", "--no-codegen", snippet.name], cwd=base, env=env, check=True)
    print(f"Checked {len(examples)} standalone examples", flush=True)
    instrument(base, methods)
    env["CRYSTAL_PATH"] = os.pathsep.join((str(base / "src"), paths, str(db)))
    covered = set()
    stages = {}

    def run(stage, command):
        hits = base / "hits" / stage
        hits.mkdir(parents=True)
        print(f"Running {stage}", flush=True)
        subprocess.run(command, cwd=base, env=dict(env, S6_COVERAGE_DIR=str(hits)), check=True)
        found = {s for file in hits.glob("*.hits") for s in file.read_text().splitlines() if s}
        if not found or found - methods.keys():
            raise ValueError(f"missing or unknown hits for {stage}: {found - methods.keys()}")
        covered.update(found)
        stages[stage] = sorted(found)
        print(f"{stage} entered {len(found)} methods, cumulative {len(covered)}/{len(methods)}", flush=True)

    run("spec", ["crystal", "spec", "spec/sdk", "spec/integration"])
    run("db_spec", ["crystal", "spec", "-Dcrystal_click_db", "spec/db_adapter"])
    flags = []
    versions = []
    for i, binary in enumerate(binaries):
        versions.append(subprocess.check_output([binary, "local", "--version"], text=True).strip())
        flags.extend(["--clickhouse", binary])
        run(f"native_format_{i}", [sys.executable, "-B", "scripts/check_native_format.py", "--clickhouse", binary])
    for name in CHECKS:
        extra = ["--db-src", str(db)] if name == "db_adapter" else []
        run(name, [sys.executable, "-B", f"scripts/check_{name}.py", *extra, *flags])
    return {"versions": versions, "examples": len(examples), "docs": docs, "methods": sorted(methods),
            "entered": sorted(covered), "uncovered": sorted(methods.keys() - covered), "by_stage": stages}


def coverage_gaps(report: dict) -> list[str]:
    """Recompute the set difference from raw entries before accepting a report."""
    methods, entered = set(report["methods"]), set(report["entered"])
    scope = report["docs"]["all"]
    if not methods or not scope["types"] or scope["methods"] < len(methods):
        return ["empty or inconsistent SDK inventory"]
    if entered - methods:
        return ["unknown method entries"]
    gaps = [f"UNCOVERED {name}" for name in sorted(methods - entered)]
    gaps.extend(f"UNDOCUMENTED {name}" for key in ("missing_type_docs", "missing_method_docs")
                for name in scope[key])
    return gaps


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--db-src", required=True, type=Path)
    parser.add_argument("--clickhouse", required=True, action="append", type=Path)
    parser.add_argument("--report", required=True, type=Path)
    parser.add_argument("--gate", action="store_true", help="Require complete method entries and API comments")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="sdk-audit-") as tmp:
        result = audit(Path(tmp).resolve(), args.db_src.resolve(strict=True),
                       [str(b.resolve(strict=True)) for b in args.clickhouse])
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(result, indent=2) + "\n")
    print(f"Entered {len(result['entered'])}/{len(result['methods'])} methods")
    docs = result["docs"]["all"]
    for noun, missing in (("types", "missing_type_docs"), ("methods", "missing_method_docs")):
        print(f"Documented {docs[noun] - len(docs[missing])}/{docs[noun]} {noun}")
    gaps = coverage_gaps(result)
    for gap in gaps:
        print(gap)
    if args.gate and gaps:
        raise SystemExit("Incomplete SDK API coverage")


if __name__ == "__main__":
    main()
