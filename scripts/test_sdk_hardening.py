"""Fast negative controls for the S8 coverage and offline HTML checks."""
import copy
import json
import subprocess
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import audit_sdk
import benchmark_sdk_read
import check_sdk_examples
import build_sdk_docs as docs


class ScanBenchmarkTest(unittest.TestCase):
    def test_collection_meter_reports_cost_per_query_including_zero_collection_samples(self):
        cost = benchmark_sdk_read.collection_cost
        self.assertEqual(cost([{"transport_reads": 1}]), "")
        idle = {"gc_cycles": 0, "gc_cpu_ns": 0}
        active = {"gc_cycles": 3, "gc_cpu_ns": 500_000}
        self.assertEqual(cost([idle, active]), ", 1.50 collections/query, 0.250 ms GC CPU/query")
        for bad in ({}, {"gc_cycles": 1}, dict(idle, gc_cpu_ns=9), dict(idle, gc_cycles=-2),
                    dict(active, gc_cpu_ns=-1)):
            with self.assertRaisesRegex(ValueError, "collection"):
                cost([active, bad])

    def test_scan_checks_observed_blocks_including_a_final_partial_block(self):
        def run(rows, full, tail):
            sample = dict(rows=rows, block_size=65536, elapsed_ms=3, first_ms=1,
                          cpu_ms=2, allocated=rows, full_blocks=full, tail_rows=tail)
            proc = subprocess.CompletedProcess([], 0, stdout=json.dumps(sample) + "\n",
                                               stderr="100 maximum resident set size")
            with patch.object(benchmark_sdk_read.subprocess, "run", return_value=proc):
                return benchmark_sdk_read.measure("probe", "scan", 9000, rows, 1, block_size=65536)

        self.assertEqual(run(655360, 10, 0)["rows"], 655360)
        self.assertEqual(run(655361, 10, 1)["rows"], 655361)
        self.assertEqual(run(5, 0, 5)["rows"], 5)
        for full, tail in ((9, 32768), (10, 2), (None, None)):
            with self.assertRaisesRegex(ValueError, "observed scan blocks"):
                run(655360, full, tail)

    def test_old_probe_cannot_silently_use_the_default_block_size(self):
        result = subprocess.CompletedProcess([], 0, stdout='{"rows":5}\n',
                                             stderr="100 maximum resident set size")
        with patch.object(benchmark_sdk_read.subprocess, "run", return_value=result):
            with self.assertRaisesRegex(ValueError, "ignored the requested block size"):
                benchmark_sdk_read.measure("old", "scan", 9000, 5, 1, block_size=65536)

    def test_receive_reuse_counts_constructions_and_accepts_old_controls(self):
        self.assertEqual(benchmark_sdk_read.receive_reuse([{"transport_reads": 1}]), "")
        sample = dict(slab_requests=7, slab_allocations=2, lane_requests=0, lane_allocations=0,
                      wide_requests=4, wide_allocations=3)
        second = dict(slab_requests=1, slab_allocations=1, lane_requests=4, lane_allocations=2,
                      wide_requests=0, wide_allocations=0)
        self.assertEqual(benchmark_sdk_read.receive_reuse([sample, second]),
                         ", 16 KiB reused 5/8, 64 KiB reused 2/4, 512 KiB reused 1/4")
        for invalid in (-1, 8):
            with self.assertRaises(ValueError):
                benchmark_sdk_read.receive_reuse([dict(sample, slab_allocations=invalid), second])

    def test_each_scan_position_is_balanced_without_a_baseline_scan(self):
        orders = benchmark_sdk_read.variant_orders("views", "new", "old", True, False)
        expected = {("baseline", "old", "views"), ("current", "new", "views"), ("current", "new", "scan")}
        self.assertEqual(len(set(orders)), 6)
        for order in orders:
            self.assertEqual(set(order), expected)
        for position in zip(*orders):
            for variant in expected:
                self.assertEqual(position.count(variant), 2)

    def test_two_paths_still_alternate_and_can_start_in_reverse(self):
        for baseline, scans in (("old", False), (None, True)):
            orders = benchmark_sdk_read.variant_orders("views", "new", baseline, scans, False)
            reverse = benchmark_sdk_read.variant_orders("views", "new", baseline, scans, True)
            self.assertEqual(len(orders), 2)
            self.assertEqual(orders[0], orders[1][::-1])
            self.assertEqual(orders, reverse[::-1])
        self.assertEqual(benchmark_sdk_read.variant_orders("rows", "new", None, False, False),
                         [(("current", "new", "rows"),)])


class CoverageGateTest(unittest.TestCase):
    def setUp(self):
        self.report = {"methods": ["a", "b"], "entered": ["a", "b"], "uncovered": [],
                       "docs": {"all": {"types": 1, "methods": 3, "missing_type_docs": [],
                                        "missing_method_docs": []}}}

    def test_record_body_location_preserves_only_the_matching_method(self):
        lines = ["    def attempt? : AttemptRef?", "      attempt", "    end"]
        self.assertEqual(audit_sdk.definition_line(lines, 2, "attempt?"), 1)
        self.assertEqual(audit_sdk.definition_line(lines, 2, "attempt"), 2)
        self.assertEqual(audit_sdk.definition_line(lines, 1, "attempt?"), 1)

    def test_override_requires_local_and_rendered_docs(self):
        lines = ["    # Report the delivery status.", "    def inspect(io)"]
        self.assertFalse(audit_sdk.documented_method(lines, 2, {}))
        self.assertFalse(audit_sdk.documented_method(["", lines[1]], 2, {"doc": "Inherited"}))
        self.assertTrue(audit_sdk.documented_method(lines, 2, {"doc": "Report the delivery status."}))

    def test_discovery_uses_internal_definitions_and_ignores_forwarders(self):
        path = "src/crystal-click/internal/client.cr"
        lines = (audit_sdk.ROOT / path).read_text().splitlines()
        line = next(i for i, source in enumerate(lines, 1) if source.lstrip().startswith("def request("))
        nodes = [{"full_name": "CrystalClick::" + name.replace("/", "::"), "doc": "Type"}
                 for name in docs.API_TYPES]
        client = next(node for node in nodes if node["full_name"] == "CrystalClick::Client")
        client["instance_methods"] = [
            {"name": "request", "location": {"filename": path, "line_number": line},
             "doc": "Request", "def": {"visibility": "Public"}},
            {"name": "request", "location": {"filename": "src/crystal_click.cr", "line_number": 1}},
        ]
        report, methods = audit_sdk.discover({"types": nodes})
        self.assertEqual(report["landing"]["types"], len(docs.API_TYPES))
        self.assertEqual(list(methods.values()), [(path, line - 1)])

    def test_missing_hit_even_if_summary_is_stale(self):
        self.assertEqual(audit_sdk.coverage_gaps(self.report), [])
        self.report["entered"].pop()
        self.assertIn("b", " ".join(audit_sdk.coverage_gaps(self.report)))

    def test_missing_type_method_and_empty_inventory(self):
        for key in ("missing_type_docs", "missing_method_docs"):
            report = copy.deepcopy(self.report)
            report["docs"]["all"][key].append("missing")
            self.assertIn("missing", " ".join(audit_sdk.coverage_gaps(report)))
        self.report["methods"].clear()
        self.report["entered"].clear()
        self.assertTrue(audit_sdk.coverage_gaps(self.report))


class GuidesTest(unittest.TestCase):
    def test_guide_checks_cannot_borrow_another_examples_output(self):
        check_sdk_examples.check_output(7, ["42", "1"])
        check_sdk_examples.check_output(12, ["10"])
        for index, lines in ((7, ["42", "42", "1"]), (12, []),
                             (5, ["100000", "CrystalClick::DiagnosticStatus::Missing",
                                  "CrystalClick::DiagnosticStatus::Present",
                                  "CrystalClick::DiagnosticStatus::Missing"])):
            with self.assertRaises(RuntimeError):
                check_sdk_examples.check_output(index, lines)

    def test_table_preserves_compiled_markup_and_code_samples(self):
        body = ('<p>| Name | Effect |\n| --- | --- |\n'
                '| <code>name</code> | <a href="x">label</a> |</p>')
        sample = '<pre><code>| x | y |</code></pre>'
        rendered = docs.render_tables(body + sample)
        self.assertIn('<th scope="col">Name</th>', rendered)
        self.assertIn('<td><a href="x">label</a></td>', rendered)
        self.assertIn('<td><code>name</code></td>', rendered)
        self.assertIn(sample, rendered)
        self.assertEqual(rendered.count('<table>'), 1)
        with self.assertRaises(ValueError):
            docs.render_tables(body.replace(' | Effect', ''))

    def test_member_links_follow_compiler_signatures_and_require_targets(self):
        with TemporaryDirectory() as tmp:
            site = Path(tmp)
            root = site / "api/CrystalClick"
            root.mkdir(parents=True)
            page = root / "Client.html"
            page.write_text('<div id="session(&amp;)-instance-method"></div>'
                            '<div id="inspector(timeout:Int32)-instance-method"></div>')
            links = docs.client_member_links(site)
            self.assertEqual(links["Client#session"], "../api/CrystalClick/Client.html#session(%26)-instance-method")
            self.assertIn("#inspector(", links["Client#inspector"])
            page.write_text("")
            with self.assertRaises(ValueError):
                docs.client_member_links(site)


if __name__ == "__main__":
    unittest.main()
