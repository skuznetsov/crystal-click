#!/usr/bin/env python3
"""Measure actual S6 method entries in a disposable instrumented source tree.

Example:
  python3 scripts/check_s6_coverage.py --db-src /path/to/db/src \
      --clickhouse /path/to/clickhouse --report /tmp/s6-coverage.json --gate

Scope is explicitly declared public methods, including constructors and
overloads, in the files/classes below. Generated accessors, private/protected
and :nodoc: declarations are excluded. This measures method entry, with no
claim about branches, assertions, or behavior within a method.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
# None means every public declaration in the file. Named entries select a
# specific class, or a single changed method in a shared class.
SCOPE = {
    "native/pool.cr": {"Endpoint": None, "PoolStats": None},
    "cloud.cr": None,
    "session.cr": {"Session": None, "Client": {"session"}},
    "http_client.cr": None,
    "telemetry.cr": None,
    "db_adapter.cr": None,
    "client.cr": {"Client": None},
    "query_handle.cr": {"QueryHandle": None},
    "diagnostics.cr": {"Client": {"inspector"}, "InspectionScope": {"matches?"}},
    "insert.cr": {"InsertReceipt": {"query_id"}, "Client": {"insert", "insert_columns", "insert_batches"}},
    "insert_rows.cr": {"Client": {"insert_rows"}},
}

# Each process writes its own set at exit. No SQL, arguments or data are logged.
HELPER = r'''
module S6MethodCoverage
  @@lock = Mutex.new
  @@hits = Set(String).new

  def self.hit(id : String) : Nil
    @@lock.synchronize { @@hits.add(id) }
    nil
  end

  def self.flush : Nil
    if dir = ENV["S6_COVERAGE_DIR"]?
      hits = @@lock.synchronize { @@hits.to_a.sort }
      name = "#{Process.pid}-#{Time.utc.to_unix_ms}.hits"
      File.write(File.join(dir, name), hits.join("\n") + "\n")
    end
  end
end

at_exit { S6MethodCoverage.flush }
'''

DECL = re.compile(r"^(\s*)(?:(?:private|protected|abstract|final)\s+)?(class|struct|module|record)\s+([A-Z]\w*)")
METHOD = re.compile(r"^(\s*)(?:(private|protected|abstract)\s+)?def\s+([^\s(]+)")
NODOC = re.compile(r"#\s*:nodoc:")


def signature_end(lines: list[str], start: int) -> int:
    """Find the final signature line, honoring balanced delimiters and quotes."""
    stack: list[str] = []
    quote = ""
    escaped = False
    pairs = {"(": ")", "[": "]", "{": "}"}
    for i in range(start, len(lines)):
        for char in lines[i]:
            if quote:
                if escaped:
                    escaped = False
                elif char == "\\":
                    escaped = True
                elif char == quote:
                    quote = ""
            elif char in ('"', "'"):
                quote = char
            elif char == "#":
                break
            elif char in pairs:
                stack.append(pairs[char])
            elif char in ")]}":
                if not stack or stack.pop() != char:
                    raise ValueError(f"unbalanced signature at line {i + 1}")
        if not stack and not quote:
            return i
    raise ValueError(f"unterminated signature at line {start + 1}")


def nodoc(lines: list[str], i: int) -> bool:
    i -= 1
    while i >= 0 and (not lines[i].strip() or lines[i].lstrip().startswith("#")):
        if NODOC.search(lines[i]):
            return True
        i -= 1
    return False


def instrument(path: Path, relative: str, scope) -> dict[str, str]:
    lines = path.read_text().splitlines(keepends=True)
    # Crystal's conventional declaration indentation defines the containing
    # class. Reject malformed signatures instead of silently inserting in one.
    stack: list[tuple[int, str, bool]] = []
    insertions: dict[int, list[str]] = {}
    methods: dict[str, str] = {}
    found: set[tuple[str, str]] = set()
    for i, line in enumerate(lines):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip())
        while stack and indent <= stack[-1][0]:
            stack.pop()
        decl = DECL.match(line)
        if decl:
            stack.append((indent, decl.group(3), nodoc(lines, i) or bool(stack and stack[-1][2])))
            continue
        match = METHOD.match(line)
        if not match or not stack or match.group(2):
            continue
        level, owner, hidden = stack[-1]
        if hidden or nodoc(lines, i) or indent != level + 2:
            continue
        name = match.group(3)
        short = name.removeprefix("self.")
        if scope is not None and (owner not in scope or
                                  scope[owner] is not None and short not in scope[owner]):
            continue
        end = signature_end(lines, i)
        if re.search(r";\s*(?:end|.+\bend\b)", lines[end]):
            raise ValueError(f"inline method unsupported at {relative}:{i + 1}")
        owners = "::".join(s[1] for s in stack if s[1] != "CrystalClick")
        label = f"{relative}:{i + 1} {owners}#{name}"
        methods[label] = f"{relative}:{i + 1}"
        found.add((owner, short))
        # Insert after the signature, never before a multiline parameter list.
        insertions.setdefault(end, []).append(" " * (indent + 2) +
                                             f"S6MethodCoverage.hit({json.dumps(label)})\n")
    if scope is not None:
        for owner, names in scope.items():
            actual = {name for cls, name in found if cls == owner}
            if not actual or (names is not None and not names <= actual):
                raise ValueError(f"scope drift in {relative}: {owner}, missing {sorted((names or set()) - actual)}")
    if not methods:
        raise ValueError(f"no public methods discovered in {relative}")
    if insertions:
        helper = os.path.relpath("src/s6_method_coverage", Path("src/crystal-click/internal") / Path(relative).parent)
        output = [f'require "{helper}"\n']
        for i, line in enumerate(lines):
            output.append(line)
            output.extend(insertions.get(i, []))
        path.write_text("".join(output))
    return methods


def export(base: Path) -> tuple[dict[str, str], list[str]]:
    shutil.copytree(ROOT / "src", base / "src")
    shutil.copytree(ROOT / "spec/sdk", base / "spec/sdk")
    shutil.copytree(ROOT / "spec/db_adapter", base / "spec/db_adapter")
    shutil.copytree(ROOT / "scripts", base / "scripts",
                    ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
    (base / "src/s6_method_coverage.cr").write_text("require \"set\"\n" + HELPER)
    # Crystal Spec runs examples from an at_exit handler. Its registration
    # order can make the helper's at_exit run before the examples. Flush
    # explicitly after each suite as well, preserving hits from the examples.
    for suite in ("sdk", "db_adapter"):
        (base / f"spec/{suite}/zz_s6_method_coverage_spec.cr").write_text(
            'require "spec"\nrequire "../../src/s6_method_coverage"\n'
            'Spec.after_suite { S6MethodCoverage.flush }\n')
    methods: dict[str, str] = {}
    missing = []
    for relative, scope in SCOPE.items():
        path = base / "src/crystal-click/internal" / relative
        if not path.exists():
            missing.append(relative)
            continue
        methods.update(instrument(path, relative, scope))
    return methods, missing


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--db-src", type=Path, required=True, help="crystal-db src directory")
    parser.add_argument("--clickhouse", type=Path, action="append", required=True,
                        help="ClickHouse executable, repeatable")
    parser.add_argument("--report", type=Path, help="Write a JSON report outside the temporary export")
    parser.add_argument("--gate", action="store_true", help="Fail on any unhit method or missing scope file")
    parser.add_argument("--list-only", action="store_true", help="List discovered methods without running checks")
    parser.add_argument("--skip-integration", action="store_true", help="Run specs only")
    args = parser.parse_args()
    if args.gate and (args.skip_integration or args.list_only):
        parser.error("--gate requires executing specs and integration checks")
    binaries = [str(path.resolve(strict=True)) for path in args.clickhouse]
    db_src = args.db_src.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="crystal-s6-coverage-") as tmp:
        # macOS /var is a symlink to /private/var. Canonicalize paths so
        # Crystal cannot load the same file twice via different spellings.
        base = Path(tmp).resolve()
        methods, missing = export(base)
        print(f"Discovered {len(methods)} methods; missing files: {', '.join(missing) or 'none'}", flush=True)
        if args.list_only:
            print("\n".join(methods))
            return 1 if args.gate and missing else 0
        hits_dir = base / "hits"
        hits_dir.mkdir()
        env = os.environ.copy()
        default_path = subprocess.check_output(["crystal", "env", "CRYSTAL_PATH"], text=True).strip()
        env["CRYSTAL_PATH"] = os.pathsep.join((str(base / "src"), default_path, str(db_src)))
        env["CRYSTAL_CACHE_DIR"] = str(base / "cache")
        env["S6_COVERAGE_DIR"] = str(hits_dir)
        # Crystal spec accepts a single directory. Run both suites explicitly.
        commands = [["crystal", "spec", "spec/sdk"],
                    ["crystal", "spec", "-Dcrystal_click_db", "spec/db_adapter"]]
        unavailable_checks = []
        if not args.skip_integration:
            for name in ("deployment", "http_client", "db_adapter"):
                script = base / f"scripts/check_{name}.py"
                if script.exists():
                    cmd = ["python3", str(script)]
                    if name == "db_adapter":
                        cmd += ["--db-src", str(db_src)]
                    for binary in binaries:
                        cmd += ["--clickhouse", binary]
                    commands.append(cmd)
                else:
                    print(f"Unavailable integration check: {script.name}", flush=True)
                    unavailable_checks.append(script.name)
        failed = []
        for command in commands:
            print("Running", " ".join(command), flush=True)
            result = subprocess.run(command, cwd=base, env=env)
            if result.returncode:
                failed.append({"command": command, "exit": result.returncode})
        hits: set[str] = set()
        for log in hits_dir.glob("*.hits"):
            hits.update(line for line in log.read_text().splitlines() if line)
        unknown = hits - methods.keys()
        if unknown:
            raise RuntimeError(f"coverage log contains unknown method IDs: {sorted(unknown)}")
        uncovered = sorted(methods.keys() - hits)
        scope_json = {file: None if spec is None else
                      {owner: None if names is None else sorted(names) for owner, names in spec.items()}
                      for file, spec in SCOPE.items()}
        report = {"scope": scope_json, "missing": missing, "unavailable_checks": unavailable_checks,
                  "integration_skipped": args.skip_integration, "methods": sorted(methods),
                  "hit": sorted(hits), "uncovered": uncovered, "failed": failed}
        print(f"Method entries: {len(hits)}/{len(methods)}", flush=True)
        for method in uncovered:
            print("UNCOVERED", method)
        if args.report:
            args.report.write_text(json.dumps(report, indent=2) + "\n")
        return 1 if failed or (args.gate and (uncovered or missing or unavailable_checks)) else 0


if __name__ == "__main__":
    raise SystemExit(main())
