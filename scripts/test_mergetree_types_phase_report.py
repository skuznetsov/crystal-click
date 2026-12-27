"""Replay and challenge the single-mark phase report and profiling boundary."""
from copy import deepcopy
import gzip
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import report_wide_phases as report
import wide_phase_allocations as allocations
import wide_phase_build as build
import wide_phase_compression as compression


class PhaseReportTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.archive = json.loads(gzip.decompress(report.ARCHIVE.read_bytes()))

    def test_archive_replays_and_means_reconcile(self):
        report.validate(self.archive)
        rows = [report.summary(pair["direct"]) for pair in self.archive["runs"]]
        self.assertEqual(report.CSV.read_text(), report.csv_text(rows))
        self.assertEqual(report.DOC.read_text().partition(report.prior.MARKER)[2], report.render(rows))
        for row in rows:
            deltas = report.attribution(row)
            gap = deltas.pop("gap")
            self.assertAlmostEqual(sum(deltas.values()), gap, delta=0.1)
            self.assertNotIn("lean_reuse_alloc_p50_ns", row)
            self.assertGreater(row["profile_reuse_alloc_p50_ns"], 0)
            self.assertGreater(row["plain_reuse_with_setup_p50_ns"], row["plain_reuse_p50_ns"])

    def test_reject_missing_or_unmatched_controls(self):
        with self.assertRaisesRegex(ValueError, "incomplete"):
            report.validate(dict(self.archive, runs=self.archive["runs"][:-1]))
        pair = self.archive["runs"][0]
        for target, key in (("direct", "fixtures_sha256"), ("http", "server_sha256")):
            changed = {**pair, target: {**pair[target], key: "0" * 64}}
            with self.subTest(key=key), self.assertRaises(ValueError):
                report.validate(dict(self.archive, runs=[changed, *self.archive["runs"][1:]]))

    def test_reject_profile_fields_beyond_wide_phases(self):
        run = self.archive["runs"][0]["direct"]
        group = deepcopy(run["results"][0]["rounds"][0])
        group["profile_reuse"]["samples"][-1]["extra_profile"] = {}
        with self.assertRaisesRegex(ValueError, "changed fields beyond wide_phases"):
            report.bench.check_group(group, 0, run["source"], 524288)

    def test_lean_allocator_hooks_and_lost_counters_are_detected(self):
        run = self.archive["runs"][0]["direct"]
        group = run["results"][0]["rounds"][0]
        for arm, field in (("lean_reuse", "alloc"), ("profile_fresh", "new_alloc")):
            row = deepcopy(group[arm]["samples"][0])
            row["wide_phases"][field] = dict(ns=0, calls=int(arm == "lean_reuse"), bytes=0)
            with self.subTest(arm=arm), self.assertRaises(ValueError):
                report.bench.check_native_row(row, run["source"], arm, report.bench.WARMUPS, 524288)
        corrupted = dict(group["crystal_profile"]["samples"][0], checksum_calls=0, lz4_calls=0)
        with self.assertRaises(ValueError):
            report.bench.check_crystal_sample(corrupted, True)

    def test_does_not_add_marginal_medians(self):
        row = {}
        report.times(row, "a", [1, 100, 1])
        report.times(row, "b", [1, 1, 100])
        report.times(row, "both", [2, 101, 101])
        self.assertNotEqual(row["a_p50_ns"] + row["b_p50_ns"], row["both_p50_ns"])
        self.assertEqual(row["a_mean_ns"] + row["b_mean_ns"], row["both_mean_ns"])
        with self.assertRaises(ValueError):
            report.split(dict(read_ns=1, wide_phases={"estimate": {"ns": 2}}))


class ProbeBuildTests(unittest.TestCase):
    def test_generators_fail_closed(self):
        for generator in (allocations, compression):
            for path in (*generator.PATHS, "unknown.cpp"):
                with self.subTest(path=path), self.assertRaises(ValueError):
                    generator.instrument(path, "#include <dummy.h>\n")
        with self.assertRaises(ValueError):
            build.new_source("")
        with self.assertRaises(ValueError):
            build.reader_source("void f()\n{\n}\n" * 2, {"f": "Reader"})
        with self.assertRaises(ValueError):
            build.lean_objects(["read_rows.cpp.o"])
        with self.assertRaises(ValueError):
            build.link_command(["clang++ -o other"], Path("out"), [])

    def test_hooks_wrap_read_only(self):
        text = build.harness_source()
        self.assertEqual(text.count("WidePhases::Scope scope"), 1)
        self.assertLess(text.index("WidePhases::Scope scope"), text.index("scope.stop()"))
        self.assertLess(text.index("scope.stop()"), text.index("compareMatrixWrites(", text.index("scope.stop()")))
        crystal = build.crystal_source()
        self.assertIn("measure_phase(worker) { reader.read_numeric_mark_range_into", crystal)
        self.assertIn('raise ArgumentError.new("RowBinary differs")', crystal)

    @unittest.skipUnless(shutil.which("c++"), "C++ compiler unavailable")
    def test_cpp_nested_exclusive_time_and_scope(self):
        # A long child distinguishes exclusive time from an inclusive double count.
        # Use the enclosing clock as the bound, avoiding a timing threshold.
        with tempfile.TemporaryDirectory() as directory:
            exe = Path(directory) / "test"
            source = r'''
#include <WidePhases.h>
#include <iostream>
#include <thread>
using namespace WidePhases;
int main() {
    Counters counts;
    Timer inactive(Op::Copy, 8);
    const auto start = Clock::now();
    {
        Scope scope(counts);
        Timer parent(Op::Reader);
        {
            Timer child(Op::Pread, 64);
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
            child.finish(42);
            child.finish(2);
        }
        add(Op::Direct, 8);
        parent.finish();
        scope.stop();
        add(Op::Copy, 8);
    }
    const auto elapsed = std::chrono::duration_cast<std::chrono::nanoseconds>(Clock::now() - start).count();
    std::cout << "{\"elapsed\":" << elapsed;
    counts.write(std::cout);
    std::cout << '}';
}
'''
            subprocess.run(["c++", "-std=c++20", "-pthread", "-I", build.HARNESS, "-x", "c++", "-", "-o", exe],
                           input=source, text=True, check=True)
            result = json.loads(subprocess.check_output([exe]))
            stats = result["wide_phases"]
            self.assertEqual(set(stats), set(report.bench.PHASE_KEYS))
            self.assertEqual(stats["copy"]["calls"], 0)
            self.assertEqual(stats["direct"], dict(ns=0, calls=1, bytes=8))
            self.assertEqual(stats["pread"]["calls"], 1)
            self.assertEqual(stats["pread"]["bytes"], 42)
            self.assertGreater(stats["pread"]["ns"], 0)
            self.assertLessEqual(sum(s["ns"] for s in stats.values()), result["elapsed"])


if __name__ == "__main__":
    unittest.main()
