"""Falsifiers for the direct-to-destination Wide comparison."""
from collections import Counter
from copy import deepcopy
import gzip
from itertools import permutations
import json
import subprocess
import sys
import unittest

import benchmark_wide_direct as bench
import report_wide_direct as report


class DirectWideTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pair = json.loads(gzip.decompress(report.ARCHIVE.read_bytes()))["runs"][0]
        cls.original = json.loads(gzip.decompress(report.prior.ARCHIVE.read_bytes()))["runs"][0]["direct"]["results"][0]

    def test_balanced_positions_and_predecessors(self):
        orders = [bench.order(i) for i in range(4)]
        for position in zip(*orders):
            self.assertCountEqual(position, bench.ARMS)
        pairs = Counter(pair for order in orders for pair in zip(order, order[1:]))
        self.assertEqual(pairs, Counter(permutations(bench.ARMS, 2)))

    def test_swapped_binaries_are_rejected(self):
        direct = self.pair["direct"]
        hashes = dict(direct["binaries"])
        hashes["into"], hashes["owned"] = hashes["owned"], hashes["into"]
        with self.assertRaisesRegex(ValueError, "binary or source mismatch"):
            bench.verify(direct["builds"], direct["host"]["platform"], direct["candidate_src"], hashes)

    def test_rejects_unmatched_parts_or_invalid_nested_measurements(self):
        def check(cell):
            report.validate_cell(cell, self.original, self.pair["http"])

        source = self.pair["direct"]["results"][0]
        check(source)
        for change in ("oracle", "order", "controls", "samples", "clock", "gc", "allocation"):
            with self.subTest(change=change):
                cell = deepcopy(source)
                group = cell["rounds"][0]
                sample = group["owned"][0]
                if change == "oracle":
                    cell["oracle"] = "0" * 64
                elif change == "order":
                    group["order"].reverse()
                elif change == "controls":
                    cell["controls"].pop()
                elif change == "samples":
                    group["into"].pop()
                elif change == "clock":
                    sample["iteration_ns"] = sample["scan_ns"]
                elif change == "gc":
                    sample["gc_cycles"] = sample["iteration_gc"] + 1
                else:
                    sample["allocated_bytes"] = sample["iteration_bytes"] + 1
                with self.assertRaises(ValueError):
                    check(cell)

    def test_archived_results_recompute(self):
        subprocess.run([sys.executable, "-B", report.__file__, "--check"], check=True, capture_output=True)
