"""Check the warm-cache comparison and challenge the reader lifetime evidence."""
from collections import Counter
from copy import deepcopy
import gzip
import json
import unittest

import report_wide_warm as report
from report_wide_warm import bench


class WarmReadTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = json.loads(gzip.decompress(report.ARCHIVE.read_bytes()))
        cls.primary = cls.data[bench.GENERATORS[0]]["hosts"][report.HOSTS[0]]
        cls.cell = cls.primary["results"][0]

    def test_replay_matches_prior_inputs_and_all_measured_scans(self):
        report.validate(self.data, check_original=True)
        rows = report.summary(self.data)
        self.assertEqual(report.previous.csv_text(rows), report.CSV.read_text())
        self.assertEqual(len(rows), 40)
        self.assertEqual(sum(row["warm_hits"] for row in rows), 23040)
        for row in rows:
            count = row["rounds"] * row["samples_per_round"]
            self.assertEqual(row["warm_hits"], count)
            self.assertEqual(row["warm_fd_reads"], count)
            self.assertEqual(row["writers_hits"], count)
            self.assertEqual(row["same_reader_hits"], 0)
            self.assertEqual(row["same_reader_fd_reads"], 0)

    def test_native_read_timer_matches_the_cache_probe(self):
        def interval(source):
            body = source.split("void scanMatrixOnce(")[1].split("int runMatrix(")[0]
            end = "const UInt64 read_ns = elapsedNanoseconds(read_started);"
            return body[body.index("const auto read_started"):body.index(end) + len(end)]

        before = interval(bench.cpp.cache.harness_source())
        self.assertIn("readRowsCompat(", before)
        self.assertIn("elapsedNanoseconds(read_started)", before)
        self.assertEqual(interval(bench.cpp.harness_source()), before)

    def test_every_position_and_directed_neighbor_is_balanced(self):
        orders = [bench.order(i) for i in range(bench.ROUNDS)]
        for position in zip(*orders):
            self.assertEqual(Counter(position), Counter({arm: 3 for arm in bench.ARMS}))
        edges = Counter(pair for order in orders for pair in zip(order, order[1:]))
        self.assertEqual(edges, Counter({(a, b): 3 for a in bench.ARMS for b in bench.ARMS if a != b}))

    def test_cache_contract_covers_miss_warmup_measured_and_same_reader(self):
        for arm, index, field, value in (
            ("warm", 0, "mark_cache_misses", 0), ("warm", 1, "mark_cache_hits", 0),
            ("warm", bench.WARMUPS, "mark_cache_files", 1), ("warm", -1, "reader_reused", True),
            ("same_reader", -1, "mark_cache_hits", 1), ("same_reader", -1, "prepare_ns", 1),
            ("warm", -1, "blocks", 0), ("same_reader", -1, "decoded_bytes", 65536),
            ("warm", -1, "write_ns", 1), ("writers", -1, "write_ns", 0),
        ):
            run = deepcopy(self.cell["rounds"][0][arm])
            run["scans"][index][field] = value
            with self.subTest(arm=arm, field=field, index=index), self.assertRaises(ValueError):
                bench.check_native(run, arm, self.cell["bytes"])

    def test_rejects_reopen_missing_controls_wrong_revision_and_changed_storage(self):
        for change in ("reopen", "controls", "order", "revision", "storage", "serializer", "checksums"):
            cell = deepcopy(self.cell)
            group = cell["rounds"][0]
            common = group["warm"]["common"]
            if change == "reopen":
                group["retained"]["samples"][0]["open_ns"] = 1
            elif change == "controls":
                cell["controls"].pop()
            elif change == "order":
                group["order"].reverse()
            elif change == "revision":
                common["source_revision"] = "0" * 40
            elif change == "storage":
                common["matrix_reuse"]["data_preserved"] = False
            elif change == "serializer":
                common["verify_bytes"] = False
            else:
                common["checksum_on_read_policy"] = "disabled"
            with self.subTest(change=change), self.assertRaises(ValueError):
                bench.check_cell(cell)

    def test_summary_omits_warmup_and_adds_preparation_before_quantiles(self):
        cell = deepcopy(self.cell)
        for group in cell["rounds"]:
            for i, sample in enumerate(group["warm"]["scans"]):
                if i < bench.WARMUPS:
                    sample.update(read_ns=9999, prepare_ns=9999)
                elif i % 3 == 0:
                    sample.update(read_ns=100, prepare_ns=1)
                elif i % 3 == 1:
                    sample.update(read_ns=1, prepare_ns=100)
                else:
                    sample.update(read_ns=1, prepare_ns=1)
        row = report.describe(report.HOSTS[0], bench.GENERATORS[0], cell)
        self.assertEqual(row["warm_read_p50_ns"], 1)
        self.assertEqual(row["warm_read_p95_ns"], 100)
        self.assertEqual(row["warm_prepare_read_p50_ns"], 101)
        self.assertEqual(row["warm_prepare_read_p95_ns"], 101)

    def test_rejects_mismatched_host_build_or_oracle(self):
        version = bench.GENERATORS[0]
        host = report.HOSTS[0]
        for field in ("cpp", "host", "fixtures_sha256", "oracle"):
            run = dict(self.primary)
            if field == "cpp":
                run["cpp"] = dict(run["cpp"], binary="0" * 64)
            elif field == "host":
                run["host"] = dict(run["host"], platform=report.HOSTS[1])
            elif field == "oracle":
                run["results"] = [dict(self.cell, oracle="0" * 64), *run["results"][1:]]
            else:
                run[field] = "0" * 64
            data = dict(self.data)
            data[version] = {"hosts": {**data[version]["hosts"], host: run}}
            with self.subTest(field=field), self.assertRaises(ValueError):
                report.validate(data)
