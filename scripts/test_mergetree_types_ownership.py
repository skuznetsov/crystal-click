"""Falsifiers for column ownership, GC boundaries and matched Wide scans."""
from collections import Counter
from copy import deepcopy
import gzip
from itertools import permutations
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import benchmark_wide_ownership as bench
import report_wide_ownership as report


class OwnershipTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pair = json.loads(gzip.decompress(report.ARCHIVE.read_bytes()))["runs"][0]
        history = json.loads(gzip.decompress(report.prior.ARCHIVE.read_bytes()))
        cls.original = next(pair["direct"]["results"][0] for pair in history["runs"]
                            if pair["direct"]["rows"] == bench.ROWS)
        cls.cell = cls.pair["direct"]["results"][0]

    def test_every_position_and_predecessor_pair_is_balanced(self):
        orders = [bench.order(i) for i in range(bench.ROUNDS)]
        for position in zip(*orders):
            self.assertCountEqual(position, bench.ARMS)
        pairs = Counter(pair for order in orders for pair in zip(order, order[1:]))
        self.assertEqual(pairs, Counter(permutations(bench.ARMS, 2)))

    def test_rejects_replacement_growth_aliases_and_stale_rows(self):
        witness = self.cell["rounds"][0]["cpp_reuse"]["reuse"]
        size = self.cell["bytes"]
        bench.check_reuse(witness, size)
        for key in ("identity_preserved", "data_preserved", "validated", "reused", "unique_before", "unique_after"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                bench.check_reuse(dict(witness, **{key: False}), size)
        for key in ("capacity_elements_after", "capacity_bytes_after", "allocated_bytes_after",
                    "logical_size_before", "logical_size_after", "row_count"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                bench.check_reuse(dict(witness, **{key: witness[key] + 1}), size)
        with self.assertRaisesRegex(ValueError, "capacity"):
            bench.check_reuse(witness, size * 2)

    def test_bad_sampling_heap_and_gc_are_not_results(self):
        source = self.cell["rounds"][0]
        for case in ("order", "missing", "heap", "default", "gc", "bytes", "time", "cpu", "writer", "fresh"):
            with self.subTest(case=case):
                group = deepcopy(source)
                scan = group["owned"]["samples"][0]
                if case == "order":
                    group["order"].reverse()
                elif case == "missing":
                    group["into_sink"]["samples"].pop()
                elif case == "heap":
                    group["owned_heap"]["initial_heap"] = bench.HEAP - 1
                elif case == "default":
                    group["owned"]["initial_heap"] = bench.HEAP
                elif case == "gc":
                    scan["gc_cycles"] = scan["iteration_gc"] + 1
                elif case == "bytes":
                    scan["allocated_bytes"] = scan["iteration_bytes"] + 1
                elif case == "time":
                    scan["iteration_ns"] = scan["scan_ns"]
                elif case == "cpu":
                    group["owned"]["cpu_ns"] = 0
                elif case == "writer":
                    group["cpp_reuse"]["samples"][0]["write_comparison"]["order"].reverse()
                else:
                    group["cpp"]["reuse"] = group["cpp_reuse"]["reuse"]
                with self.assertRaises(ValueError):
                    bench.check_group(group, 0, self.cell["bytes"])

    def test_controls_and_same_data_are_required(self):
        report.validate_cell(self.cell, self.original, self.pair["http"])
        for change in (dict(controls=bench.CONTROLS[:-1]), dict(oracle="0" * 64),
                       dict(rounds=self.cell["rounds"][:-1]), dict(files_sha256="f" * 64)):
            with self.assertRaises(ValueError):
                report.validate_cell(dict(self.cell, **change), self.original, self.pair["http"])
        server = deepcopy(self.pair["http"])
        server["results"][self.cell["key"]]["oracle_sha256"] = "0" * 64
        with self.assertRaisesRegex(ValueError, "HTTP input"):
            report.validate_cell(self.cell, self.original, server)

    def test_combined_quantiles_are_formed_after_adding_each_writer(self):
        samples = [dict(read_ns=x, write_comparison=dict(bulk_ns=10-x)) for x in (1, 9, 8, 8)]
        group = {"cpp_reuse": dict(samples=samples)}
        self.assertEqual(report.sample_values(group, "cpp_reuse", "bulk_scan_ns"), [10] * 4)

    def test_replay_both_hosts_and_all_series(self):
        subprocess.run([sys.executable, "-B", report.__file__, "--check", "--hosts", *report.HOSTS],
                       check=True, capture_output=True)


@unittest.skipUnless(all(os.environ.get(k) for k in ("S9_CLICKHOUSE", "S9_CPP", "S9_SOURCE")),
                     "set S9_CLICKHOUSE, S9_CPP and S9_SOURCE to test the C++ ownership contract")
class NativeOwnershipTests(unittest.TestCase):
    def test_repeated_scans_and_rejected_modes(self):
        matrix = bench.matrix
        exe = Path(os.environ["S9_CLICKHOUSE"]).resolve(strict=True)
        cpp = Path(os.environ["S9_CPP"]).resolve(strict=True)
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            root = base / "wide/uint64"
            meta = matrix.prepare_one(exe, root, matrix.REGISTRY["uint64"], "wide", bench.ROWS, bench.ROWS)
            part, oracle = matrix.checked_inputs(base, meta)
            for reuse in (False, True):
                with tempfile.TemporaryDirectory(dir=base) as wd:
                    cmd = [cpp, "--schema", "matrix", "--type", "UInt64", "--part", part, "--layout", "wide",
                           "--marks", "0", "--mark-rows", str(bench.ROWS), "--workers", "1", "--oracle", oracle,
                           "--work-dir", wd, "--matrix-write-compare", "1"]
                    if reuse:
                        cmd += ["--matrix-reuse-column", "1"]
                    ready, *rows = matrix.run_command(cmd, stdin=b"scan\n" * 7 + b"quit\n").splitlines()
                    self.assertEqual((ready, len(rows)), ("READY", 7))
                    for i, line in enumerate(rows):
                        row = json.loads(line)
                        matrix.check_native_revision(row, os.environ["S9_SOURCE"])
                        bench.wide.check_writer(row, i)
                        self.assertEqual("matrix_reuse" in row, reuse)
                        if reuse:
                            bench.check_reuse(row["matrix_reuse"], meta["bytes"])
                    self.assertEqual((Path(wd) / "rowbinary.bin").read_bytes(), oracle.read_bytes())
            for option, value, error in (
                ("--matrix-write-compare", None, "requires --matrix-write-compare"),
                ("--layout", "compact", "requires --layout wide"),
                ("--marks", "0,1", "exactly one selected full mark"),
                ("--mark-rows", "32768", "uniform --mark-rows"),
                ("--type", "Date", "requires a plain"),
                ("--workers", "4", "requires --workers 1"),
            ):
                with self.subTest(option=option), tempfile.TemporaryDirectory(dir=base) as wd:
                    bad = cmd.copy()
                    bad[bad.index("--work-dir") + 1] = wd
                    index = bad.index(option)
                    bad[index:index + 2] = [option, value] if value else []
                    matrix.run_command(bad, stdin=b"scan\nquit\n", reject=error)
