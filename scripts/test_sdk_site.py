"""Release and offline navigation contracts for the CrystalClick site."""
import json
from pathlib import Path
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
        self.assertIn("releases/tag/v" + docs.VERSION, (docs.ROOT / "README.md").read_text())
        self.assertEqual(set(docs.TITLES), set(docs.REFERENCES))

    def test_benchmark_downloads_stay_local(self):
        source = docs.ROOT / "docs/mergetree-benchmark-linux.md"
        self.assertEqual(len(docs.BENCHMARK_DOWNLOADS), 9)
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


if __name__ == "__main__":
    unittest.main()
