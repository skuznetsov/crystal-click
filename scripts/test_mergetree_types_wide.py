"""Falsifiers for the SDK A/B experiment, writer comparison and server evidence."""
from collections import Counter
from copy import deepcopy
import gzip
import json
import subprocess
import sys
import unittest
from unittest.mock import patch

import benchmark_wide_rowbinary as experiment
import report_wide_rowbinary as report


class ProtocolTests(unittest.TestCase):
    def test_build_order_is_balanced_at_every_group_position(self):
        for offset in range(len(report.NUMERIC_KEYS)):
            positions = Counter()
            orders = set()
            for index in range(offset, offset + 6):
                order = experiment.process_order(index)
                self.assertCountEqual(order, experiment.ARMS)
                groups = list(dict.fromkeys(arm.split("_")[0] for arm in order))
                orders.add(tuple(groups))
                for reader in experiment.READERS:
                    before = order.index(reader + "_before")
                    after = order.index(reader + "_after")
                    self.assertEqual(abs(before - after), 1)
                    positions[reader, groups.index(reader), before < after] += 1
            self.assertEqual(orders, set(experiment.ORDERS))
            self.assertEqual(positions, Counter({(r, pos, first): 1 for r in experiment.READERS
                                                 for pos in range(3) for first in (False, True)}))

    def test_writer_control_and_order_must_agree_with_scan(self):
        self.assertEqual(len(set(experiment.WRITERS)), 6)
        for index, order in enumerate(experiment.WRITERS):
            sample = dict(prepare_ns=3, read_ns=12, write_ns=11,
                          write_comparison=dict(order=list(order), per_value_ns=11, server_ns=10, bulk_ns=1))
            experiment.check_writer(sample, index)
            with self.assertRaises(ValueError):
                experiment.check_writer(sample, index + 1)
            with self.assertRaises(ValueError):
                experiment.check_writer(dict(sample, write_ns=10), index)


class EvidenceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.first = json.loads(gzip.decompress(report.ARCHIVE.read_bytes()))["runs"][0]

    def test_published_report_recomputes(self):
        subprocess.run([sys.executable, "-B", report.__file__, "--check"], check=True, capture_output=True)

    def test_reject_inconsistent_inputs_and_incomplete_controls(self):
        with patch.object(report, "CELLS", report.CELLS[:1]):
            report.validate(dict(format=1, runs=[self.first]))
            for field in ("writer", "identity", "order", "controls", "sdk", "version", "part", "build", "scan", "count"):
                pair = deepcopy(self.first)
                direct, server = pair["direct"], pair["http"]
                cell = direct["results"][0]
                group = cell["rounds"][0]
                if field == "writer":
                    group["cpp"][0]["write_comparison"]["bulk_ns"] = 0
                elif field == "identity":
                    cell["oracle"] = server["results"][cell["key"]]["oracle_sha256"] = "b" * 64
                elif field == "order":
                    group["order"].reverse()
                elif field == "controls":
                    cell["controls"].pop()
                elif field == "sdk":
                    direct["builds"]["builds"]["typed_after"]["sdk"] = direct["baseline_src"]
                elif field == "version":
                    server["server_revision"] = "a" * 40
                elif field == "part":
                    server["results"][cell["key"]]["files_sha256"] = "0" * 64
                elif field == "build":
                    binaries = direct["binaries"]
                    binaries["typed_before"], binaries["typed_after"] = binaries["typed_after"], binaries["typed_before"]
                elif field == "scan":
                    group["generic_after"][0]["scan_ns"] += 1
                elif field == "count":
                    group["generic_before"].pop()
                with self.subTest(field=field), self.assertRaises(ValueError):
                    report.validate(dict(format=1, runs=[pair]))

    def test_statistics_preserve_pairs_and_exclude_warmups(self):
        pair = deepcopy(self.first)
        cell = pair["direct"]["results"][0]
        server = pair["http"]
        group = server["results"][cell["key"]]["samples"]
        for i, sample in enumerate(group[server["warmups"]:]):
            sample["RowBinary"]["server_ns"], sample["Null"]["server_ns"] = [(5, 2), (15, 16), (20, 19)][i % 3]
        for i, s in enumerate(s for g in cell["rounds"] for s in g["cpp"]):
            s["read_ns"], s["write_comparison"]["server_ns"] = [(5, 25), (20, 11), (21, 9)][i % 3]
        observed = report.describe(pair, cell)
        self.assertEqual(observed["cpp_server_scan_ns_p50"], 30)
        self.assertEqual(observed["http_paired_delta_server_ns_p50"], 1)
        self.assertEqual(observed["http_paired_delta_server_ns_p95"], 3)
        self.assertEqual(observed["http_rowbinary_server_ns_p95"], 20)


if __name__ == "__main__":
    unittest.main()
