"""Challenge timing pairing, reader safety, raw-sample summaries, and prior pins."""

from collections import Counter
from copy import deepcopy
import gzip
import json
import unittest

import benchmark_wide_hot as bench
import report_wide_hot as report
import report_wide_hot_phases as phases
import report_wide_warm as previous
from report_mergetree_types import NUMERIC_KEYS


def hot_cell(source):
    cell = {key: source[key] for key in ("key", "layout", "sql_type", "definition", "bytes", "oracle",
                                          "files_sha256")}
    cell["controls"] = list(bench.CONTROLS)
    cell["rounds"] = []
    for index, group in enumerate(source["rounds"]):
        cell["rounds"].append({"order": bench.order(index), "old": deepcopy(group["retained"]),
                               "new": deepcopy(group["retained"]),
                               "same_reader": deepcopy(group["same_reader"])})
    return cell


def fake_archive():
    original = json.loads(gzip.decompress(previous.ARCHIVE.read_bytes()))
    data = {"format": 1, "hosts": {}}
    for host in report.HOSTS:
        old = original[bench.GENERATORS[0]]["hosts"][host]
        sdk = dict(old["sdk"], sdk_sha256="a" * 64, benchmark_sha256="b" * 64,
                   binary_sha256=("c" if host == "linux-x86_64" else "d") * 64)
        generators = {}
        for version in bench.GENERATORS:
            run = original[version]["hosts"][host]
            fixtures = {key: run[key] for key in ("fixtures_sha256", "generator", "generator_sha256")}
            generators[version] = dict(
                fixtures_sha256=run["fixtures_sha256"], generator=run["generator"],
                generator_sha256=run["generator_sha256"], rows=bench.ROWS, granularity=bench.ROWS,
                rounds=bench.ROUNDS, warmups=bench.WARMUPS, samples=bench.SAMPLES,
                old_sdk=run["sdk"], cpp=run["cpp"], prior_fixtures=fixtures,
                results=[hot_cell(cell) for cell in run["results"]])
        data["hosts"][host] = dict(format=1, benchmark="mergetree_wide_hot", host=old["host"],
                                   cpus=([0] if host == "linux-x86_64" else None), measurement="e" * 64,
                                   new_sdk=sdk, generators=generators,
                                   started="2026-01-01T00:00:00+00:00", finished="2026-01-01T00:01:00+00:00")
    return data


class HotReadTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        original = json.loads(gzip.decompress(previous.ARCHIVE.read_bytes()))
        cls.source = original[bench.GENERATORS[0]]["hosts"][report.HOSTS[0]]["results"][0]
        cls.cell = hot_cell(cls.source)

    def test_six_permutations_twice_balance_positions_and_neighbors(self):
        orders = [tuple(bench.order(i)) for i in range(bench.ROUNDS)]
        self.assertEqual(len(set(orders)), 6)
        self.assertEqual(orders[:6], orders[6:])
        self.assertEqual(Counter(arm for order in orders for arm in order), Counter({arm: 12 for arm in bench.ARMS}))
        for position in zip(*orders):
            self.assertEqual(Counter(position), Counter({arm: 4 for arm in bench.ARMS}))
        edges = Counter(pair for order in orders for pair in zip(order, order[1:]))
        self.assertEqual(edges, Counter({(a, b): 4 for a in bench.ARMS for b in bench.ARMS if a != b}))

    def test_reader_guards_reject_reopen_fd_io_and_missing_controls(self):
        bench.check_cell(self.cell)
        cases = ("reopen", "cpp_fd_read", "controls", "order")
        for change in cases:
            broken = deepcopy(self.cell)
            group = broken["rounds"][0]
            if change == "reopen":
                group["new"]["samples"][0]["open_ns"] = 1
            elif change == "cpp_fd_read":
                group["same_reader"]["scans"][1]["fd_reads"] = 1
            elif change == "controls":
                broken["controls"].pop()
            else:
                group["order"].reverse()
            with self.subTest(change=change), self.assertRaises(ValueError):
                bench.check_cell(broken)

    def test_summary_keeps_all_timed_samples_and_excludes_cpp_warmups(self):
        cell = deepcopy(self.cell)
        for index, group in enumerate(cell["rounds"]):
            for sample in group["old"]["samples"]:
                sample["read_ns"] = 500 if index == bench.ROUNDS - 1 else 100
            for sample in group["new"]["samples"]:
                sample["read_ns"] = 150
            for sample in group["same_reader"]["scans"][:bench.WARMUPS]:
                sample["read_ns"] = 999999
            for sample in group["same_reader"]["scans"][bench.WARMUPS:]:
                sample["read_ns"] = 200
        row = report.describe(report.HOSTS[0], bench.GENERATORS[0], cell)
        self.assertEqual(row["old_read_p50_ns"], 100)
        self.assertEqual(row["old_read_p95_ns"], 500)
        self.assertEqual(row["same_reader_read_p95_ns"], 200)
        self.assertEqual(row["old_over_same_reader_ratio_p95"], 2.5)
        self.assertEqual(row["new_wins_vs_old"], 1)
        self.assertEqual(row["old_wins_vs_new"], bench.ROUNDS - 1)
        self.assertEqual(row["same_reader_wins_vs_old"], 1)

    def test_diagnostics_include_admission_and_sum_within_each_session(self):
        sessions = []
        for index in range(60):
            setup = 9999 if index < 12 else (10 if index % 2 else 20)
            reads = [1] * 64
            reads[2] = 50 if index % 2 else 30
            probes = [dict(guard=2, checksum=1, copy=3) for _ in range(8)]
            sessions.append(dict(setup=setup, reads=reads, probes=probes))
        case = dict(type="UInt64", sessions=sessions)
        row = phases.summarize("linux-arm64", "after", case)
        self.assertEqual(row["setup_p95_ns"], 20)
        self.assertEqual(row["read3_p50_ns"], 40)
        self.assertEqual(row["setup_and_3_p95_ns"], 62)
        self.assertEqual(row["hot_p95_ns"], 1)
        sessions[0]["reads"].pop()
        with self.assertRaises(ValueError):
            phases.summarize("linux-arm64", "after", case)

    def test_report_replays_both_prior_archives_and_rejects_cpp_repin(self):
        data = fake_archive()
        report.validate(data)
        broken = deepcopy(data)
        broken["hosts"][report.HOSTS[0]]["generators"][bench.GENERATORS[0]]["cpp"]["binary"] = "0" * 64
        with self.assertRaises(ValueError):
            report.validate(broken)


if __name__ == "__main__":
    unittest.main()
