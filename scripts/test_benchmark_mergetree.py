"""Check the public readRows reproduction and reporting contract."""
import argparse
import io
import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import benchmark_mergetree as bench
import build_mergetree_reference as build
import compact_nested_read_rows as probe
import compare_mergetree_allocators as allocators


class ReferenceTests(unittest.TestCase):
    def test_selected_revision_is_required_for_configuration(self):
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / "out"
            pin = "5990dbacadd0f1d4cfbc52e5301140dd274fb90a"
            with patch("subprocess.check_output", side_effect=[build.SOURCE_REVISION]), \
                    self.assertRaisesRegex(ValueError, pin):
                build.configure(Path(temp), out, "27.1")
            self.assertFalse(out.exists())
            with patch("subprocess.check_output", side_effect=[pin, ""]), patch("subprocess.run") as run, \
                    patch.object(Path, "read_text", return_value="#define USE_JEMALLOC 0\n"):
                build.configure(Path(temp), out, "27.1")
            self.assertTrue(out.is_dir())
            run.assert_called_once()
            self.assertIn("-DCOMPILER_CACHE=disabled", run.call_args.args[0])

    def test_jemalloc_requires_the_generated_clickhouse_setting(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            for requested, actual in ((True, 0), (True, 1), (False, 1), (False, 0)):
                with self.subTest(requested=requested, actual=actual):
                    out = base / f"{requested}-{actual}"

                    def configure(cmd, **kwargs):
                        self.assertIn("-DENABLE_JEMALLOC=" + ("ON" if requested else "OFF"), cmd)
                        config = out / "includes/configs/config.h"
                        config.parent.mkdir(parents=True)
                        config.write_text(f"#define USE_JEMALLOC {actual}\n")

                    with patch("subprocess.check_output", side_effect=[build.SOURCE_REVISION, ""]), \
                            patch("subprocess.run", side_effect=configure):
                        if requested == bool(actual):
                            build.configure(base, out, jemalloc=requested)
                        else:
                            with self.assertRaisesRegex(ValueError, "USE_JEMALLOC"):
                                build.configure(base, out, jemalloc=requested)

    def test_require_clean_pinned_tree_before_creating_build(self):
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / "out"
            for replies, msg in [(["other"], "revision"),
                                 ([build.SOURCE_REVISION, " M src/x.cpp"], "clean")]:
                with patch("subprocess.check_output", side_effect=replies), self.assertRaisesRegex(ValueError, msg):
                    build.configure(Path(temp), out)
                self.assertFalse(out.exists())

    def test_flags_removed_only_for_clickhouse(self):
        with patch.dict(os.environ, {"CFLAGS": "custom", "CC": "clang"}):
            env = build.build_environment()
            self.assertNotIn("CFLAGS", env)
            self.assertEqual(env["CC"], "clang")
            self.assertEqual(os.environ["CFLAGS"], "custom")

    @unittest.skipUnless(shutil.which("cmake") and shutil.which("ninja") and shutil.which("c++"),
                         "requires the reference build tools")
    def test_hook_registers_target_after_dbms(self):
        # Exercise CMake's actual deferred-execution rules without building ClickHouse.
        with tempfile.TemporaryDirectory() as temp:
            src = Path(temp)
            funcs = src / "src/Functions"
            funcs.mkdir(parents=True)
            for name in ("registerFunctions", "intDiv", "divideImpl", "plus"):
                (funcs / f"{name}.cpp").touch()
            (src / "CMakeLists.txt").write_text("cmake_minimum_required(VERSION 3.25)\n"
                                                "project(ClickHouse LANGUAGES CXX)\n"
                                                "add_library(dbms INTERFACE)\n")
            out = src / "out"
            subprocess.run(["cmake", "-S", src, "-B", out, "-G", "Ninja",
                            f"-DCMAKE_PROJECT_ClickHouse_INCLUDE={build.HARNESS / 'register.cmake'}"],
                           check=True, stdout=subprocess.DEVNULL)
            commands = subprocess.check_output(["ninja", "-C", out, "-t", "commands",
                                                "clickhouse-read-rows"], text=True)
            self.assertIn("read_rows.cpp", commands)
            self.assertIn("read_rows/clickhouse-read-rows", commands)
            self.assertNotIn("-DCLICKHOUSE_READ_ROWS_PROFILE", commands)

    def test_existing_build_is_protected(self):
        with tempfile.TemporaryDirectory() as temp, \
                patch("subprocess.check_output", side_effect=[build.SOURCE_REVISION, ""]), \
                self.assertRaises(FileExistsError):
            build.configure(Path(temp), Path(temp))


class CampaignTests(unittest.TestCase):
    def test_run_cli_passes_explicit_source_choice(self):
        argv = ["benchmark", "run", "--clickhouse", "generator", "--cpp", "reader", "--work", "work"]
        for extra, expected in (([], "26.12"), (["--clickhouse-source", "27.1"], "27.1")):
            with patch("sys.argv", argv + extra), patch.object(bench, "benchmark") as run:
                bench.main()
            self.assertEqual(run.call_args.args[0].clickhouse_source, expected)

    def test_campaign_forwards_pin_and_rejects_wrong_driver_revision(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            generator, cpp = base / "generator", base / "cpp"
            generator.write_bytes(b"generator")
            cpp.write_bytes(b"cpp")
            args = argparse.Namespace(work=base / "work", pairs=2, clickhouse=generator, cpp=cpp,
                                      profile_cpp=None, clickhouse_source="27.1")
            commands = []

            def run(cmd, **kwargs):
                commands.append(cmd)
                if cmd[:2] == ["crystal", "build"]:
                    Path(cmd[cmd.index("-o") + 1]).write_bytes(b"probe")
                elif "--output" in cmd:
                    self.assertEqual(cmd[cmd.index("--clickhouse-source") + 1], "27.1")
                    Path(cmd[cmd.index("--output") + 1]).write_text(json.dumps({
                        "clickhouse_source": "27.1", "source_revision": probe.SOURCE_REVISION,
                    }))

            with patch("subprocess.run", side_effect=run), patch("subprocess.check_output", return_value="version\n"), \
                    patch.object(bench.platform, "platform", return_value="test"), \
                    self.assertRaisesRegex(ValueError, "reader changed"):
                bench.benchmark(args)
            metadata = json.loads((args.work / "environment.json").read_text())
            self.assertEqual(metadata["clickhouse_source"], "27.1")
            self.assertEqual(metadata["source_revision"], "5990dbacadd0f1d4cfbc52e5301140dd274fb90a")

    def test_reject_ambiguous_profile_and_existing_output_before_build(self):
        with tempfile.TemporaryDirectory() as temp, patch("subprocess.run") as run:
            args = argparse.Namespace(work=Path(temp), pairs=2, clickhouse=Path(__file__),
                                      cpp=Path(__file__), profile_cpp=Path(__file__))
            with self.assertRaisesRegex(ValueError, "separate"):
                bench.benchmark(args)
            args.profile_cpp = None
            with self.assertRaises(FileExistsError):
                bench.benchmark(args)
            run.assert_not_called()

    def test_skip_only_the_allocator_replay(self):
        with tempfile.TemporaryDirectory() as temp:
            out = Path(temp) / "result.json"
            args = ["bench", "--crystal", __file__, "--cpp", __file__, "--fixtures", temp,
                    "--scratch", temp, "--pairs", "2", "--output", str(out)]
            for skip in (False, True):
                with patch("sys.argv", args + (["--skip-native-allocations"] if skip else [])), \
                        patch.object(probe, "layout_files", return_value=("part", "oracle", [])), \
                        patch.object(probe, "controls") as controls, patch("builtins.print"), \
                        patch.object(probe, "native", return_value=[{"ns": 1}]) as native, \
                        patch.object(probe, "crystal", return_value=[{"ns": 2}]):
                    probe.main()
                self.assertEqual(controls.call_count, 3)
                self.assertEqual(sum(c.kwargs.get("allocations", False) for c in native.call_args_list),
                                 0 if skip else 6)
                for layout in json.loads(out.read_text())["layouts"].values():
                    self.assertEqual("cpp_allocations" in layout["samples"], not skip)
                out.unlink()


class AllocatorTests(unittest.TestCase):
    def setUp(self):
        self.raw = bench.ROOT / "benchmarks/clickhouse_read_rows/allocator-pairs-linux-x86_64.jsonl"
        self.rows = [json.loads(line) for line in self.raw.read_text().splitlines()]

    def test_recompute_interleaved_check(self):
        guide = (bench.ROOT / "docs/mergetree-benchmark-linux.md").read_text()
        self.assertEqual(len(self.rows), 48)
        self.assertIn(probe.digest(self.raw), guide)
        self.assertIn(allocators.report(self.rows), guide)
        self.assertEqual([row["config"] for row in self.rows[:4]], ["musl", "jemalloc", "jemalloc", "musl"])

    def test_reject_unbalanced_or_invalid_readings(self):
        for rows in (self.rows[:-1], [self.rows[1], self.rows[0], *self.rows[2:]]):
            with self.assertRaises(ValueError):
                allocators.report(rows)
        for change in (dict(read_ns=[1] * 19), dict(read_ns=[0] * 20),
                       dict(minor_faults=-1), dict(major_faults=False)):
            with self.subTest(change=change), self.assertRaises(ValueError):
                allocators.report([{**self.rows[0], **change}, *self.rows[1:]])

    def test_reject_a_changed_or_duplicate_reader_before_running(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            campaign = root / "linux-26.12"
            campaign.mkdir()
            reader = root / "plain-26.12"
            reader.write_bytes(b"original")
            (campaign / "environment.json").write_text(json.dumps({
                "cpp_sha256": probe.digest(reader), "source_revision": probe.SOURCE_REVISION,
                "clickhouse_source": "26.12",
            }))
            with self.assertRaisesRegex(ValueError, "identical"):
                next(allocators.run(root, root))
            reader.write_bytes(b"different")
            with self.assertRaisesRegex(ValueError, "measured binary"):
                next(allocators.run(root, root))


class PublishedBenchmarkTests(unittest.TestCase):
    def test_recompute_linux_tables_for_each_pinned_source(self):
        guide = (bench.ROOT / "docs/mergetree-benchmark-linux.md").read_text()
        for version, revision in probe.SOURCE_REVISIONS.items():
            for allocator in ("jemalloc", "musl"):
                with self.subTest(version=version, allocator=allocator):
                    scans = bench.ROOT / "benchmarks/clickhouse_read_rows" / f"scans-linux-x86_64-{version}-{allocator}.csv"
                    section = guide.split(f"## ClickHouse {version} with {allocator}\n", 1)[1].split("\n## ", 1)[0]
                    self.assertIn(scans.name, section)
                    self.assertIn(probe.digest(scans), guide)
                    self.assertIn(revision, guide)
                    self.assertEqual(len(scans.read_text().splitlines()), 241)
                    with scans.open() as source:
                        expected = bench.report(source).replace("### ", f"### {version} {allocator} ")
                    self.assertIn(expected, section)

    def test_recompute_published_tables(self):
        scans = bench.ROOT / "benchmarks/clickhouse_read_rows/scans.csv"
        guide = (bench.ROOT / "docs/mergetree-benchmark.md").read_text()
        self.assertEqual(len(scans.read_text().splitlines()), 241)
        with scans.open() as source:
            self.assertIn(bench.report(source), guide)


class ReportTests(unittest.TestCase):
    def setUp(self):
        self.raw = io.StringIO()
        # Anticorrelated tails: p95(read + write) must be 30, not 40.
        for run in ("forward", "reverse"):
            for name in (list(bench.LAYOUTS) if run == "forward" else reversed(bench.LAYOUTS)):
                for pair in range(2):
                    for reader in bench.ORDERS[pair]:
                        scale = 2 if reader == "cpp" else 1
                        samples = [{"read_ms": r * scale, "write_ms": w * scale, "total_ms": .030 * scale}
                                   for r, w in [(.010, .020), (.020, .010)] * 10]
                        bench.write_process(self.raw, run, name, pair, reader, samples)
        self.data = bench.HEADER + self.raw.getvalue()

    def test_table_uses_raw_paired_samples(self):
        table = bench.report(io.StringIO(self.data))
        self.assertIn("| marks4 | Read | 30.0 / 40.0 | 15.0 / 20.0 | 2.00× | 2/2 |", table)
        self.assertEqual(table.count("| Sum | 60.0 / 60.0 | 30.0 / 30.0 |"), 6)

    def test_reject_missing_reordered_and_invalid_data(self):
        for data in (self.data.rsplit("\n", 2)[0], self.data.replace("crystal", "cpp", 1),
                     self.data.replace("10000", "-1", 1), self.data.replace("10000", "nan", 1),
                     self.data.replace("10000 ", "", 1), self.data.replace("reverse", "forward", 1)):
            with self.assertRaises(ValueError):
                bench.report(io.StringIO(data))


if __name__ == "__main__":
    unittest.main()
