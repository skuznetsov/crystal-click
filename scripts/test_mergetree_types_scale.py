"""Challenge parallel scale denominators, worker skew, overlap, and paired wins."""

from copy import deepcopy
import csv
import gzip
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import report_wide_scale as report


def sample_worker(start, end, p50, p95, verified=True):
    return dict(start_ns=start, end_ns=end, verified=verified, p50_ns=p50, p95_ns=p95,
                read_sum_ns=(end - start) * 2)


def pair(round_index, mode="writing", *, sdk_end=1_500_000_000, cpp_end=3_000_000_000):
    def arm(end, p50, p95):
        return {
            "workers": [sample_worker(0, 1_000_000_000, p50, p95),
                        sample_worker(10_000_000, end, p50 * 3, p95 * 2)],
            "writes": [[1, 10_000_010, 10_000_040], [2, 20_000_000, 20_000_050],
                       [3, end - 1, end]],
        }

    return dict(case="ch64", mode=mode, count=2, round=round_index, order=["sdk", "cpp"],
                sdk=arm(sdk_end, 100 + round_index, 1_000 + round_index),
                cpp=arm(cpp_end, 200 + round_index, 2_000 + round_index))


def synthetic_run(host):
    pairs = []
    for case in report.bench.CASES:
        for mode in report.bench.MODES:
            for count in report.bench.COUNTS[host]:
                for round_index in range(report.bench.ROUNDS):
                    current = dict(case=case, mode=mode, count=count, round=round_index,
                                   order=["sdk", "cpp"])
                    for arm, duration in (("sdk", 1_000_000_000), ("cpp", 2_000_000_000)):
                        current[arm] = {
                            "workers": [sample_worker(index * 1_000_000,
                                                       duration + index * 500_000,
                                                       100 + index, 200 + index)
                                        for index in range(count)],
                            "writes": [],
                        }
                    pairs.append(current)
    return dict(host=host, measurement="a" * 64, sdk="b" * 64, harness="c" * 64,
                inputs={"part": "d" * 64}, pairs=pairs)


class WideScaleReportTests(unittest.TestCase):
    def test_two_reader_denominator_worker_skew_overlap_and_writer_progress(self):
        groups = [pair(index) for index in range(report.bench.ROUNDS)]
        row = report.describe("linux-x86_64", "ch64", "writing", 2, groups,
                              {"sdk": [100] * report.bench.ROUNDS,
                               "cpp": [50] * report.bench.ROUNDS})

        expected_sdk_mrows = 2 * report.bench.SCANS * report.bench.ROWS * 1000 / 1_500_000_000
        self.assertEqual(row["sdk_million_rows_per_sec_median"], expected_sdk_mrows)
        self.assertEqual(row["sdk_read_p50_ns_median"], 205)
        self.assertEqual(row["sdk_slowest_read_p95_ns_median"], 2005)
        self.assertAlmostEqual(row["sdk_all_worker_overlap_fraction_median"], 990_000_000 / 1_500_000_000)
        self.assertEqual(row["sdk_writer_completed_median"], 2)
        self.assertAlmostEqual(row["sdk_writer_versions_per_sec_median"], 2 * 1_000_000_000 / 990_000_000)
        self.assertEqual(row["sdk_writer_call_ns_median"], 40)
        self.assertEqual(row["sdk_scaling_vs_1_median"], expected_sdk_mrows / 100)
        self.assertEqual(row["sdk_wins"], report.bench.ROUNDS)
        self.assertEqual(row["cpp_wins"], 0)
        self.assertEqual(row["ties"], 0)
        self.assertEqual(row["sdk_cpp_throughput_ratio_median"], 2)

    def test_median_uses_every_round_and_keeps_per_round_win_counts(self):
        groups = [pair(index) for index in range(report.bench.ROUNDS)]
        groups[-1] = pair(report.bench.ROUNDS - 1, sdk_end=4_000_000_000, cpp_end=1_000_000_000)
        row = report.describe("linux-x86_64", "ch64", "writing", 2, groups,
                              {"sdk": [100] * report.bench.ROUNDS,
                               "cpp": [100] * report.bench.ROUNDS})
        self.assertEqual(row["sdk_wins"], report.bench.ROUNDS - 1)
        self.assertEqual(row["cpp_wins"], 1)
        self.assertEqual(row["ties"], 0)
        self.assertEqual(row["rounds"], report.bench.ROUNDS)

    def test_missing_all_reader_overlap_is_rejected(self):
        broken = pair(0)
        broken["sdk"]["workers"] = [sample_worker(0, 10, 1, 2), sample_worker(20, 30, 1, 2)]
        with self.assertRaisesRegex(ValueError, "missing all-worker overlap"):
            report.round_values(broken, "sdk", 2)

    def test_idle_writer_columns_are_blank_and_csv_header_is_stable(self):
        groups = [pair(index, mode="idle") for index in range(report.bench.ROUNDS)]
        row = report.describe("linux-x86_64", "ch64", "idle", 2, groups,
                              {"sdk": [100] * report.bench.ROUNDS,
                               "cpp": [50] * report.bench.ROUNDS})
        self.assertEqual(row["sdk_writer_completed_median"], "")
        self.assertEqual(row["sdk_writer_versions_per_sec_median"], "")
        rendered = report.csv_text([row])
        parsed = list(csv.DictReader(io.StringIO(rendered)))
        self.assertEqual(tuple(parsed[0]), report.CSV_FIELDS)
        self.assertEqual(parsed[0]["cpp_writer_call_ns_median"], "")
        self.assertEqual(rendered, report.csv_text([deepcopy(row)]))

    def test_summary_covers_host_count_matrix_and_uses_each_one_reader_baseline(self):
        data = {"format": 1, "hosts": {host: synthetic_run(host) for host in report.bench.HOSTS}}
        rows = report.summary(data)
        expected_rows = sum(len(report.bench.COUNTS[host]) for host in report.bench.HOSTS) \
            * len(report.bench.CASES) * len(report.bench.MODES)
        self.assertEqual(len(rows), expected_rows)
        self.assertTrue(all(row["sdk_scaling_vs_1_median"] == 1
                            and row["cpp_scaling_vs_1_median"] == 1
                            for row in rows if row["workers"] == 1))
        self.assertEqual(rows[0]["host"], report.bench.HOSTS[0])
        self.assertEqual(rows[0]["case"], report.bench.CASES[0])
        self.assertEqual(rows[0]["mode"], report.bench.MODES[0])
        self.assertEqual(rows[0]["workers"], 1)

    def test_cross_host_source_and_input_pins_must_match(self):
        data = {"format": 1, "hosts": {
            host: dict(host=host, measurement="a" * 64, sdk="b" * 64, harness="c" * 64,
                       inputs={"part": "d" * 64}, pairs=[])
            for host in report.bench.HOSTS}}
        with patch.object(report.bench, "validate"):
            report.validate(data)
            for field in ("measurement", "sdk", "harness", "inputs"):
                changed = deepcopy(data)
                if field == "inputs":
                    changed["hosts"][report.bench.HOSTS[-1]][field]["part"] = "e" * 64
                else:
                    changed["hosts"][report.bench.HOSTS[-1]][field] = "e" * 64
                with self.subTest(field=field), self.assertRaisesRegex(ValueError, "differ across hosts"):
                    report.validate(changed)


class WideScaleWitnessTests(unittest.TestCase):
    def test_archived_descriptor_counts_support_the_layout_comparison(self):
        data = json.loads(gzip.decompress(report.ARCHIVE.read_bytes()))
        for batch in data.values():
            for run in batch["hosts"].values():
                per_case = {case: set() for case in report.bench.CASES}
                for group in run["pairs"]:
                    for worker in group["cpp"]["workers"]:
                        per_case[group["case"]].add(worker["fd_reads"])
                self.assertEqual(per_case, {"ch64": {0}, "ch32": {0}, "sdk64": {5 * report.bench.SCANS}})

    def test_duplicate_run_and_changed_repeat_binary_are_rejected(self):
        data = json.loads(gzip.decompress(report.ARCHIVE.read_bytes()))
        report.validate_campaign(data, False)
        host = report.bench.HOSTS[0]
        earlier = data["results"]["hosts"][host]
        later = data["repeat"]["hosts"][host]
        for field, value in (("started", earlier["started"]), ("binaries", dict(later["binaries"], sdk="f" * 64))):
            with self.subTest(field=field), patch.dict(later, {field: value}), self.assertRaises(ValueError):
                report.validate_campaign(data, False)
        pair = next(p for p in later["pairs"] if p["mode"] == "writing")
        with patch.dict(pair["sdk"]["consumed"], {"part": "e" * 64}), self.assertRaises(ValueError):
            report.validate_campaign(data, False)

    def test_replay_detects_reordered_timings_even_when_percentiles_agree(self):
        b = report.bench
        rows = [1, 2] * (b.SCANS // 2)
        worker = dict(start_ns=10, end_ns=10000, verified=b.SCANS, reads=rows)
        spec = dict(order=["sdk"])
        expected = b.summarize(deepcopy(worker))
        group = dict(sdk=dict(workers=[expected]))
        data = dict(hosts={"example": dict(pairs=[group])})
        with tempfile.TemporaryDirectory() as tmp, patch.object(b, "schedule", return_value=[spec]):
            for reverse in (False, True):
                with gzip.open(Path(tmp) / "scale-example.samples.gz", "wt") as stream:
                    stream.write(json.dumps([spec, "sdk", [worker]]) + "\n")
                if reverse:
                    with self.assertRaisesRegex(ValueError, "raw observations"):
                        report.check_samples(data, Path(tmp))
                else:
                    self.assertEqual(report.check_samples(data, Path(tmp)), b.SCANS)
                rows.reverse()

    def test_balanced_order_at_each_point(self):
        for host in report.bench.HOSTS:
            by_point = {}
            for spec in report.bench.schedule(host):
                key = spec["case"], spec["mode"], spec["count"]
                by_point.setdefault(key, []).append(spec["order"][0])
            for order in by_point.values():
                self.assertEqual(order.count("sdk"), report.bench.ROUNDS // 2)
                self.assertEqual(order.count("cpp"), report.bench.ROUNDS // 2)

    def test_reject_false_concurrency_stale_readback_and_lost_verification(self):
        b = report.bench
        workers = [dict(start_ns=start, end_ns=end, verified=b.SCANS,
                        p50_ns=1, p95_ns=2, read_sum_ns=b.SCANS, samples_sha256="a" * 64)
                   for start, end in [(100, 5000), (200, 4800)]]
        good = dict(workers=workers, writes=[[0, 1, 20], [1, 110, 150], [2, 201, 250], [3, 4801, 4900]],
                    consumed=dict(version=2, arms=list(b.ARMS), oracle="b" * 64, part="c" * 64))

        def check(record):
            b.check_arm(record, "sdk", "sdk64", "writing", 2)

        check(good)
        for name, change in (
            ("lost worker", lambda r: r["workers"].pop()),
            ("missing check", lambda r: r["workers"][0].update(verified=b.SCANS - 1)),
            ("disjoint", lambda r: r["workers"][1].update(start_ns=5100, end_ns=9500)),
            ("outside overlap", lambda r: r["writes"].__setitem__(2, [2, 155, 199])),
            ("old version", lambda r: r["consumed"].update(version=1)),
            ("post-window version", lambda r: r["consumed"].update(version=3)),
            ("one engine", lambda r: r["consumed"].update(arms=["sdk"])),
            ("repeated bytes", lambda r: r["consumed"].update(oracle=b.PINS["oracle64"])),
            ("writer restarted", lambda r: r["writes"].append([0, 5100, 5200])),
        ):
            record = deepcopy(good)
            change(record)
            with self.subTest(name=name), self.assertRaises(ValueError):
                check(record)

    def test_retained_cpp_witness_distinguishes_the_part_layouts(self):
        b = report.bench
        w = dict(start_ns=1, end_ns=10_000, verified=b.SCANS, p50_ns=1, p95_ns=2,
                 read_sum_ns=b.SCANS, samples_sha256="a" * 64, fd_reads=0,
                 blocks=b.SCANS * 8, mark_hits=0, mark_misses=0, mark_loads=0)
        record = dict(workers=[w], writes=[], consumed=None)
        b.check_arm(record, "cpp", "ch64", "idle", 1)
        with self.assertRaises(ValueError):
            b.check_arm(record, "cpp", "sdk64", "idle", 1)
        for field in ("mark_hits", "mark_misses", "mark_loads", "fd_reads", "blocks"):
            skew = deepcopy(record)
            skew["workers"][0][field] += 1
            with self.subTest(field=field), self.assertRaises(ValueError):
                b.check_arm(skew, "cpp", "ch64", "idle", 1)


if __name__ == "__main__":
    unittest.main()
