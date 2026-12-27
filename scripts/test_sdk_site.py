"""Release and offline navigation contracts for the CrystalClick site."""
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import build_sdk_docs as docs


class SiteTests(unittest.TestCase):
    def test_install_and_release_versions_match_the_shard(self):
        for name in ("README.md", "docs/sdk-guide.md"):
            text = (docs.ROOT / name).read_text()
            self.assertIn("github: skuznetsov/crystal-click\n    version: " + docs.VERSION + "\n", text)
        self.assertIn("## " + docs.VERSION + "\n", (docs.ROOT / "CHANGELOG.md").read_text())
        release_anchor = docs.VERSION.replace(".", "")
        self.assertIn(f"[Release notes](CHANGELOG.md#{release_anchor})", (docs.ROOT / "README.md").read_text())
        self.assertEqual(set(docs.TITLES), set(docs.REFERENCES))

    def test_table_alignment_markers_need_no_spaces(self):
        table = "<p>| Type | Latency |\n|---|---:|\n| <code>Int8</code> | 12 |</p>"
        out = docs.render_tables(table)
        self.assertIn('<th scope="col">Latency</th>', out)
        self.assertIn("<tr><td><code>Int8</code></td><td>12</td></tr>", out)
        for changed in (table.replace("|---|---:|", "|---|"), table.replace(" | 12 |", " |")):
            with self.assertRaisesRegex(ValueError, "inconsistent columns"):
                docs.render_tables(changed)

    def test_benchmark_downloads_stay_local(self):
        source = docs.ROOT / "docs/mergetree-benchmark-linux.md"
        names = [path.name for path in docs.BENCHMARK_DOWNLOADS]
        self.assertEqual(len(set(names)), len(names), "benchmark downloads share an asset name")
        self.assertEqual(set(names), {
            "scans.csv", "allocator-pairs-linux-x86_64.jsonl", "compare_mergetree_allocators.py",
            "read_rows.cpp", "compact_nested_read_rows.py", "CMakeLists.txt", "register.cmake",
            "build_mergetree_reference.py", "summary.csv", "mergetree_types.py", "mergetree_types_cases.py",
            "report_mergetree_types.py", "mergetree_types.cr", "mergetree_types_aggregate.cr",
            "mergetree_types_compact.cr", "mergetree_types_qbit.cr", "mergetree_wide_numeric.cr",
            "wide-numeric.json.gz", "wide-rowbinary.csv", "wide-rowbinary.json.gz", "NativeReadAllocations.h",
            "build_wide_rowbinary.py", "benchmark_wide_rowbinary.py", "mergetree_rowbinary_server.py",
            "report_wide_rowbinary.py", "parallel_scan_benchmark.py",
            "mergetree_wide_ownership.cr", "wide-ownership.csv", "wide-ownership.json.gz",
            "benchmark_wide_ownership.py", "report_wide_ownership.py",
            "wide-first-use.csv", "wide-first-use.json.gz", "wide_lz4_decode.cpp", "wide_lz4_decode.cr",
            "benchmark_wide_first_use.py", "report_wide_first_use.py", "wide_cache_build.py",
            "wide-reuse.csv", "wide-reuse-batches.csv", "wide-reuse.json.gz",
            "mergetree_wide_reuse.cr", "mergetree_wide_reuse_batches.cr", "benchmark_wide_reuse.py",
            "benchmark_wide_reuse_batches.py", "report_wide_reuse.py",
            "wide-warm.csv", "wide-warm.json.gz", "wide_warm_build.py",
            "benchmark_wide_warm.py", "report_wide_warm.py",
            "wide-hot.csv", "wide-hot.json.gz", "benchmark_wide_hot.py", "report_wide_hot.py",
            "mergetree_wide_hot_phases.cr", "report_wide_hot_phases.py", "wide-hot-phases.csv",
            "wide-hot-phases.json.gz", "benchmark_wide_graviton.py", "report_wide_graviton.py",
            "wide-graviton.csv", "wide-graviton.json.gz",
            "wide-scale.csv", "wide-scale.json.gz", "benchmark_wide_scale.py", "wide_scale_build.py",
            "report_wide_scale.py", "mergetree_wide_scale.cr", "mergetree_wide_scale_writer.cr",
            "wide-pack.csv", "wide-pack.json.gz", "wide-pack-writes.csv", "benchmark_wide_pack.py",
            "wide_pack_build.py", "report_wide_pack.py", "mergetree_wide_pack.cr",
            "benchmark_wide_match_copy.py", "benchmark_wide_server_cache.py", "wide_lz4_compare.py",
            "profile_compact_lz4_sequences.py",
            "WidePhases.h", "wide-phases.csv", "wide-phases.json.gz",
            "benchmark_wide_phases.py", "report_wide_phases.py", "wide_phase_build.py",
            "wide_phase_compression.py", "wide_phase_allocations.py",
            "mergetree_wide_direct.cr", "wide-direct.csv", "wide-direct.json.gz",
            "build_wide_direct.py", "benchmark_wide_direct.py", "report_wide_direct.py",
            *(f"scans-linux-x86_64-{v}-{allocator}.csv"
              for v in ("26.12", "27.1") for allocator in ("jemalloc", "musl")),
            *(f"{host}-{v}.json.gz" for host in ("linux-x86_64", "macos-arm64") for v in ("26.12", "27.1")),
        })
        for path in docs.BENCHMARK_DOWNLOADS:
            link = f'<a href="../{path.relative_to(docs.ROOT).as_posix()}">raw</a>'
            self.assertEqual(docs.rewrite_links(link, source, {}), f'<a href="../assets/{path.name}">raw</a>')
        guide = '<a href="mergetree-benchmark-linux.md">Linux</a>'
        self.assertEqual(docs.rewrite_links(guide, source, {}),
                         '<a href="mergetree-benchmark-linux.html">Linux</a>')

    def test_landing_supports_both_api_trees_and_optional_adapter(self):
        for with_db in (True, False):
            page = docs.landing(with_db)
            self.assertIn("api/CrystalClick/Client.html", page)
            self.assertIn("storage/CrystalClick/OfflineCatalog.html", page)
            self.assertIn("guides/getting-started.html#install-the-shard", page)
            self.assertEqual("DBConnection.html" in page, with_db)
            self.assertIn("v" + docs.VERSION, page)

    def test_migrated_guide_source_links_and_stale_paths(self):
        source = docs.ROOT / "docs/sdk-guide.md"
        link = '<a href="../src/crystal-click/internal/transfer.cr">Transfer</a>'
        self.assertEqual(docs.rewrite_links(link, source, {}),
                         '<a href="../api/CrystalClick/Transfer.html">Transfer</a>')
        link = '<a href="../src/crystal-click/internal/native/protocol.cr#L1">Protocol</a>'
        self.assertIn(f'/blob/{docs.SOURCE_MARKER}/src/crystal-click/internal/native/protocol.cr#L1',
                      docs.rewrite_links(link, source, {}))
        stale = '<a href="../src/crystal_click/transfer.cr">Transfer</a>'
        with self.assertRaisesRegex(ValueError, "Missing guide source"):
            docs.rewrite_links(stale, source, {})

    def test_guide_markdown_anchors_and_line_references_are_checked(self):
        source = docs.ROOT / "docs/sdk-guide.md"
        heading = '<a href="../README.md#standalone-native-streams">Native</a>'
        self.assertIn(f'/blob/{docs.SOURCE_MARKER}/README.md#standalone-native-streams',
                      docs.rewrite_links(heading, source, {}))
        lines = '<a href="mergetree-benchmark.md#L1-L2">Lines</a>'
        self.assertIn(f'/blob/{docs.SOURCE_MARKER}/docs/mergetree-benchmark.md#L1-L2',
                      docs.rewrite_links(lines, source, {}))
        for bad in ('<a href="../README.md#no-such-heading">Missing</a>',
                    '<a href="../README.md#L0-L2">Missing</a>',
                    '<a href="missing.md">Missing</a>'):
            with self.assertRaises(ValueError):
                docs.rewrite_links(bad, source, {})

    def test_search_indexes_nested_methods_and_skips_duplicate_overloads(self):
        with tempfile.TemporaryDirectory() as temp:
            site = Path(temp)
            for name in ("assets", "guides", "api", "storage"):
                (site / name).mkdir()
            (site / "guides/intro.html").write_text('<h2><a id="quick"></a>Quick &amp; easy</h2>')
            methods = [{"name": "read?", "html_id": "read?(&)-instance-method"},
                       {"name": "read?", "html_id": "read?(Int32)-instance-method"}]
            node = {"full_name": "CrystalClick::A::B", "path": "A/B.html", "instance_methods": methods}
            for folder in ("api", "storage"):
                index = {"program": {"types": [{"types": [node]}]}}
                (site / folder / "index.json").write_text(json.dumps(index))
            with patch.object(docs, "TITLES", {"intro": "Intro"}):
                docs.write_search(site)
            data = json.loads((site / "assets/search-data.js").read_text().removeprefix("window.ccIndex="))
            self.assertIn(["Intro", "Quick & easy", "guides/intro.html#quick"], data)
            self.assertEqual([row[2] for row in data if row[1] == "A::B#read?"], [
                "api/A/B.html#read%3F(%26)-instance-method", "storage/A/B.html#read%3F(%26)-instance-method"])


class SourceLinkTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.root, self.site = self.base / "repo", self.base / "site"
        self.root.mkdir()
        self.site.mkdir()
        self.git("init", "-q")
        self.git("config", "user.name", "Site test")
        self.git("config", "user.email", "site-test@example.invalid")
        self.old = self.root / "src/crystal_click/client.cr"
        self.old.parent.mkdir(parents=True)
        self.old.write_text("old source\n")
        self.git("add", ".")
        self.git("commit", "-qm", "Old layout")
        self.git("tag", "v0.10.1")
        self.new = self.root / "src/crystal-click/internal/client.cr"
        self.new.parent.mkdir(parents=True)
        self.new.write_text("new source\nsecond line\n")
        self.old.unlink()
        self.git("add", "-A")
        self.git("commit", "-qm", "Move source")

    def git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.root), *args], text=True).strip()

    def test_untagged_head_and_stale_tag_are_checked_against_git_tree(self):
        links = docs.SourceLinks(self.root, self.site, "0.10.1")
        head = self.git("rev-parse", "HEAD")
        page = self.site / "api/Client.html"
        path = "src/crystal-click/internal/client.cr"
        self.assertEqual(links.link(path, page, "#L2"), f"{docs.REPO}/blob/{head}/{path}#L2")
        links.verify_url(f"{docs.REPO}/blob/v0.10.1/src/crystal_click/client.cr#L1")
        with self.assertRaisesRegex(ValueError, "Missing source in Git revision"):
            links.verify_url(f"{docs.REPO}/blob/v0.10.1/{path}#L2")
        self.git("tag", "v0.10.2")
        tagged = docs.SourceLinks(self.root, self.site, "0.10.2")
        self.assertEqual(tagged.link(path, page), f"{docs.REPO}/blob/v0.10.2/{path}")

    def test_dirty_and_untracked_files_get_local_line_anchors(self):
        self.new.write_text("changed <source>\nsecond line\n")
        extra = self.new.with_name("untracked.cr")
        extra.write_text("new file\n")
        links = docs.SourceLinks(self.root, self.site, "0.10.1")
        page = self.site / "api/Client.html"
        path = self.new.relative_to(self.root).as_posix()
        self.assertEqual(links.link(path, page, "#L2"), f"../sources/{path}.html#L2")
        rendered = (self.site / "sources" / (path + ".html")).read_text()
        self.assertIn('id="L2"', rendered)
        self.assertIn("changed &lt;source&gt;", rendered)
        self.assertIn("sources/", links.link(extra.relative_to(self.root).as_posix(), page))

    def test_archive_and_compiler_placeholders_use_local_sources(self):
        # A source archive inside another Git checkout must not inherit its HEAD.
        archive = self.root / "archive"
        (archive / "src").mkdir(parents=True)
        (archive / "src/example.cr").write_text("one\ntwo\n")
        links = docs.SourceLinks(archive, self.site, "0.10.1")
        self.assertIsNone(links.ref)
        api = self.site / "api"
        api.mkdir()
        marker = f"{docs.REPO}/blob/{docs.SOURCE_MARKER}/src/example.cr#L2"
        (api / "Example.html").write_text(f'<a href="{marker}">View source</a>')
        (api / "index.json").write_text(json.dumps({"url": marker}))
        (api / "search-index.js").write_text(f'window.index={{"url":"{marker}"}};')
        docs.resolve_site_sources(self.site, links)
        self.assertIn('../sources/src/example.cr.html#L2', (api / "Example.html").read_text())
        self.assertEqual(json.loads((api / "index.json").read_text())["url"],
                         "../sources/src/example.cr.html#L2")
        javascript = (api / "search-index.js").read_text()
        self.assertNotIn(docs.SOURCE_MARKER, javascript)
        self.assertIn('../sources/src/example.cr.html#L2', javascript)

    def test_archive_destination_does_not_require_git_but_checkout_is_protected(self):
        with patch.object(docs.shutil, "which", return_value=None):
            self.assertFalse(docs.git_tracked_at(self.site / "new"))
            with self.assertRaisesRegex(ValueError, "protect tracked files"):
                docs.git_tracked_at(self.root / "src")

    def test_markdown_anchors_and_line_ranges_in_an_archive(self):
        archive = self.root / "archive"
        archive.mkdir()
        (archive / "README.md").write_text(
            "# Hello, `World`!\n\n## Hello, `World`!\n\n```md\n# Hidden\n```\n")
        links = docs.SourceLinks(archive, self.site, "0.10.1")
        page = self.site / "guides/intro.html"
        self.assertEqual(links.link("README.md", page, "#hello-world-1"),
                         "../sources/README.md.html#hello-world-1")
        self.assertEqual(links.link("README.md", page, "#L2-L4"), "../sources/README.md.html#L2-L4")
        rendered = (self.site / "sources/README.md.html").read_text()
        for anchor in ("hello-world", "hello-world-1", "L2", "L2-L4"):
            self.assertIn(f'id="{anchor}"', rendered)
        with self.assertRaisesRegex(ValueError, "Missing Markdown anchor"):
            links.link("README.md", page, "#hidden")
        with self.assertRaisesRegex(ValueError, "Missing source line"):
            links.link("README.md", page, "#L4-L99")

    def test_markdown_anchor_verification_uses_referenced_revision(self):
        readme = self.root / "README.md"
        readme.write_text("# Old heading\n")
        self.git("add", "README.md")
        self.git("commit", "-qm", "Document old heading")
        self.git("tag", "v0.10.2")
        readme.write_text("# New heading\n")
        links = docs.SourceLinks(self.root, self.site, "0.10.2")
        links.verify_url(f"{docs.REPO}/blob/v0.10.2/README.md#old-heading")
        with self.assertRaisesRegex(ValueError, "Missing Markdown anchor"):
            links.verify_url(f"{docs.REPO}/blob/v0.10.2/README.md#new-heading")


if __name__ == "__main__":
    unittest.main()
