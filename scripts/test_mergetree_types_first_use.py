"""Reject misleading cache, decoder and open evidence before publishing a comparison."""
from collections import Counter
from copy import deepcopy
import gzip
import json
import unittest

import report_wide_first_use as report


class FirstUseTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = json.loads(gzip.decompress(report.ARCHIVE.read_bytes()))
        cls.host = cls.data["hosts"][report.HOSTS[0]]

    def test_replay_reproduces_every_published_row(self):
        report.validate(self.data)
        rows = report.summary(self.data)
        self.assertEqual(report.csv_text(rows), report.CSV.read_text())
        self.assertEqual(report.render(rows, self.host["lz4"][0]["shapes"]),
                         report.DOC.read_text().partition(report.MARKER)[2])
        self.assertEqual(Counter(r["study"] for r in rows),
                         {"cache": 48, "match": 24, "sdk": 200, "decoder": 140, "sql": 32})
        self.assertEqual(sum(r["samples"] for r in rows if r["metric"] == "read"), 36864)

    def test_balanced_position_and_neighbors(self):
        def check(orders):
            arms = set(orders[0])
            for position in zip(*orders):
                self.assertEqual(Counter(position), {a: len(orders) // len(arms) for a in arms})
            pairs = Counter((a, b) for order in orders for a, b in zip(order, order[1:]))
            self.assertEqual(pairs, {(a, b): len(orders) // len(arms) for a in arms for b in arms if a != b})
        for groups in (self.host["27.1"]["cache"]["results"][0]["rounds"], self.host["match"]["rounds"],
                       self.host["27.1"]["sql"]["rounds"][report.sql.WARMUPS:]):
            check([list(g) for g in groups])
        check([r["native"]["order"] for r in self.host["lz4"][1:] if r["type"] == "uint64"])

    def test_empty_and_warm_must_have_observed_events(self):
        for arm, first, event in (("empty", False, "mark_cache_misses"), ("warm", True, "mark_cache_files"),
                                  ("warm", False, "mark_cache_hits"), ("null", False, "mark_cache_files")):
            cell = deepcopy(self.host["27.1"]["cache"]["results"][0])
            process = cell["rounds"][0][arm]
            sample = process["first"] if first else process["samples"][0]
            sample[event] = 0
            with self.subTest(arm=arm, event=event), self.assertRaisesRegex(ValueError, "wrong cache events"):
                report.bench.validate_cell("cache", cell)

    def test_matching_binaries_need_every_control_and_stable_ownership(self):
        for change in ("ownership", "control", "direction", "miss"):
            run = deepcopy(self.host["match"])
            group = run["rounds"][0]
            if change == "ownership":
                group["grow"]["reuse"]["unique_before"] = False
            elif change == "control":
                run["controls"].pop()
            elif change == "direction":
                group["stock"] = group.pop("stock")
            else:
                group["both"]["samples"][-1]["mark_cache_misses"] = 1
            with self.subTest(change=change), self.assertRaises(ValueError):
                report.match_copy.validate(run)

    def test_sql_requires_identical_work_and_real_cache_transition(self):
        for arm in report.sql.ARMS:
            for event in range(len(report.sql.EVENTS)):
                run = deepcopy(self.host["26.12"]["sql"])
                run["rounds"][-1][arm]["events"][event] += 1
                with self.subTest(arm=arm, event=event), self.assertRaisesRegex(ValueError, "unexpected mark cache"):
                    report.sql.validate(run)

    def test_decoder_batch_count_geometry_oracle_and_order(self):
        for key, value in (("iterations", 0), ("order", []), ("outputs_match_oracle", False),
                           ("decoded_bytes", 42), ("ch_grow_ns_per_pass", float("nan"))):
            rows = deepcopy(self.host["lz4"])
            rows[1]["native"][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                report.validate_lz4(rows, self.host["sdk"], False)
        for change in ("oracle", "order", "shape", "tail"):
            rows = deepcopy(self.host["lz4"])
            if change == "oracle":
                rows[2]["oracle_sha256"] = "a" * 64
            elif change == "order":
                rows[2]["crystal"].reverse()
            elif change == "shape":
                rows[0]["shapes"]["uint64"]["long_bytes"] = 524288
            else:
                rows.pop()
            with self.subTest(change=change), self.assertRaises(ValueError):
                report.validate_lz4(rows, self.host["sdk"], False)

    def test_reject_cross_run_substitution(self):
        for change in ("baseline", "server", "part", "probe"):
            data = deepcopy(self.data)
            h = data["hosts"][report.HOSTS[0]]
            if change == "baseline":
                h["27.1"]["cache"]["binaries"]["original"] = "a" * 64
            elif change == "server":
                h["26.12"]["sql"]["server_sha256"] = "b" * 64
            elif change == "part":
                h["match"]["files_sha256"] = "c" * 64
            else:
                h["sdk"]["builds"]["after"]["probe_sha256"] = "d" * 64
            with self.subTest(change=change), self.assertRaises(ValueError):
                report.validate(data)

    def test_generated_variants_require_one_unambiguous_anchor(self):
        for transform, anchor in [
            (report.match_copy.grow_copy, "        if (likely(offset >= 32))"),
            (report.match_copy.short_copy, "            if (has_byte_shuffle)\n"
             "                store16(op, shuffle(load16(match), repeat_tables.masks[offset < 16 ? offset : 16]));"),
        ]:
            self.assertIn("memcpy(", transform(anchor))
            for broken in ("", anchor * 2):
                with self.assertRaises(ValueError):
                    transform(broken)


if __name__ == "__main__":
    unittest.main()
