#!/usr/bin/env python3
"""Build the offline CrystalClick guides and both API references."""

from __future__ import annotations

import argparse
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
from urllib.parse import quote, unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ".sdk-docs-manifest.json"
ASSETS = ROOT / "scripts/site"
VERSION = re.search(r"^version: (\d+\.\d+\.\d+)$", (ROOT / "shard.yml").read_text(), re.M)[1]
REPO = "https://github.com/skuznetsov/crystal-click"
BENCHMARK_DIR = ROOT / "benchmarks/clickhouse_read_rows"
# These benchmark sources changed after the latest shard tag. Keep the
# measured harness and driver beside the CSV files in the offline site.
BENCHMARK_DOWNLOADS = (
    BENCHMARK_DIR / "read_rows.cpp", ROOT / "scripts/compact_nested_read_rows.py",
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
    "src/crystal_click/native/limits.cr": "Native/Limits",
    "src/crystal_click/native/reader.cr": "Native/Reader",
    "src/crystal_click/native/writer.cr": "Native/Writer",
    "src/crystal_click/batch.cr": "Batch",
    "src/crystal_click/transfer.cr": "Transfer",
    "src/crystal_click/client_transfers.cr": "QuerySource",
    "src/crystal_click/row_binary.cr": "RowBinary/Reader",
    "src/crystal_click/batch_file.cr": "BatchFile",
    "src/crystal_click/part_source.cr": "PartSource",
    "src/crystal_click/embedded_batches.cr": "EmbeddedSource",
    "src/crystal_click/client.cr": "Client",
    "src/crystal_click/query_handle.cr": "QueryHandle",
    "src/crystal_click/inspector.cr": "Inspector",
    "src/crystal_click/diagnostics.cr": "Inspector",
    "src/crystal_click/insert.cr": "InsertReceipt",
    "src/crystal_click/buffered_inserter.cr": "BufferedInserter",
    "src/crystal_click/session.cr": "Session",
    "src/crystal_click/native/pool.cr": "Endpoint",
    "src/crystal_click/http_client.cr": "HTTPClient",
    "src/crystal_click/cloud.cr": "Cloud",
    "src/crystal_click/telemetry.cr": "Telemetry",
    "src/crystal_click/db_adapter.cr": "DBConnection",
}
STORAGE_TYPES = ("OfflineCatalog", "OfflineTable", "TypedPartTable", "WidePart", "CompactPartTable",
                 "WidePartWriter", "CompactPartWriter", "EmbeddedMergeTreeTable")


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
               f"--source-refname=v{VERSION}", "--source-url-pattern=" + REPO + "/blob/%{refname}/%{path}#L%{line}",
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
        cells = [line[1:-1].strip().split(" | ") for line in rows]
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
        if target in BENCHMARK_DOWNLOADS:
            return f'<a href="../assets/{target.name}">{match.group(3)}</a>'
        if target in by_path:
            return f'<a href="{by_path[target]}.html{html.escape(fragment, quote=True)}">{match.group(3)}</a>'
        try:
            relative = target.relative_to(ROOT).as_posix()
        except ValueError:
            return match.group(3)
        label = match.group(3)
        if relative in SOURCE_TYPES and label in members:
            return f'<a href="{members[label]}">{label}</a>'
        api = SOURCE_TYPES.get(relative)
        if api:
            return f'<a href="../api/CrystalClick/{api}.html">{match.group(3)}</a>'
        if target.is_file():
            url = f"{REPO}/blob/v{VERSION}/{quote(relative)}{fragment}"
            return f'<a href="{html.escape(url, quote=True)}">{label}</a>'
        return f'{match.group(3)} <small class="source">({html.escape(relative + fragment)})</small>'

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
        raise ValueError("Git is required to protect tracked files.")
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


def verify_links(site: Path, with_db: bool) -> None:
    required = [site / "index.html", site / "api/CrystalClick.html"]
    required += [site / f"api/CrystalClick/{name}.html" for name in API_TYPES]
    required += [site / f"guides/{name}.html" for name in REFERENCES]
    required += [site / f"storage/CrystalClick/{name}.html" for name in STORAGE_TYPES]
    required += [site / f"assets/{name}" for name in ("style.css", "site.js", "mark.svg", "search-data.js")]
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
                release = f"/skuznetsov/crystal-click/blob/v{VERSION}/"
                if url.netloc == "github.com" and url.path.startswith(release):
                    source = unquote(url.path.removeprefix(release))
                    if not (ROOT / source).is_file():
                        raise ValueError(f"Missing release source: {source}")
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
        sources = ["crystal-click/client", "crystal_click/part_source", "crystal_click/embedded_batches"]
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
        for download in BENCHMARK_DOWNLOADS:
            shutil.copyfile(download, site / "assets" / download.name)
        write_search(site)
        verify_links(site, bool(db_src))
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
