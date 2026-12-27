"""Falsifiers for the generator, benchmark runner and archived S9 results."""
from copy import deepcopy
from dataclasses import asdict
import csv
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import mergetree_types as bench
import report_mergetree_types as report


def sample_run():
    case = bench.REGISTRY["uint64"]
    result = dict(key=case.key, sql_type=case.sql_type, definition=bench.fingerprint(asdict(case)),
                  bytes=32, files_sha256="1" * 64, oracle="2" * 64, controls=list(report.CONTROLS),
                  layout="wide", reader="wide_binary_bulk", order=["crystal", "native"],
                  crystal=[dict(open_ns=7, read_ns=r, write_ns=10-r, scan_ns=10, allocated_bytes=100,
                                gc_cycles=0) for r in (1, 9, 8, 8)],
                  native=[dict(prepare_ns=3, read_ns=4, write_ns=1) for _ in range(4)])
    return dict(format=1, host=dict(platform="linux-x86_64", cpu="cpu", os="os", python="3"),
                source="26.12", revision=bench.SOURCE_REVISIONS["26.12"],
                started="2026-12-27T01:00:00+00:00", finished="2026-12-27T01:01:00+00:00",
                benchmark_sha256="3" * 64, cpp_sha256="4" * 64, crystal_sha256="5" * 64,
                generator_sha256="6" * 64, generator="26.12.3.7", rows=4, granularity=2,
                samples=2, pairs=2, warmups=1, cases=[case.key], layouts=["wide"],
                failures=[], results=[result])


def four_runs():
    runs = []
    for host, source in report.CAMPAIGNS:
        run = sample_run()
        run["host"]["platform"] = host
        run["source"], run["revision"] = source, bench.SOURCE_REVISIONS[source]
        run["cpp_sha256"] = bench.fingerprint((host, source))
        runs.append(run)
    return runs


class GeneratorTests(unittest.TestCase):
    def test_parts_are_deliberate_and_selected_in_order(self):
        for layout in bench.LAYOUTS:
            query = bench.sql(bench.REGISTRY["datetime64_s3"], layout, 8192, 2048)
            self.assertIn("CODEC(LZ4)", query)
            self.assertIn("max_file_name_length=0", query)
            self.assertIn("CHECK TABLE fixture", query)
            self.assertIn("SELECT v FROM fixture ORDER BY pk", query)
            self.assertIn("min_rows_for_wide_part=" + ("0" if layout == "wide" else "8193"), query)
            self.assertIn("checksum_on_read=1", query)
        for args in ((0, 0), (5, 2), (1, 2), (-1, -1)):
            with self.assertRaises(ValueError):
                bench.check_counts(*args)
        for keys in ("uint64,uint64", "missing", "string,"):
            with self.assertRaises(ValueError):
                bench.selected(keys, bench.REGISTRY)

    def test_tampering_is_rejected_before_timing(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            root = base / "wide/uint64"
            part = root / "db/store/abc/abc123/all_1_1_0"
            part.mkdir(parents=True)
            oracle, stream = root / "oracle.rowbinary", part / "v.bin"
            oracle.write_bytes(b"o")
            stream.write_bytes(b"s")
            item = sample_run()["results"][0]
            item.update(part=str(part.relative_to(root)), files=bench.manifest(part),
                        oracle=bench.digest(oracle), bytes=1)
            self.assertEqual(bench.checked_inputs(base, item), (part, oracle))
            for path in (stream, oracle):
                original = path.read_bytes()
                path.write_bytes(b"x")
                with self.assertRaises(ValueError):
                    bench.checked_inputs(base, item)
                path.write_bytes(original)
            item["definition"] = "0" * 64
            with self.assertRaisesRegex(ValueError, "definition"):
                bench.checked_inputs(base, item)

    def test_failure_controls_reject_crashes_false_positives_and_partial_output(self):
        for exitcode, out, err in ((0, b"", b"checksum mismatch"), (-11, b"", b"checksum mismatch"),
                                   (1, b"READY\n{}", b"checksum mismatch"), (1, b"", b"missing type")):
            with patch("subprocess.run", return_value=subprocess.CompletedProcess([], exitcode, out, err)):
                with self.assertRaisesRegex(ValueError, "did not reject"):
                    bench.run_command(["reader"], reject="checksum mismatch")
        with patch("subprocess.run", return_value=subprocess.CompletedProcess([], 3, b"READY\n", b"Checksum mismatch")):
            bench.run_command(["reader"], reject="checksum mismatch")

    def test_executable_architecture_is_independent_of_the_python_host(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "binary"
            for host, data in (("macos-arm64", bytes.fromhex("cffaedfe0c000001")),
                               ("linux-x86_64", b"\x7fELF\x02\x01" + bytes(12) + b"\x3e\x00")):
                path.write_bytes(data)
                bench.check_binary(path, host)
                with self.assertRaises(ValueError):
                    bench.check_binary(path, next(h for h in bench.HOSTS.values() if h != host))
            path.write_bytes(bytes.fromhex("cffaedfe07000001"))
            with self.assertRaises(ValueError):
                bench.check_binary(path, "macos-arm64")


@unittest.skipUnless(all(os.environ.get(k) for k in ("S9_CLICKHOUSE", "S9_CPP", "S9_CRYSTAL", "S9_SOURCE")),
                     "set S9_CLICKHOUSE, S9_CPP, S9_CRYSTAL and S9_SOURCE to exercise both readers")
class NativeProbeTests(unittest.TestCase):
    def test_run_real_readers_and_reject_wrong_column_and_mark(self):
        exe, cpp, crystal = [Path(os.environ[k]).resolve(strict=True)
                             for k in ("S9_CLICKHOUSE", "S9_CPP", "S9_CRYSTAL")]
        host = bench.HOSTS[platform.system(), platform.machine()]
        command = [sys.executable, "-B", bench.__file__]
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            fixtures, work = base / "fixtures", base / "run"
            version = bench.run_command([exe, "local", "--query", "SELECT version()"]).strip()
            bench.run_command(command + ["prepare", "--clickhouse", exe, "--generator-version", version,
                                         "--fixtures", fixtures, "--cases", "uint64,string"])
            bench.run_command(command + ["run", "--cpp", cpp, "--crystal", crystal,
                                         "--source", os.environ["S9_SOURCE"], "--expect-host", host,
                                         "--fixtures", fixtures, "--work", work, "--samples", "2"])
            run = json.loads((work / "run.json").read_bytes())
            report.validate_run(run, full=False)
            self.assertEqual(len(run["results"]), 4)
            spec = json.loads((fixtures / "manifest.json").read_bytes())
            item = next(r for r in spec["fixtures"] if r["key"] == "string" and r["layout"] == "wide")
            part, oracle = bench.checked_inputs(fixtures, item)
            for sql_type, marks, cause in (("UInt64", "0,1,2,3", "type does not match"),
                                            ("String", "0,5", "outside the native part")):
                with self.subTest(sql_type=sql_type, marks=marks), tempfile.TemporaryDirectory(dir=base) as wd:
                    invocation = [cpp, "--schema", "matrix", "--type", sql_type, "--part", part,
                                  "--layout", "wide", "--marks", marks, "--mark-rows", "2048",
                                  "--workers", "1", "--oracle", oracle, "--work-dir", wd]
                    bench.run_command(invocation, stdin=b"scan\nquit\n", reject=cause)


class ReportTests(unittest.TestCase):
    def test_paired_sum_and_nearest_rank(self):
        run = sample_run()
        report.validate_run(run, full=False)
        metrics = report.describe(run, run["results"][0])
        self.assertEqual(report.quantiles(list(range(1, 21))), (10.5, 19))
        self.assertEqual(metrics["crystal_total_ns_p95"], 10)
        self.assertEqual(metrics["ch_over_cc_total"], .5)
        self.assertEqual(metrics["crystal_allocated_bytes_per_row_p50"], 25)
        self.assertEqual(metrics["native_read_ns_p50"], 4)
        with self.assertRaisesRegex(ValueError, "roster"):
            report.validate_run(run)

    def test_pair_medians_do_not_hide_order_reversals(self):
        run = sample_run()
        row = run["results"][0]
        for point in row["native"][:2]:
            point["read_ns"] = 30
        # The combined Crystal median wins, but the second process pair reverses.
        report.validate_run(run, full=False)
        result = report.describe(run, row)
        self.assertGreater(result["ch_over_cc_total"], 1)
        self.assertEqual(result["crystal_lower_total_pairs"], 1)
        self.assertEqual(result["pairs"], 2)

    def test_damaged_measurements_do_not_become_results(self):
        for changes in (dict(order=["crystal", "crystal"]), dict(native=[]), dict(crystal=[]),
                        dict(reader="compact_columnar"), dict(controls=report.CONTROLS[:-1]),
                        dict(sql_type="Int64"), dict(oracle=""), dict(bytes=0)):
            run = sample_run()
            run["results"][0].update(changes)
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                report.validate_run(run, full=False)
        for field, value in (("scan_ns", 9), ("read_ns", True), ("gc_cycles", -1), ("write_ns", 0)):
            run = sample_run()
            run["results"][0]["crystal"][0][field] = value
            with self.assertRaises(ValueError):
                report.validate_run(run, full=False)

    def test_secondary_reader_cannot_replace_or_change_the_primary_work(self):
        main = report.aligned(four_runs(), full=False)
        controls = four_runs()
        for run in controls:
            run["crystal_sha256"] = "b" * 64
            run["results"][0]["reader"] = "wide_numeric"
        with patch.object(report, "NUMERIC_KEYS", ["uint64"]):
            self.assertEqual(len(report.match_numeric(main, controls)), 4)
            for field, value in (("cpp_sha256", "a" * 64), ("crystal_sha256", "5" * 64),
                                 ("samples", 3), ("rows", 2)):
                bad = deepcopy(controls)
                for run in bad:
                    run[field] = value
                with self.subTest(field=field), self.assertRaises(ValueError):
                    report.match_numeric(main, bad)
            for field, value in (("reader", "wide_binary_bulk"), ("oracle", "a" * 64),
                                 ("files_sha256", "a" * 64), ("bytes", 40)):
                bad = deepcopy(controls)
                for run in bad:
                    run["results"][0][field] = value
                with self.subTest(field=field), self.assertRaises(ValueError):
                    report.match_numeric(main, bad)
        with self.assertRaisesRegex(ValueError, "numeric roster"):
            report.match_numeric(main, controls)

    def test_archived_observations_reproduce_the_published_tables(self):
        subprocess.run([sys.executable, "-B", report.__file__, "--check"], check=True, capture_output=True)
        with (report.ARCHIVE / "summary.csv").open(newline="") as stream:
            rows = list(csv.DictReader(stream))
        self.assertEqual(len(rows), len(report.CAMPAIGNS) * (2 * len(bench.REGISTRY) + len(report.NUMERIC_KEYS)))
        self.assertEqual(sum(r["reader"] == "wide_numeric" for r in rows), 4 * len(report.NUMERIC_KEYS))

    def test_publication_requires_matching_parts_versions_platforms_and_probes(self):
        runs = four_runs()
        self.assertEqual(len(report.aligned(runs, full=False)), 4)
        for mutation in (lambda r: r.pop(), lambda r: r.append(deepcopy(r[-1])),
                         lambda r: r[0].update(revision="bad"),
                         lambda r: r[0].update(crystal_sha256="a" * 64),
                         lambda r: r[0].update(benchmark_sha256="a" * 64),
                         lambda r: r[0].update(cpp_sha256=r[1]["cpp_sha256"]),
                         lambda r: r[0]["host"].update(platform="darwin-x86_64"),
                         lambda r: r[0]["results"].append(deepcopy(r[0]["results"][0])),
                         lambda r: r[0]["results"][0].update(files_sha256="a" * 64),
                         lambda r: r[0]["results"][0].update(oracle="a" * 64)):
            bad = deepcopy(runs)
            mutation(bad)
            with self.assertRaises(ValueError):
                report.aligned(bad, full=False)


if __name__ == "__main__":
    unittest.main()
