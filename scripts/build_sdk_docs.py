#!/usr/bin/env python3
"""Build a self-contained, scoped CrystalClick SDK documentation site."""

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
import subprocess
import sys
import tempfile
from urllib.parse import quote, unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ".sdk-docs-manifest.json"
REFERENCES = {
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
    "getting-started": "Getting started",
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
STYLE = """
:root{color-scheme:light dark;--bg:#f5f7fb;--surface:#fff;--ink:#182438;--muted:#526278;
--line:#d9e1ec;--accent:#1758aa;--soft:#e8f0fd;--code:#142338;--codeink:#eaf2ff}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--ink);
font:16px/1.62 -apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif}
a{color:var(--accent);text-underline-offset:3px}a:focus-visible{outline:3px solid var(--accent);outline-offset:3px}
header{background:var(--surface);border-bottom:1px solid var(--line)}
nav,.wrap{max-width:1120px;margin:auto;padding:0 24px}nav{display:flex;align-items:center;gap:20px;flex-wrap:wrap;padding-top:14px;padding-bottom:14px}
.brand{font-size:1.12rem;font-weight:750;color:var(--ink);text-decoration:none;margin-right:auto}
main{padding:34px 0 64px}.hero{padding:32px 0 26px;max-width:820px}
.eyebrow{font-size:.78rem;font-weight:750;letter-spacing:.12em;text-transform:uppercase;color:var(--accent)}
h1,h2,h3{line-height:1.2;letter-spacing:-.025em}h1{font-size:clamp(2.2rem,5vw,4rem);margin:.2em 0}
h2{font-size:1.65rem;margin:1.6em 0 .65em}h3{font-size:1.12rem;margin:0 0 .35em}
p{margin:.55em 0 1em}.lead{font-size:1.18rem;color:var(--muted);max-width:70ch}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:12px}
.card,.panel{background:var(--surface);border:1px solid var(--line);border-radius:12px;padding:19px}
.card p{color:var(--muted);margin:0}.card a{font-weight:700;text-decoration:none}.card a:hover{text-decoration:underline}
.panel{margin:16px 0}pre{background:var(--code);color:var(--codeink);padding:18px;border-radius:10px;overflow:auto;line-height:1.5}
code{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:.91em}
:not(pre)>code{background:var(--soft);border-radius:4px;padding:.1em .3em}
.links{display:flex;flex-wrap:wrap;gap:10px 22px}.source{color:var(--muted);font-size:.8em}
article{background:var(--surface);border:1px solid var(--line);border-radius:12px;padding:clamp(16px,4vw,38px);overflow-wrap:anywhere}
.contents{border-left:3px solid var(--accent);padding:0 16px;margin:22px 0}
.contents summary{cursor:pointer;font-weight:650}
.contents .links{margin-top:10px}.contents a{font-size:.95rem}
article h1{font-size:2.15rem}article h2{border-bottom:1px solid var(--line);padding-bottom:.3em}
.table-scroll{overflow:auto;max-width:100%;margin:1em 0}
article table{border-collapse:collapse;width:100%}article th{background:var(--soft)}
article td,article th{min-width:9rem;overflow-wrap:anywhere}
@media(min-width:1100px){article td,article th{min-width:7rem}}
th,td{border:1px solid var(--line);padding:8px;text-align:left;vertical-align:top}
footer{color:var(--muted);border-top:1px solid var(--line);padding:20px 0}
@media(prefers-color-scheme:dark){:root{--bg:#111a27;--surface:#192538;--ink:#e5edf9;--muted:#aab9cf;--line:#34465f;--accent:#94bfff;--soft:#243a58;--code:#0c1421}}
"""


def page(title: str, body: str, *, home: str = "index.html") -> str:
    """Wrap content in the shared, offline-friendly site layout."""
    return f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>{html.escape(title)} · CrystalClick SDK</title><link rel="icon" href="data:,">
<style>{STYLE}</style></head>
<body><header><nav><a class="brand" href="{home}">CrystalClick SDK</a>
<a href="{home}">Guide</a><a href="{home.replace('index.html', 'api/index.html')}">API reference</a></nav></header>
<main class="wrap">{body}</main><footer><div class="wrap">CrystalClick SDK · Local documentation</div></footer></body></html>
"""


def landing(with_db: bool) -> str:
    cards = "".join(
        f'<section class="card"><h3><a href="api/CrystalClick/{name}.html">{name.replace("/", "::")}</a></h3>'
        f"<p>{html.escape(description)}</p></section>"
        for name, description in API_TYPES.items()
    )
    db = (
        '<section class="card"><h3><a href="api/CrystalClick/DBConnection.html">DBConnection</a></h3>'
        "<p>Optional crystal-db adapter with bounded, buffered SELECT results.</p></section>"
        if with_db else
        '<section class="card"><h3><a href="#optional-db">Optional crystal-db</a></h3>'
        "<p>Build with <code>--db-src</code> to include the adapter reference.</p></section>"
    )
    refs = "".join(
        f'<a href="guides/{slug}.html">{title}</a>' for slug, title in TITLES.items()
    )
    return page("SDK guide", f"""
<section class="hero"><div class="eyebrow">Developer guide</div>
<h1>CrystalClick SDK</h1>
<p class="lead">Query ClickHouse from Crystal, stream owned columnar batches, manage pinned sessions,
and inspect the outcome of each operation.</p>
<div class="links"><a href="guides/getting-started.html">Getting started</a>
<a href="api/CrystalClick.html">Browse CrystalClick types</a><a href="guides/transfers.html">Move batches</a><a href="guides/deployment.html">Deployment boundaries</a></div></section>
<h2>Quick start</h2>
<pre><code>require "crystal-click/client"

CrystalClick::Client.open(pool_size: 4) do |db|
  puts db.scalar("SELECT count() FROM numbers(10)", as: UInt64)
  puts db.pool_stats
end</code></pre>
<p>This example uses a local Native listener. Supply verified TLS and credentials for a remote service.</p>
<h2>Core API</h2><div class="grid">{cards}{db}</div>
<h2>Design and evidence</h2><div class="panel"><div class="links">{refs}</div></div>
<h2>Deployment limits</h2>
<p>Native failover is limited to eligible connection failures before dispatch. Sessions stay on one
connection. HTTP buffers a bounded response and validates its terminal boundary. Writes with an
unknown outcome require application reconciliation before a retry.</p>
<h2 id="optional-db">Optional crystal-db</h2>
<p>The base client has no crystal-db dependency. Install crystal-db in the application and require
<code>crystal-click/db</code> to use the adapter. Build this reference with
<code>--db-src PATH</code> to include its types.</p>""")


def run_docs(cwd: Path, output: Path, sources: list[str], env: dict[str, str]) -> None:
    command = ["crystal", "docs", *sources, "--project-name=CrystalClick SDK",
               "--project-version=local", f"--output={output}", "--no-color"]
    subprocess.run(command, cwd=cwd, env=env, check=True)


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
    nav = "".join(f'<a href="{name}.html">{title}</a>' for name, title in TITLES.items())
    body = f'<div class="panel links">{nav}</div><article>{content}</article>'
    (site / "guides" / f"{slug}.html").write_text(
        page(TITLES[slug], body, home="../index.html"), encoding="utf-8"
    )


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


def verify_links(site: Path, with_db: bool) -> None:
    required = [site / "index.html", site / "api/CrystalClick.html"]
    required += [site / f"api/CrystalClick/{name}.html" for name in API_TYPES]
    required += [site / f"guides/{name}.html" for name in REFERENCES]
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
    checked = 0
    for path in site.rglob("*.html"):
        for href in parse(path).links:
            url = urlsplit(href)
            if url.scheme or url.netloc:
                continue
            checked += 1
            target = (path.parent / unquote(url.path)).resolve() if url.path else path
            if not target.is_relative_to(site.resolve()) or not target.is_file():
                raise ValueError(f"Broken link in {path.relative_to(site)}: {href}")
            if url.fragment and target.suffix == ".html":
                if unquote(url.fragment) not in parse(target).ids:
                    raise ValueError(f"Missing anchor in {path.relative_to(site)}: {href}")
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
        (project / "README.md").write_text(
            "# CrystalClick SDK API\n\n[Return to the SDK guide](../index.html).\n", encoding="utf-8"
        )
        site = work / "site"
        (site / "guides").mkdir(parents=True)
        # A single entry point preserves require order for subclasses shared
        # between loaders. Separate docs inputs can visit a subclass first.
        # Include only the SDK adapters in the searchable index. The examples
        # above use the actual storage loader with the full storage graph.
        sources = ["crystal-click/client", "crystal_click/part_source", "crystal_click/embedded_batches"]
        if db_src:
            sources.append("crystal-click/db")
        (project / "sdk_api.cr").write_text(
            "".join(f'require "./src/{name}"\n' for name in sources), encoding="utf-8")
        checked = check_examples(project, bool(db_src), env)
        print(f"Type-checked {checked} Crystal guide examples")
        run_docs(project, site / "api", ["sdk_api.cr"], env)
        for slug, source in REFERENCES.items():
            render_reference(work, site, slug, source, env)
        (site / "index.html").write_text(landing(bool(db_src)), encoding="utf-8")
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
        print(f"SDK documentation build failed: {exc}", file=sys.stderr)
        return 1
    print(f"SDK documentation written to {output / 'index.html'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
