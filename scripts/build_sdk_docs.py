#!/usr/bin/env python3
"""Build the offline CrystalClick guides and both API references."""

from __future__ import annotations

import argparse
from functools import lru_cache
import hashlib
import html
from html.parser import HTMLParser
import json
import os
from pathlib import Path
import re
import shutil
from string import Template
import subprocess
import sys
import tempfile
import unicodedata
from urllib.parse import quote, unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ".sdk-docs-manifest.json"
ASSETS = ROOT / "scripts/site"
VERSION = re.search(r"^version: (\d+\.\d+\.\d+)$", (ROOT / "shard.yml").read_text(), re.M)[1]
REPO = "https://github.com/skuznetsov/crystal-click"
SOURCE_MARKER = "__crystal_click_source__"
BENCHMARK_DIR = ROOT / "benchmarks/clickhouse_read_rows"
# These benchmark sources changed after the latest shard tag. Keep the
# measured harness and driver beside the CSV files in the offline site.
BENCHMARK_DOWNLOADS = (
    BENCHMARK_DIR / "read_rows.cpp", ROOT / "scripts/compact_nested_read_rows.py",
    BENCHMARK_DIR / "CMakeLists.txt", BENCHMARK_DIR / "register.cmake", BENCHMARK_DIR / "NativeReadAllocations.h",
    BENCHMARK_DIR / "WidePhases.h",
    ROOT / "benchmarks/mergetree_types/wide-reuse.csv",
    ROOT / "benchmarks/mergetree_types/wide-reuse-batches.csv",
    ROOT / "benchmarks/mergetree_types/wide-reuse.json.gz",
    ROOT / "benchmarks/mergetree_wide_reuse.cr", ROOT / "benchmarks/mergetree_wide_reuse_batches.cr",
    ROOT / "scripts/benchmark_wide_reuse.py", ROOT / "scripts/benchmark_wide_reuse_batches.py",
    ROOT / "scripts/report_wide_reuse.py",
    ROOT / "benchmarks/mergetree_types/wide-warm.csv",
    ROOT / "benchmarks/mergetree_types/wide-warm.json.gz",
    ROOT / "scripts/benchmark_wide_warm.py", ROOT / "scripts/wide_warm_build.py",
    ROOT / "scripts/report_wide_warm.py",
    ROOT / "benchmarks/mergetree_wide_hot_phases.cr",
    ROOT / "benchmarks/mergetree_wide_scale.cr", ROOT / "benchmarks/mergetree_wide_scale_writer.cr",
    ROOT / "scripts/benchmark_wide_scale.py", ROOT / "scripts/report_wide_scale.py",
    ROOT / "scripts/wide_scale_build.py",
    ROOT / "benchmarks/mergetree_wide_pack.cr", ROOT / "scripts/benchmark_wide_pack.py",
    ROOT / "scripts/report_wide_pack.py", ROOT / "scripts/wide_pack_build.py",
    ROOT / "benchmarks/mergetree_types/wide-pack-writes.csv",
    *(ROOT / "benchmarks/mergetree_types" / f"wide-{study}.{ext}"
      for study in ("hot", "hot-phases", "graviton", "scale", "pack") for ext in ("csv", "json.gz")),
    *(ROOT / "scripts" / name for name in ("benchmark_wide_hot.py", "report_wide_hot.py",
                                          "report_wide_hot_phases.py", "benchmark_wide_graviton.py",
                                          "report_wide_graviton.py")),
    ROOT / "benchmarks/mergetree_types/wide-first-use.csv",
    ROOT / "benchmarks/mergetree_types/wide-first-use.json.gz",
    ROOT / "benchmarks/wide_lz4_decode.cpp", ROOT / "benchmarks/wide_lz4_decode.cr",
    *(ROOT / "scripts" / name for name in ("benchmark_wide_first_use.py", "report_wide_first_use.py",
                                          "wide_cache_build.py", "benchmark_wide_match_copy.py",
                                          "benchmark_wide_server_cache.py", "wide_lz4_compare.py",
                                          "profile_compact_lz4_sequences.py")),
    ROOT / "benchmarks/mergetree_types/wide-phases.csv",
    ROOT / "benchmarks/mergetree_types/wide-phases.json.gz",
    *(ROOT / "scripts" / name for name in ("benchmark_wide_phases.py", "report_wide_phases.py",
                                          "wide_phase_build.py", "wide_phase_compression.py",
                                          "wide_phase_allocations.py")),
    ROOT / "benchmarks/mergetree_types/wide-ownership.csv",
    ROOT / "benchmarks/mergetree_types/wide-ownership.json.gz",
    ROOT / "benchmarks/mergetree_wide_ownership.cr",
    ROOT / "scripts/benchmark_wide_ownership.py", ROOT / "scripts/report_wide_ownership.py",
    ROOT / "benchmarks/mergetree_types/wide-direct.csv",
    ROOT / "benchmarks/mergetree_types/wide-direct.json.gz",
    ROOT / "benchmarks/mergetree_wide_direct.cr",
    *(ROOT / "scripts" / name for name in ("build_wide_direct.py", "benchmark_wide_direct.py", "report_wide_direct.py")),
    ROOT / "benchmarks/mergetree_types/wide-rowbinary.csv",
    ROOT / "benchmarks/mergetree_types/wide-rowbinary.json.gz",
    *(ROOT / "scripts" / name for name in ("build_wide_rowbinary.py", "benchmark_wide_rowbinary.py",
                                          "mergetree_rowbinary_server.py", "report_wide_rowbinary.py",
                                          "parallel_scan_benchmark.py")),
    ROOT / "scripts/build_mergetree_reference.py",
    ROOT / "benchmarks/mergetree_types/summary.csv",
    ROOT / "benchmarks/mergetree_types/wide-numeric.json.gz",
    ROOT / "benchmarks/mergetree_wide_numeric.cr",
    *(ROOT / "benchmarks/mergetree_types" / f"{host}-{source}.json.gz"
      for host in ("linux-x86_64", "macos-arm64") for source in ("26.12", "27.1")),
    *(ROOT / "scripts" / name for name in ("mergetree_types.py", "mergetree_types_cases.py",
                                          "report_mergetree_types.py")),
    *sorted((ROOT / "benchmarks").glob("mergetree_types*.cr")),
    ROOT / "scripts/compare_mergetree_allocators.py",
    BENCHMARK_DIR / "allocator-pairs-linux-x86_64.jsonl", BENCHMARK_DIR / "scans.csv",
    *(BENCHMARK_DIR / f"scans-linux-x86_64-{version}-{allocator}.csv"
      for version in ("26.12", "27.1") for allocator in ("jemalloc", "musl")),
)
REFERENCES = {
    "library": ROOT / "docs/library-guide.md",
    "examples": ROOT / "examples/README.md",
    "storage-reference": ROOT / "docs/storage-reference.md",
    "mergetree-benchmark": ROOT / "docs/mergetree-benchmark.md",
    "mergetree-benchmark-linux": ROOT / "docs/mergetree-benchmark-linux.md",
    "mergetree-types": ROOT / "docs/mergetree-types.md",
    "mergetree-wide-rowbinary": ROOT / "docs/mergetree-wide-rowbinary.md",
    "mergetree-wide-ownership": ROOT / "docs/mergetree-wide-ownership.md",
    "mergetree-wide-first-use": ROOT / "docs/mergetree-wide-first-use.md",
    "mergetree-wide-reuse": ROOT / "docs/mergetree-wide-reuse.md",
    "mergetree-wide-warm": ROOT / "docs/mergetree-wide-warm.md",
    "mergetree-wide-hot": ROOT / "docs/mergetree-wide-hot.md",
    "mergetree-wide-scale": ROOT / "docs/mergetree-wide-scale.md",
    "mergetree-wide-pack": ROOT / "docs/mergetree-wide-pack.md",
    "mergetree-wide-phases": ROOT / "docs/mergetree-wide-phases.md",
    "clickhouse-server-performance": ROOT / "docs/CLICKHOUSE_SERVER_PERFORMANCE.md",
    "mergetree-wide-direct": ROOT / "docs/mergetree-wide-direct.md",
    "mergetree-design": ROOT / "docs/sdd/09-mergetree-performance.md",
    "releases": ROOT / "CHANGELOG.md",
    "getting-started": ROOT / "docs/sdk-guide.md",
    "architecture": ROOT / "docs/sdd/00-crystal-click-sdk.md",
    "observability": ROOT / "docs/sdd/01-query-observability.md",
    "qualification": ROOT / "docs/sdd/02-reference-probes.md",
    "transfers": ROOT / "docs/sdd/04-transfers.md",
    "deployment": ROOT / "docs/sdd/03-deployment.md",
    "read-cost": ROOT / "docs/sdd/08-native-read-cost.md",
    "platform": ROOT / "docs/sdd/07-platform-qualification.md",
    "hardening": ROOT / "docs/sdd/06-production-hardening.md",
    "readiness": ROOT / "docs/sdd/05-production-audit.md",
}
TITLES = {
    "getting-started": "Client quickstart",
    "library": "Storage and data movement",
    "storage-reference": "Storage profiles",
    "mergetree-benchmark": "MergeTree benchmark",
    "mergetree-benchmark-linux": "MergeTree on Linux x86-64",
    "mergetree-types": "MergeTree reads by type",
    "mergetree-wide-rowbinary": "Wide reads and RowBinary costs",
    "mergetree-wide-ownership": "Wide output ownership and GC",
    "mergetree-wide-first-use": "WidePart open, MarkCache and LZ4",
    "mergetree-wide-reuse": "Reuse a checked WidePart",
    "mergetree-wide-warm": "WidePart and ClickHouse 27.1 with warm marks",
    "mergetree-wide-hot": "Repeated Wide reads with both readers retained",
    "mergetree-wide-scale": "One Wide part writer and parallel readers",
    "mergetree-wide-pack": "Wide part packing, writes and parallel reads",
    "mergetree-wide-phases": "Inside a Wide readRows call",
    "clickhouse-server-performance": "ClickHouse Server performance notes",
    "mergetree-wide-direct": "Wide numeric reads into reusable buffers",
    "mergetree-design": "MergeTree benchmark design",
    "examples": "Runnable storage examples",
    "releases": "Release notes",
    "architecture": "SDK architecture",
    "observability": "Query observability",
    "qualification": "Reference probes",
    "deployment": "Deployment profiles",
    "transfers": "Batch transfers and recovery",
    "read-cost": "Native read costs and buffer ownership",
    "platform": "Platform and sustained-load checks",
    "hardening": "S8 production hardening",
    "readiness": "S1–S7 audit baseline",
}
API_TYPES = {
    "Client": "Native queries, writes, and bounded connection pools.",
    "QueryHandle": "Progress snapshots, cancellation and terminal outcomes.",
    "Inspector": "Query history, live status, plan and pipeline diagnostics.",
    "Native/Reader": "Decode bounded Native blocks from IO or an immutable binary String.",
    "Native/Writer": "Write Native blocks with an independent encoded byte limit.",
    "Native/Limits": "Choose per-block shape, wire and expanded buffer limits.",
    "Native/AllocationBudget": "Share a cumulative buffer allowance across retained blocks.",
    "Batch": "Retained batches, typed columns and mapping from Crystal records.",
    "Column": "Read-only byte views, detached copies and logical row access.",
    "InsertReceipt": "Understand confirmation, rejection and uncertain delivery.",
    "Session": "A pinned connection for temporary tables and settings.",
    "Endpoint": "Equivalent Native replicas and routing.",
    "HTTPClient": "Bounded HTTP and HTTPS exchanges.",
    "Cloud": "Verified TLS profiles for a service hostname.",
    "Telemetry": "Bounded metrics and optional sanitized spans.",
    "Transfer": "Move one ordered stream and retain partial receipts.",
    "QuerySource": "Stream a Native SELECT with the terminal query outcome.",
    "InsertSink": "Collect a synchronous Native or HTTP receipt per batch.",
    "RowBinary/Reader": "Read headerless rows against a supplied schema.",
    "RowBinary/Writer": "Encode exact types, ordered maps and nullable values.",
    "FileSource": "Decode files and streams with row and byte positions.",
    "BatchFile": "Publish a complete new file without overwriting a path.",
    "PartSource": "Copy typed Wide and Compact batches with mark coordinates.",
    "OfflineSource": "Read selected columns from a quiescent offline catalog.",
    "EmbeddedSource": "Read committed parts with physical hash checks.",
    "EmbeddedSink": "Publish a sorted batch as one embedded part.",
}
SOURCE_TYPES = {
    "src/crystal-click/internal/native/limits.cr": "Native/Limits",
    "src/crystal-click/internal/native/reader.cr": "Native/Reader",
    "src/crystal-click/internal/native/writer.cr": "Native/Writer",
    "src/crystal-click/internal/batch.cr": "Batch",
    "src/crystal-click/internal/transfer.cr": "Transfer",
    "src/crystal-click/internal/client_transfers.cr": "QuerySource",
    "src/crystal-click/internal/row_binary.cr": "RowBinary/Reader",
    "src/crystal-click/internal/batch_file.cr": "BatchFile",
    "src/crystal-click/internal/part_source.cr": "PartSource",
    "src/crystal-click/internal/embedded_batches.cr": "EmbeddedSource",
    "src/crystal-click/internal/client.cr": "Client",
    "src/crystal-click/internal/query_handle.cr": "QueryHandle",
    "src/crystal-click/internal/inspector.cr": "Inspector",
    "src/crystal-click/internal/diagnostics.cr": "Inspector",
    "src/crystal-click/internal/insert.cr": "InsertReceipt",
    "src/crystal-click/internal/buffered_inserter.cr": "BufferedInserter",
    "src/crystal-click/internal/session.cr": "Session",
    "src/crystal-click/internal/native/pool.cr": "Endpoint",
    "src/crystal-click/internal/http_client.cr": "HTTPClient",
    "src/crystal-click/internal/cloud.cr": "Cloud",
    "src/crystal-click/internal/telemetry.cr": "Telemetry",
    "src/crystal-click/internal/db_adapter.cr": "DBConnection",
}
STORAGE_TYPES = ("OfflineCatalog", "OfflineTable", "TypedPartTable", "WidePart", "CompactPartTable",
                 "WidePartWriter", "CompactPartWriter", "EmbeddedMergeTreeTable")


@lru_cache(maxsize=64)
def markdown_anchors(text: str) -> dict[str, int]:
    """Map GitHub-style Markdown heading slugs and explicit anchors to source lines."""
    anchors: dict[str, int] = {}
    headings: set[str] = set()
    lines = text.splitlines()
    fence = ""
    for index, line in enumerate(lines):
        marker = re.match(r"^ {0,3}(`{3,}|~{3,})", line)
        if marker:
            token = marker[1]
            if not fence:
                fence = token
            elif token[0] == fence[0] and len(token) >= len(fence):
                fence = ""
            continue
        if fence:
            continue
        for explicit in re.finditer(r'<a\s+(?:[^>]*?\s)?(?:id|name)=["\']([^"\']+)["\']', line, re.I):
            anchors[html.unescape(explicit[1])] = index + 1
        atx = re.match(r"^ {0,3}#{1,6}(?:[ \t]+|$)(.*)$", line)
        if atx:
            title = re.sub(r"[ \t]+#+[ \t]*$", "", atx[1]).strip()
            number = index + 1
        elif (index and re.fullmatch(r" {0,3}(?:=+|-+)[ \t]*", line)
              and lines[index - 1].strip() and not re.match(r"^ {0,3}(?:[#>*+-]|\d+\.)\s", lines[index - 1])):
            title, number = lines[index - 1].strip(), index
        else:
            continue
        # Link destinations and Markdown delimiters do not appear in the heading text.
        title = re.sub(r"!?\[([^\]]+)\]\([^)]*\)", r"\1", title)
        title = re.sub(r"!?\[([^\]]+)\]\[[^\]]*\]", r"\1", title)
        title = html.unescape(re.sub(r"<[^>]+>", "", title)).lower()
        slug = "".join(c for c in title if c.isalnum() or c in "-_ " or
                       unicodedata.category(c).startswith("M")).replace(" ", "-")
        candidate, suffix = slug, 0
        while candidate in headings:
            suffix += 1
            candidate = f"{slug}-{suffix}"
        if candidate:
            headings.add(candidate)
            anchors[candidate] = number
    return anchors


@lru_cache(maxsize=1024)
def source_line_count(data: bytes) -> int:
    return data.count(b"\n") + int(bool(data) and not data.endswith(b"\n"))


def validate_fragment(path: str, data: bytes, fragment: str) -> None:
    """Validate source line ranges and Markdown heading fragments against these bytes."""
    if not fragment:
        return
    name = unquote(fragment.removeprefix("#"))
    lines = re.fullmatch(r"L(\d+)(?:-L(\d+))?", name)
    if lines:
        start, end = int(lines[1]), int(lines[2] or lines[1])
        if not 1 <= start <= end <= source_line_count(data):
            raise ValueError(f"Missing source line: {path}{fragment}")
    elif path.lower().endswith(".md") and name not in markdown_anchors(data.decode("utf-8")):
        raise ValueError(f"Missing Markdown anchor: {path}{fragment}")


class SourceLinks:
    """Resolve source links against the actual revision, with offline snapshots for local changes."""

    def __init__(self, root: Path, site: Path, version: str) -> None:
        self.root, self.site = root.resolve(), site.resolve()
        self.git = shutil.which("git")
        self.ref: str | None = None
        self.trees: dict[str, dict[str, str]] = {}
        self.files: dict[str, bool] = {}
        self.contents: dict[str, bytes] = {}
        self.blobs: dict[str, bytes] = {}
        self.checked_urls: set[str] = set()
        self.object_format = "sha1"
        if not self.git or self.git_output("rev-parse", "--show-toplevel") != str(self.root):
            self.git = None
            return
        head = self.commit("HEAD")
        if not head:
            self.git = None
            return
        tag = f"v{version}"
        self.ref = tag if self.commit(f"refs/tags/{tag}") == head else head
        self.object_format = self.git_output("rev-parse", "--show-object-format") or "sha1"

    def git_output(self, *args: str) -> str | None:
        if not self.git:
            return None
        result = subprocess.run([self.git, "-C", str(self.root), *args], capture_output=True, text=True)
        return result.stdout.strip() if result.returncode == 0 else None

    def commit(self, ref: str) -> str | None:
        return self.git_output("rev-parse", "--verify", "--quiet", "--end-of-options", f"{ref}^{{commit}}")

    def tree(self, ref: str) -> dict[str, str]:
        if ref not in self.trees:
            commit = self.commit(ref)
            if not commit:
                raise ValueError(f"Unknown source revision: {ref}")
            result = subprocess.run([self.git, "-C", str(self.root), "ls-tree", "-r", "-z", "--full-tree", commit],
                                    capture_output=True, check=True)
            entries = {}
            for entry in result.stdout.split(b"\0"):
                if entry:
                    metadata, path = entry.split(b"\t", 1)
                    mode, kind, oid = metadata.split()
                    if kind == b"blob" and mode in (b"100644", b"100755"):
                        entries[os.fsdecode(path)] = oid.decode("ascii")
            self.trees[ref] = entries
        return self.trees[ref]

    def matches_revision(self, relative: str, data: bytes) -> bool:
        if relative not in self.files:
            oid = hashlib.new(self.object_format, b"blob " + str(len(data)).encode() + b"\0" + data).hexdigest()
            self.files[relative] = bool(self.ref and self.tree(self.ref).get(relative) == oid)
            if self.files[relative]:
                self.blobs[oid] = data
        return self.files[relative]

    def link(self, relative: str, page: Path, fragment: str = "") -> str:
        path = (self.root / relative).resolve()
        if not path.is_relative_to(self.root) or not path.is_file():
            raise ValueError(f"Missing source target: {relative}")
        relative = path.relative_to(self.root).as_posix()
        if relative not in self.contents:
            self.contents[relative] = path.read_bytes()
        data = self.contents[relative]
        validate_fragment(relative, data, fragment)
        if self.matches_revision(relative, data):
            return f"{REPO}/blob/{self.ref}/{quote(relative, safe='/')}{fragment}"

        # A dirty or archived checkout has no remotely addressable version of
        # this file. Keep its source links useful in the generated offline site.
        destination = self.site / "sources" / (relative + ".html")
        if not destination.exists():
            destination.parent.mkdir(parents=True, exist_ok=True)
            source = data.decode("utf-8", errors="replace")
            lines = source.splitlines() or [""]
            anchors: dict[int, list[str]] = {}
            if relative.lower().endswith(".md"):
                for name, line in markdown_anchors(source).items():
                    anchors.setdefault(line, []).append(name)
            def render_line(i: int, line: str) -> str:
                ids = "".join(f'<span id="{html.escape(name, quote=True)}"></span>' for name in anchors.get(i, []))
                return f'<span id="L{i}">{ids}<a href="#L{i}">{i:4}</a> {html.escape(line)}</span>'
            body = "\n".join(render_line(i, line) for i, line in enumerate(lines, 1))
            destination.write_text('<!doctype html><meta charset="utf-8">'
                                   f'<title>{html.escape(relative)}</title>'
                                   '<style>pre{line-height:1.5}a{color:#777;text-decoration:none}'
                                   'span:target{background:#ffe7a0}</style>'
                                   f'<h1>{html.escape(relative)}</h1><pre>{body}</pre>\n', encoding="utf-8")
        # GitHub line ranges keep their complete fragment in the offline page.
        line_range = re.fullmatch(r"#L(\d+)-L(\d+)", fragment)
        if line_range:
            text = destination.read_text(encoding="utf-8")
            anchor = f"L{line_range[1]}-L{line_range[2]}"
            if f'id="{anchor}"' not in text:
                text = text.replace(f'<span id="L{line_range[1]}">',
                                    f'<span id="{anchor}"></span><span id="L{line_range[1]}">', 1)
                destination.write_text(text, encoding="utf-8")
        local = os.path.relpath(destination, page.parent.resolve()).replace(os.sep, "/")
        return quote(local, safe="/.") + fragment

    def verify_url(self, url: str) -> None:
        """Check repository blob links against the referenced Git tree, not the working tree."""
        if url in self.checked_urls:
            return
        prefix = "/skuznetsov/crystal-click/blob/"
        parsed = urlsplit(url)
        if parsed.netloc != "github.com" or not parsed.path.startswith(prefix):
            return
        ref, separator, path = unquote(parsed.path.removeprefix(prefix)).partition("/")
        if not separator or not self.git or path not in self.tree(ref):
            raise ValueError(f"Missing source in Git revision: {url}")
        if parsed.fragment:
            oid = self.tree(ref)[path]
            if oid not in self.blobs:
                result = subprocess.run([self.git, "-C", str(self.root), "cat-file", "blob", oid],
                                        capture_output=True, check=True)
                self.blobs[oid] = result.stdout
            validate_fragment(path, self.blobs[oid], "#" + parsed.fragment)
        self.checked_urls.add(url)


def resolve_site_sources(site: Path, links: SourceLinks) -> None:
    """Replace compiler source placeholders in pages and API indexes."""
    prefix = f"{REPO}/blob/{SOURCE_MARKER}/"
    pattern = re.compile(re.escape(prefix) + r'([^"\'<>\s#]+)(#[^"\'<>\s]*)?')
    paths = [path for path in site.rglob("*") if path.is_file() and path.suffix in (".html", ".json", ".js", ".css")]
    for path in paths:
        document = path.read_text(encoding="utf-8")
        if prefix not in document:
            continue

        def replace(match: re.Match[str]) -> str:
            target = unquote(html.unescape(match.group(1)))
            return links.link(target, path, match.group(2) or "")

        path.write_text(pattern.sub(replace, document), encoding="utf-8")


def template(name: str, **values: str) -> str:
    text = (ASSETS / name).read_text(encoding="utf-8")
    return Template(text).substitute(version=VERSION, **values)


def page(title: str, body: str, prefix: str = "") -> str:
    return template("layout.html", title=html.escape(title), body=body, prefix=prefix)


def landing(with_db: bool) -> str:
    def chips(folder, names):
        return "".join(f'<a href="{folder}/CrystalClick/{name}.html">{name.replace("/", "::")}</a>'
                       for name in names)

    client = ["Client", "QueryHandle", "Inspector", "InsertReceipt", "Batch", "Column", "Native/Reader",
              "Native/Writer", "HTTPClient", "Transfer"]
    if with_db:
        client.append("DBConnection")
    guides = "".join(f'<a href="guides/{slug}.html">{title}<span>→</span></a>'
                     for slug, title in TITLES.items() if slug not in ("getting-started", "library", "releases"))
    return page("ClickHouse for Crystal", template("home.html", client_links=chips("api", client),
                storage_links=chips("storage", STORAGE_TYPES), guides=guides))


def run_docs(cwd: Path, output: Path, sources: list[str], env: dict[str, str]) -> None:
    name = "CrystalClick Storage" if output.name == "storage" else "CrystalClick SDK"
    command = ["crystal", "docs", *sources, f"--project-name={name}", f"--project-version={VERSION}",
               f"--source-refname={SOURCE_MARKER}", "--source-url-pattern=" + REPO + "/blob/%{refname}/%{path}#L%{line}",
               f"--output={output}", "--no-color"]
    subprocess.run(command, cwd=cwd, env=env, check=True)


def build_reference(project: Path, site: Path, folder: str, source: str, env: dict[str, str],
                    with_db: bool = False) -> None:
    storage = folder == "storage"
    types = STORAGE_TYPES if storage else API_TYPES
    guide = "library" if storage else "getting-started"
    title = "Storage" if storage else "Client and formats"
    links = [f"- [{name.replace('/', '::')}](CrystalClick/{name}.html)" +
             ("" if storage else " — " + API_TYPES[name]) for name in types]
    if with_db:
        links.append("- [DBConnection](CrystalClick/DBConnection.html) — Optional crystal-db adapter.")
    (project / "README.md").write_text(f"# {title} API\n\n" + "\n".join(links) + "\n", encoding="utf-8")
    run_docs(project, site / folder, [source], env)
    for path in (site / folder).rglob("*.html"):
        prefix = "../" * len(path.relative_to(site).parent.parts)
        back = (f'<nav aria-label="CrystalClick"><a href="{prefix}index.html">CrystalClick</a> / '
                f'<a href="{prefix}guides/{guide}.html">{title} guide</a> / '
                f'<a href="{prefix}index.html#reference">Both API references</a></nav>')
        doc = path.read_text(encoding="utf-8")
        icon = f'<link rel="icon" href="{prefix}assets/mark.svg" type="image/svg+xml">'
        doc = doc.replace("</head>", icon + "\n</head>", 1)
        marker = '<div class="main-content">'
        if marker not in doc and path.name != "404.html":
            raise ValueError(f"Missing API content in {path}")
        path.write_text(doc.replace(marker, marker + back, 1), encoding="utf-8")


def render_tables(content: str) -> str:
    """Keep Crystal-rendered cell markup when its Markdown parser emits a pipe paragraph."""
    def convert(match: re.Match[str]) -> str:
        rows = match.group(1).splitlines()
        if len(rows) < 2 or not re.fullmatch(r"\|(?:\s*:?-{3,}:?\s*\|)+", rows[1]):
            return match.group(0)
        # The delimiter row accepts optional whitespace around each pipe.
        cells = [line[1:-1].strip().split("|" if i == 1 else " | ")
                 for i, line in enumerate(rows)]
        width = len(cells[0])
        if any(not line.endswith("|") or not line.startswith("|") for line in rows) or any(
                len(row) != width for row in cells):
            raise ValueError("Guide table has inconsistent columns")
        head = "".join(f'<th scope="col">{cell}</th>' for cell in cells[0])
        body = "".join("<tr>" + "".join(f"<td>{cell}</td>" for cell in row) + "</tr>"
                       for row in cells[2:])
        return ('<div class="table-scroll" tabindex="0"><table><thead><tr>' + head +
                '</tr></thead><tbody>' + body + '</tbody></table></div>')

    return re.sub(r"<p>(\| .*?)</p>", convert, content, flags=re.S)


def client_member_links(site: Path) -> dict[str, str]:
    """Resolve guide member links from actual generated IDs, preferring a non-block overload."""
    entries = Links()
    entries.feed((site / "api/CrystalClick/Client.html").read_text(encoding="utf-8"))
    result = {}
    for member in ("session", "inspector"):
        candidates = [key for key in entries.ids if key.startswith(member + "(")
                      and key.endswith("-instance-method")]
        if not candidates:
            raise ValueError(f"Missing generated Client#{member} method")
        key = min(candidates, key=lambda k: ("&" in k, len(k), k))
        result["Client#" + member] = "../api/CrystalClick/Client.html#" + quote(key, safe="(),:*=")
    return result


def render_reference(work: Path, site: Path, slug: str, source: Path, env: dict[str, str]) -> None:
    """Use Crystal's Markdown renderer to preserve tables, code, and headings."""
    scratch = work / "reference"
    scratch.mkdir(exist_ok=True)
    (scratch / "stub.cr").write_text("module CrystalClickGuide; end\n", encoding="utf-8")
    (scratch / "README.md").write_text(source.read_text(encoding="utf-8"), encoding="utf-8")
    rendered = work / "reference-html"
    run_docs(scratch, rendered, ["stub.cr"], env)
    document = (rendered / "index.html").read_text(encoding="utf-8")
    match = re.search(r'<div class="main-content">(.*)</div>\s*</body>', document, re.S)
    if not match:
        raise ValueError("Crystal docs HTML template has changed. Cannot extract the guide.")
    content = re.sub(r"<svg\b.*?</svg>", "", match.group(1), flags=re.S)
    content = render_tables(content)
    expected = len(re.findall(r"^\|(?:[ \t]*:?-{3,}:?[ \t]*\|)+[ \t]*$", source.read_text(), re.M))
    if len(re.findall(r"<table\b", content)) != expected:
        raise ValueError(f"Guide table count changed during rendering: {source.name}")
    content = rewrite_links(content, source, client_member_links(site))
    sections = re.findall(r'<h2><a id="([^"]+)"[^>]*>\s*</a>(.*?)</h2>', content, re.S)
    if sections:
        entries = "".join(
            f'<a href="#{anchor}">{re.sub(r"<[^>]+>", "", title)}</a>'
            for anchor, title in sections
        )
        contents = ('<details class="contents" open><summary>On this page</summary>'
                    f'<div class="links">{entries}</div></details>')
        content = content.replace("</h1>", "</h1>" + contents, 1)
    nav = ""
    for name, title in TITLES.items():
        active = ' aria-current="page"' if name == slug else ""
        nav += f'<a href="{name}.html"{active}>{title}</a>'
    menu = ('<details class="menu" open><summary>Documentation</summary><nav>' + nav +
            '<a href="../api/index.html">Client API ↗</a><a href="../storage/index.html">Storage API ↗</a>'
            '</nav></details>')
    body = f'<div class="guide">{menu}<article>{content}</article></div>'
    (site / "guides" / f"{slug}.html").write_text(page(TITLES[slug], body, "../"), encoding="utf-8")


def rewrite_links(content: str, source: Path, members: dict[str, str]) -> str:
    """Resolve local design links and replace other repository links with source references."""
    by_path = {path.resolve(): name for name, path in REFERENCES.items()}

    def replace(match: re.Match[str]) -> str:
        href = html.unescape(match.group(2))
        parsed = urlsplit(href)
        if parsed.scheme or parsed.netloc or not parsed.path:
            return match.group(0)
        target = (source.parent / unquote(parsed.path)).resolve()
        fragment = f"#{parsed.fragment}" if parsed.fragment else ""
        try:
            relative = target.relative_to(ROOT).as_posix()
        except ValueError as exc:
            raise ValueError(f"Guide target outside repository in {source}: {target}") from exc
        if not target.is_file():
            kind = "source" if relative.startswith("src/") else "target"
            raise ValueError(f"Missing guide {kind} in {source.relative_to(ROOT)}: {relative}")
        if fragment:
            validate_fragment(relative, target.read_bytes(), fragment)
        if target in BENCHMARK_DOWNLOADS and not fragment:
            return f'<a href="../assets/{target.name}">{match.group(3)}</a>'
        if target in by_path and not re.fullmatch(r"#L\d+(?:-L\d+)?", fragment):
            return f'<a href="{by_path[target]}.html{html.escape(fragment, quote=True)}">{match.group(3)}</a>'
        label = match.group(3)
        if relative in SOURCE_TYPES and label in members and not fragment:
            return f'<a href="{members[label]}">{label}</a>'
        api = SOURCE_TYPES.get(relative)
        if api and not fragment:
            return f'<a href="../api/CrystalClick/{api}.html">{match.group(3)}</a>'
        url = f"{REPO}/blob/{SOURCE_MARKER}/{quote(relative, safe='/')}{fragment}"
        return f'<a href="{html.escape(url, quote=True)}">{label}</a>'

    return re.sub(r'<a\b([^>]*?)href="([^"]*)"[^>]*>(.*?)</a>', replace, content, flags=re.S)


def git_tracked_at(path: Path) -> bool:
    """Check the destination in its nearest Git worktree, even if it does not yet exist."""
    ancestor = path
    while not ancestor.exists():
        ancestor = ancestor.parent
    if not ancestor.is_dir():
        ancestor = ancestor.parent
    git = shutil.which("git")
    if not git:
        if any((parent / ".git").exists() for parent in (ancestor, *ancestor.parents)):
            raise ValueError("Git is required to protect tracked files.")
        return False  # An unpacked source archive has no tracked files to protect.
    probe = subprocess.run([git, "-C", str(ancestor), "rev-parse", "--show-toplevel"],
                           capture_output=True, text=True)
    if probe.returncode:
        return False
    repo = Path(probe.stdout.strip()).resolve()
    try:
        relative = path.relative_to(repo).as_posix()
    except ValueError:
        return False
    listed = subprocess.run([git, "--literal-pathspecs", "-C", str(repo), "ls-files", "-z", "--", relative],
                            capture_output=True, check=True)
    return bool(listed.stdout)


def file_hash(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def inventory(directory: Path) -> dict[str, str]:
    result = {}
    for path in directory.rglob("*"):
        if path.is_symlink():
            raise ValueError(f"Refusing a destination containing a symlink: {path}")
        if path.is_file() and path != directory / MANIFEST:
            result[path.relative_to(directory).as_posix()] = file_hash(path)
    return result


def check_destination(path: Path) -> None:
    if git_tracked_at(path):
        raise ValueError(f"Refusing to overwrite tracked files under {path}.")
    if not path.exists():
        return
    if not path.is_dir():
        raise ValueError(f"Output is not a directory: {path}")
    if not any(path.iterdir()):
        return
    manifest = path / MANIFEST
    if not manifest.is_file() or manifest.is_symlink():
        raise ValueError(f"Refusing to replace a nonempty directory without a build manifest: {path}")
    try:
        previous = json.loads(manifest.read_text(encoding="utf-8"))
    except (ValueError, OSError) as exc:
        raise ValueError(f"Invalid build manifest in {path}") from exc
    if previous.get("version") != 1 or previous.get("files") != inventory(path):
        raise ValueError(f"Refusing to replace modified or additional files under {path}.")


class Links(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.links: list[str] = []
        self.ids: set[str] = set()

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        for name, value in attrs:
            if value is not None and name in ("href", "src"):
                self.links.append(value)
            if value is not None and name in ("id", "name"):
                self.ids.add(value)


def write_search(site: Path) -> None:
    """Index headings and one overload per method name for offline, cross-reference search."""
    entries = []
    for slug, title in TITLES.items():
        url = f"guides/{slug}.html"
        entries.append(["Guide", title, url])
        doc = (site / url).read_text(encoding="utf-8")
        for anchor, label in re.findall(r'<h[23]><a id="([^"]+)"[^>]*>\s*</a>(.*?)</h[23]>', doc, re.S):
            heading = html.unescape(re.sub(r"<[^>]+>", "", label))
            entries.append([title, heading, f"{url}#{html.unescape(anchor)}"])

    def visit(node: dict, folder: str, group: str) -> None:
        if "path" in node:
            url = folder + "/" + node["path"]
            name = node["full_name"].removeprefix("CrystalClick::")
            entries.append([group, name, url])
            seen = set()
            for field, separator in (("constructors", "."), ("class_methods", "."), ("instance_methods", "#")):
                for method in node.get(field, []):
                    label = name + separator + method["name"]
                    if label not in seen:
                        seen.add(label)
                        entries.append([group, label, url + "#" + quote(method["html_id"], safe="(),:*=")])
        for child in node.get("types", []):
            visit(child, folder, group)

    for folder, group in (("api", "Client API"), ("storage", "Storage API")):
        program = json.loads((site / folder / "index.json").read_text(encoding="utf-8"))["program"]
        for node in program["types"]:
            visit(node, folder, group)
    data = json.dumps(entries, separators=(",", ":"))
    (site / "assets/search-data.js").write_text(f"window.ccIndex={data}\n", encoding="utf-8")


def verify_links(site: Path, with_db: bool, sources: SourceLinks) -> None:
    required = [site / "index.html", site / "api/CrystalClick.html"]
    required += [site / f"api/CrystalClick/{name}.html" for name in API_TYPES]
    required += [site / f"guides/{name}.html" for name in REFERENCES]
    required += [site / f"storage/CrystalClick/{name}.html" for name in STORAGE_TYPES]
    required += [site / f"assets/{name}" for name in ("style.css", "site.js", "mark.svg", "search-data.js", "LICENSE")]
    if with_db:
        required.append(site / "api/CrystalClick/DBConnection.html")
    for path in required:
        if not path.is_file():
            raise ValueError(f"Missing generated page: {path.relative_to(site)}")

    pages: dict[Path, Links] = {}

    def parse(path: Path) -> Links:
        if path not in pages:
            parser = Links()
            document = path.read_text(encoding="utf-8")
            if path.is_relative_to(site / "api") and ":nodoc:" in document:
                raise ValueError(f"Internal documentation directive exposed in {path.relative_to(site)}")
            parser.feed(document)
            pages[path] = parser
        return pages[path]

    # Check the complete offline site, including generated API cross-references.
    # The compiler repeats the type tree on each page, so resolve siblings once.
    checked = 0
    targets = {}
    for path in site.rglob("*.html"):
        for href in parse(path).links:
            url = urlsplit(href)
            if url.scheme or url.netloc:
                sources.verify_url(href)
                continue
            checked += 1
            key = (path.parent, url.path) if url.path else (path, "")
            if key not in targets:
                target = (path.parent / unquote(url.path)).resolve() if url.path else path
                if not target.is_relative_to(site) or not target.is_file():
                    raise ValueError(f"Broken link in {path.relative_to(site)}: {href}")
                targets[key] = target
            target = targets[key]
            if url.fragment and target.suffix == ".html":
                if unquote(url.fragment) not in parse(target).ids:
                    raise ValueError(f"Missing anchor in {path.relative_to(site)}: {href}")
    search = (site / "assets/search-data.js").read_text(encoding="utf-8")
    for _, label, href in json.loads(search.removeprefix("window.ccIndex=")):
        url = urlsplit(href)
        target = site / unquote(url.path)
        if target not in pages or (url.fragment and unquote(url.fragment) not in pages[target].ids):
            raise ValueError(f"Broken search result for {label}: {href}")
        checked += 1
    print(f"Verified {checked} local links across {len(pages)} HTML pages")


def check_examples(project: Path, with_db: bool, env: dict[str, str]) -> int:
    """Type-check guide examples together, without connecting to any endpoint."""
    guide = REFERENCES["getting-started"].read_text(encoding="utf-8")
    examples = re.findall(r"^```crystal\n(.*?)^```$", guide, re.M | re.S)
    programs = []
    checked = 0
    for index, source in enumerate(examples, 1):
        if not with_db and 'require "crystal-click/db"' in source:
            continue
        # Keep each example's local variables separate. Top-level requires
        # bring in only the SDK loaders selected by the examples.
        imports = re.findall(r"^require .+$", source, re.M)
        if not imports:
            raise ValueError(f"Missing require in guide example {index}")
        body = re.sub(r"^require .+$", "", source, flags=re.M)
        checked += 1
        programs.extend([*imports, f"def example_{index}", body, "end", f"example_{index}"])
    if not programs:
        raise ValueError("No SDK examples to check")
    (project / "examples.cr").write_text("\n".join(programs) + "\n", encoding="utf-8")
    paths = env.get("CRYSTAL_PATH") or subprocess.check_output(["crystal", "env", "CRYSTAL_PATH"], text=True).strip()
    env = dict(env, CRYSTAL_PATH=os.pathsep.join([str(project / "src"), paths]))
    subprocess.run(["crystal", "build", "--no-codegen", "examples.cr"], env=env, cwd=project, check=True)
    return checked


def build(output: Path, db_src: Path | None) -> None:
    check_destination(output)
    output.parent.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    if db_src:
        if not (db_src / "db.cr").is_file():
            raise ValueError(f"--db-src must contain db.cr: {db_src}")
        crystal_path = env.get("CRYSTAL_PATH") or subprocess.check_output(
            ["crystal", "env", "CRYSTAL_PATH"], text=True
        ).strip()
        # The compiler runs in a temporary project, so make relative entries absolute.
        entries = [str(Path(p).resolve()) for p in crystal_path.split(os.pathsep) if p]
        env["CRYSTAL_PATH"] = os.pathsep.join([*entries, str(db_src)])

    with tempfile.TemporaryDirectory(prefix=".sdk-docs-", dir=output.parent) as temporary:
        work = Path(temporary)
        project = work / "project"
        project.mkdir()
        (project / "src").symlink_to(ROOT / "src", target_is_directory=True)
        site = work / "site"
        (site / "guides").mkdir(parents=True)
        # A single entry point preserves require order for subclasses shared
        # between loaders. Separate docs inputs can visit a subclass first.
        # Keep the audited client API inventory separate from the storage graph.
        sources = ["crystal-click/client", "crystal-click/internal/part_source", "crystal-click/internal/embedded_batches"]
        if db_src:
            sources.append("crystal-click/db")
        (project / "sdk_api.cr").write_text(
            "".join(f'require "./src/{name}"\n' for name in sources), encoding="utf-8")
        checked = check_examples(project, bool(db_src), env)
        print(f"Type-checked {checked} Crystal guide examples")
        build_reference(project, site, "api", "sdk_api.cr", env, with_db=bool(db_src))
        (project / "storage_api.cr").write_text('require "./src/crystal-click/storage"\n', encoding="utf-8")
        build_reference(project, site, "storage", "storage_api.cr", env)
        for slug, source in REFERENCES.items():
            render_reference(work, site, slug, source, env)
        (site / "index.html").write_text(landing(bool(db_src)), encoding="utf-8")
        (site / "assets").mkdir()
        for name in ("mark.svg", "style.css", "site.js"):
            shutil.copyfile(ASSETS / name, site / "assets" / name)
        shutil.copyfile(ROOT / "LICENSE", site / "assets/LICENSE")
        for download in BENCHMARK_DOWNLOADS:
            shutil.copyfile(download, site / "assets" / download.name)
        write_search(site)
        sources = SourceLinks(ROOT, site, VERSION)
        resolve_site_sources(site, sources)
        verify_links(site, bool(db_src), sources)
        manifest = {"version": 1, "files": inventory(site)}
        (site / MANIFEST).write_text(json.dumps(manifest, sort_keys=True, indent=2) + "\n", encoding="utf-8")
        # Recheck immediately before replacing the destination.
        check_destination(output)
        backup = work / "previous"
        if output.exists():
            output.rename(backup)
        try:
            site.rename(output)
        except OSError:
            if backup.exists():
                backup.rename(output)
            raise


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, default=ROOT / "build/sdk-docs",
                        help="destination directory (default: build/sdk-docs)")
    parser.add_argument("--db-src", type=Path,
                        help="crystal-db src directory containing db.cr, to include the optional adapter")
    args = parser.parse_args()
    if args.output.is_symlink():
        parser.error("--output must not be a symlink")
    output = args.output.resolve()
    if output == ROOT or output in ROOT.parents:
        parser.error("--output must not be the repository or an ancestor of it")
    try:
        build(output, args.db_src.resolve() if args.db_src else None)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"CrystalClick documentation build failed: {exc}", file=sys.stderr)
        return 1
    print(f"CrystalClick documentation written to {output / 'index.html'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
