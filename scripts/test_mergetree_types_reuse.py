"""Replay the native campaign and reject misleading comparisons."""

from copy import deepcopy
import gzip
import json
import unittest

import report_wide_reuse as report


class ReuseReportTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = json.loads(gzip.decompress(report.ARCHIVE.read_bytes()))

    def test_replay_reproduces_both_tables(self):
        report.validate(self.data)
        rows = report.summary(self.data)
        self.assertEqual(len(rows), 20)
        self.assertEqual(report.csv_text(rows), report.CSV.read_text())
        batches = report.batch_summary(self.data)
        self.assertEqual(len(batches), 10)
        self.assertEqual(report.csv_text(batches), report.BATCH_CSV.read_text())
        self.assertEqual(sum(row["pairs"] for row in batches), 480)
        self.assertEqual(sum(2 * row["rounds"] * row["samples_per_round"] for row in rows), 23040)

    def test_median_combines_open_and_read_on_the_same_sample(self):
        host = report.HOSTS[0]
        cell = deepcopy(self.data["hosts"][host]["results"][0])
        group = cell["rounds"][0]
        cell["rounds"] = [group]
        group["fresh"]["samples"] = [
            dict(open_ns=100, read_ns=1), dict(open_ns=1, read_ns=100), dict(open_ns=1, read_ns=1)]
        group["retained"]["samples"] = [dict(read_ns=51)]
        group["retained"]["setup_ns"] = 101
        row = report.describe(host, cell, self.data["http"][host])
        self.assertEqual(row["fresh_open_read_p50_ns"], 101)
        self.assertEqual(row["paired_saving_p50_ns"], 50)
        self.assertEqual(row["open_read_break_even_scans"], 3)
        group["retained"]["samples"] = [dict(read_ns=101)]
        self.assertEqual(report.describe(host, cell, self.data["http"][host])["open_read_break_even_scans"], "")

    def test_rejects_missing_controls_reopens_and_bad_amortization(self):
        for change in ("controls", "reopen", "setup", "estimate", "order", "samples"):
            cell = deepcopy(self.data["hosts"][report.HOSTS[0]]["results"][0])
            group = cell["rounds"][0]
            if change == "controls":
                cell["controls"].pop()
            elif change == "reopen":
                group["retained"]["samples"][0]["open_ns"] = 1
            elif change == "setup":
                group["retained"]["setup_ns"] = 0
            elif change == "estimate":
                group["amortization"]["break_even_scans"] = 0
            elif change == "order":
                group["order"].reverse()
            else:
                group["fresh"]["samples"].pop()
            with self.subTest(change=change), self.assertRaises(ValueError):
                report.bench.check_cell(cell, report.ROUNDS, report.SAMPLES)

    def test_rejects_wrong_server_or_different_physical_input(self):
        host = report.HOSTS[0]
        for change in ("oracle", "revision", "warmups", "files", "host"):
            server = deepcopy(self.data["http"][host]["27.1"])
            if change == "oracle":
                server["results"]["uint64"]["oracle_sha256"] = "0" * 64
            elif change == "revision":
                server["server_revision"] = "0" * 40
            elif change == "warmups":
                server["warmups"], server["samples"] = 1, 7
            elif change == "files":
                server["results"]["uint64"]["files_sha256"] = "0" * 64
            else:
                server["host"]["platform"] = report.HOSTS[1]
            http = dict(self.data["http"])
            http[host] = {**http[host], "27.1": server}
            with self.subTest(change=change), self.assertRaises(ValueError):
                report.validate(dict(self.data, http=http))

    def test_27_1_controls_cannot_relabel_the_primary_parts(self):
        control = self.data["generated27"]
        self.assertEqual(sum(len(cell["controls"]) for run in control["hosts"].values()
                             for cell in run["results"]), 80)
        hosts = {host: dict(run, generator="26.12.3.7") for host, run in control["hosts"].items()}
        with self.assertRaises(ValueError):
            report.validate(dict(self.data, generated27=dict(control, hosts=hosts)))
        fake = deepcopy(control)
        for host, run in fake["hosts"].items():
            for original, copy in zip(self.data["hosts"][host]["results"], run["results"]):
                copy["files_sha256"] = original["files_sha256"]
                fake["http"][host]["27.1"]["results"][copy["key"]]["files_sha256"] = original["files_sha256"]
        with self.assertRaisesRegex(ValueError, "independent 27.1 parts"):
            report.validate(dict(self.data, generated27=fake))

    def test_rejects_unpaired_or_incomplete_batches(self):
        host = report.HOSTS[0]
        for change in ("input", "order", "pairs", "duration"):
            batch = deepcopy(self.data["batches"][host])
            pairs = batch["results"][0]["pairs"]
            if change == "input":
                batch["oracle"] = "0" * 64
            elif change == "order":
                pairs[1]["first"] = pairs[0]["first"]
            elif change == "pairs":
                pairs.pop()
            else:
                pairs[-1]["fresh_ns"] = 0
            with self.subTest(change=change), self.assertRaises(ValueError):
                report.batches.validate(batch, self.data["hosts"][host], False)


if __name__ == "__main__":
    unittest.main()
