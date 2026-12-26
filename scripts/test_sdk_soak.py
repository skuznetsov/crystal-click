"""Fast controls for the SDK soak harness. No ClickHouse or compiler required."""
import copy
import json
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

import soak_sdk as soak


def event(kind="progress", elapsed=5, n=1, duration=20):
    latency = {name: {"p95": 1.0, "p99": 2.0, "max": 2.0}
               for name in ("native", "http", "insert", "cancel")}
    return {"event": kind, "elapsed_s": elapsed, "duration_s": duration,
            "native_queries": n * 3, "http_queries": n,
            "insert_batches": n, "insert_rows": n * 256, "cancellations": min(n, 1),
            "latency_ms": latency}


def accept(events, obj, now=1):
    return events.accept(json.dumps(obj).encode(), now)


class VersionTests(unittest.TestCase):
    def test_pinned_full_requires_all_distinct_families_and_compiler(self):
        versions = ["26.9.22.1", "26.11.1.2919", "27.1.1.2331"]
        self.assertEqual(soak.check_versions("1.21.0", versions, 1800, "linux"), "full")
        self.assertEqual(soak.check_versions("1.21.0", versions, 1799, "linux"), "smoke")
        self.assertEqual(soak.check_versions("1.22.3", versions, 1800, "linux"), "custom")
        self.assertEqual(soak.check_versions("1.21.0", versions, 1800, "darwin"), "custom")
        self.assertEqual(soak.check_versions("1.21.0", versions[:2] + [versions[0]], 1800, "linux"), "custom")
        self.assertEqual(soak.check_versions("1.21.0", versions[:1], 10, "linux"), "custom-smoke")

    def test_require_full_rejects_smoke_before_building(self):
        with tempfile.TemporaryDirectory() as temp:
            report = Path(temp) / "report.json"
            command = ["soak_sdk.py", "--require-full", "--duration", "5",
                       "--report", str(report), "--clickhouse", __file__]
            with (patch.object(soak.sys, "argv", command),
                  patch.object(soak, "resolve_binary", return_value=Path(__file__)),
                  patch.object(soak, "command_output", side_effect=["Crystal 1.21.0", "version 27.1.1.2336"]),
                  patch.object(soak.subprocess, "run") as build,
                  patch("builtins.print")):
                self.assertEqual(soak.main(), 1)
                build.assert_not_called()
            result = json.loads(report.read_text())
            self.assertEqual(result["status"], "failed")
            self.assertIn("does not qualify", result["error"])

    def test_version_parser_rejects_unidentified_output(self):
        self.assertEqual(soak.version_from("Crystal 1.21.0 (2026-01-01)", "crystal"), "1.21.0")
        self.assertEqual(soak.version_from("ClickHouse local version 27.1.1.2331", "clickhouse"), "27.1.1.2331")
        with self.assertRaises(ValueError):
            soak.version_from("unknown", "crystal")


class EventTests(unittest.TestCase):
    def setUp(self):
        self.events = soak.Events(20)
        accept(self.events, event("start", elapsed=0, n=0), 0)

    def test_complete_protocol_and_individual_progress(self):
        self.assertFalse(accept(self.events, event(), 5))
        self.assertEqual(self.events.last_advance["http_queries"], 5)
        newer = event(elapsed=10, n=2)
        newer["cancellations"] = 1
        self.assertFalse(accept(self.events, newer, 10))
        self.assertEqual(self.events.last_advance["cancellations"], 5)
        self.assertTrue(accept(self.events, event("summary", 20, 3), 20))
        self.assertEqual(self.events.progress_events, 2)

    def test_no_start_duplicate_start_and_post_summary(self):
        with self.assertRaises(ValueError):
            accept(soak.Events(20), event())
        with self.assertRaises(ValueError):
            accept(self.events, event("start"))
        accept(self.events, event())
        accept(self.events, event("summary", 20, 2))
        with self.assertRaises(ValueError):
            accept(self.events, event("progress", 21, 3))

    def test_forged_or_regressing_counters_and_time(self):
        accept(self.events, event(elapsed=5, n=2))
        bad = [event(elapsed=4, n=3), event(elapsed=10, n=1)]
        mismatch = event(elapsed=10, n=3)
        mismatch["insert_rows"] += 1
        bad.append(mismatch)
        forged = event(elapsed=10, n=1000000)
        bad.append(forged)
        forged_cancel = event(elapsed=10, n=3)
        forged_cancel["cancellations"] = 2
        bad.append(forged_cancel)
        for value in (-1, 1.5, True, None):
            item = event(elapsed=10, n=3)
            item["http_queries"] = value
            bad.append(item)
        for item in bad:
            with self.subTest(item=item), self.assertRaises(ValueError):
                accept(self.events, item)

    def test_early_summary_missing_work_and_duration_mismatch(self):
        for item in (event("summary", 4), event("summary", 20, 0),
                     event("summary", 20, 1, duration=10)):
            with self.subTest(item=item), self.assertRaises(ValueError):
                accept(soak_started(), item)
        missing_cancel = event("summary", 20)
        missing_cancel["cancellations"] = 0
        with self.assertRaises(ValueError):
            accept(soak_started(), missing_cancel)
        with self.assertRaises(ValueError):
            accept(soak_started(), event("summary", 20))

    def test_latency_rejects_nan_missing_and_disordered(self):
        for stats in ({"p95": 4, "p99": 2, "max": 3},
                      {"p95": float("nan"), "p99": 2, "max": 2},
                      {"p95": 1, "p99": 2}):
            events = soak_started()
            accept(events, event())
            item = event("summary", 20)
            item["latency_ms"]["native"] = stats
            with self.subTest(stats=stats), self.assertRaises(ValueError):
                accept(events, item)
        item = event("summary", 20)
        del item["latency_ms"]["cancel"]
        events = soak_started()
        accept(events, event())
        with self.assertRaises(ValueError):
            accept(events, item)

    def test_watchdog_tracks_each_operation_and_cancel_has_longer_window(self):
        events = self.events
        events.last_advance = {key: 0 for key in soak.COUNTERS}
        events.last_advance["cancellations"] = -40
        for key in soak.COUNTERS[:-1]:
            events.last_advance[key] = 10
        soak.check_progress(events, 15, "test")
        with self.assertRaisesRegex(TimeoutError, "cancellations"):
            soak.check_progress(events, 21, "test")
        events.last_advance["cancellations"] = 20
        events.last_advance["http_queries"] = 0
        with self.assertRaisesRegex(TimeoutError, "http_queries"):
            soak.check_progress(events, 31, "test")


def soak_started():
    events = soak.Events(20)
    accept(events, event("start", elapsed=0, n=0), 0)
    return events


class MemoryTests(unittest.TestCase):
    def setUp(self):
        # 20s duration has a 5s warmup and 5s windows.
        self.samples = [{"elapsed_s": t, "mib": 10 if t < 15 else 12} for t in range(21)]

    def test_warmup_and_tail_drift_peak(self):
        result = soak.rss_gate(self.samples, 20, 128, 16)
        self.assertEqual(result["baseline_median_mib"], 10)
        self.assertEqual(result["tail_median_mib"], 12)
        self.assertEqual(result["drift_mib"], 2)
        self.assertEqual(result["peak_mib"], 12)

    def test_spike_drift_and_missing_samples_fail(self):
        spike = copy.deepcopy(self.samples)
        spike[0]["mib"] = 129
        for samples, peak, drift in ((spike, 128, 16), (self.samples, 128, 1),
                                     ([], 128, 16), (self.samples[:4], 128, 16)):
            with self.subTest(peak=peak, drift=drift), self.assertRaises(ValueError):
                soak.rss_gate(samples, 20, peak, drift)


class ReadbackTests(unittest.TestCase):
    class FakeServer:
        def __init__(self, output):
            self.output = output
        def client(self, sql):
            self.sql = sql
            return self.output

    def test_cli_checks_count_uniqueness_bounds_and_tags(self):
        server = self.FakeServer("256\t256\t0\t255\t0")
        self.assertEqual(soak.verify_rows(server, 256)["count"], 256)
        self.assertIn("uniqExact(id)", server.sql)
        self.assertIn("countIf", server.sql)
        for actual in ("256\t255\t0\t255\t0", "256\t256\t0\t255\t1",
                       "256\t256\t1\t256\t0", "255\t255\t0\t254\t0"):
            with self.subTest(actual=actual), self.assertRaises(ValueError):
                soak.verify_rows(self.FakeServer(actual), 256)


class RunnerTests(unittest.TestCase):
    def test_dead_client_fails_without_waiting_for_other_client(self):
        class Alive:
            def poll(self):
                return None
        class Server:
            proc = Alive()
            tcp = 1234
            version = "test"
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            probe = base / "probe"
            probe.write_text("#!/usr/bin/env python3\n"
                             "import json, sys, time\n"
                             "if sys.argv[2] == '1236': time.sleep(12)\n"
                             "print(json.dumps(" + repr(event("start", elapsed=0, n=0, duration=20)) + "), flush=True)\n"
                             "print('deliberate failure', file=sys.stderr)\n"
                             "sys.exit(3)\n")
            probe.chmod(0o755)
            entries = [(Server(), 1235, {}), (Server(), 1236, {})]
            start = time.monotonic()
            with patch.object(soak, "rss_mib", return_value=10):
                with self.assertRaisesRegex(RuntimeError, "deliberate failure"):
                    soak.run_clients(probe, entries, base, 20, 128, 16)
            self.assertLess(time.monotonic() - start, 5)
            self.assertTrue(all("rss_samples" in entry for _, _, entry in entries))

    def test_report_is_atomic_and_contains_failure(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "nested" / "report.json"
            soak.write_report(path, {"status": "failed", "error": "test"})
            self.assertEqual(json.loads(path.read_text())["error"], "test")
            self.assertEqual(list(path.parent.iterdir()), [path])


if __name__ == "__main__":
    unittest.main()
