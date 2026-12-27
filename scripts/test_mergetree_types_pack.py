"""Challenge pack replay, stream identity, reader comparisons, and write summaries."""

from copy import deepcopy
import csv
import gzip
import io
import json
import os
from pathlib import Path
import shutil
from statistics import median
import struct
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import report_wide_pack as report
import report_wide_scale as scale


def worker(duration, count=1):
    return [dict(start_ns=1, end_ns=duration, verified=True, p50_ns=50, p95_ns=100,
                 read_sum_ns=duration // 2) for _ in range(count)]


def part(case, layout):
    return dict(key_bytes=100, value_bytes=100 if layout == "legacy" else 80,
                part_bytes=1000 + len(layout), blocks=1, key_blocks=1,
                key_sha256="a" * 64, value_sha256=("b" if case == "periodic" else "c") * 64)


def writer_groups():
    groups = []
    for spec in report.bench.write_schedule():
        group = dict(spec)
        for layout, base in (("legacy", 300), ("packed", 100), ("native", 200)):
            value = base + spec["round"]
            group[layout] = [value] * report.bench.WRITES
        groups.append(group)
    return groups


def synthetic_run(host, *, started="2026-01-01T00:00:00+00:00", finished="2026-01-01T01:00:00+00:00"):
    pairs = []
    for spec in report.bench.schedule(host):
        pair = dict(spec)
        duration = {"legacy": 2_000_000_000, "packed": 1_000_000_000,
                    "native": 4_000_000_000}[spec["layout"]]
        for arm, divisor in (("sdk", 1), ("cpp", 2)):
            end = duration * divisor
            pair[arm] = dict(workers=worker(end, spec["count"]), writes=[[1, 2, 3]], consumed=None)
        pairs.append(pair)
    return dict(
        format=1, host=host, machine={"platform": host, "cpu": "cpu", "os": "os", "python": "3"},
        affinity={"readers": "0", "writer": "1"}, started=started, finished=finished,
        measurement="d" * 64, sdk="e" * 64, baseline="f" * 64, revision="27.1",
        harness="1" * 64, writer_harness="2" * 64,
        binaries={"sdk": "3" * 64, "cpp": "4" * 64, "writer": "5" * 64,
                  "legacy": "6" * 64, "packed": "7" * 64, "native": "8" * 64},
        inputs={case: ("9" if case == "periodic" else "a") * 64 for case in report.bench.CASES},
        parts={case: {layout: part(case, layout) for layout in report.bench.LAYOUTS}
               for case in report.bench.CASES},
        write_groups=writer_groups(), pairs=pairs,
    )


def campaign():
    return {name: {"format": 1, "hosts": {
        host: synthetic_run(host,
                            started=("2026-01-01T00:00:00+00:00" if name == "results"
                                     else "2026-01-02T00:00:00+00:00"),
                            finished=("2026-01-01T01:00:00+00:00" if name == "results"
                                      else "2026-01-02T01:00:00+00:00"))
        for host in report.bench.HOSTS}} for name in ("results", "repeat")}


class WidePackReportTests(unittest.TestCase):
    def test_replay_rejects_lost_checks_and_inconsistent_reader_lifetimes(self):
        run = json.loads(gzip.decompress(report.ARCHIVE.read_bytes()))["results"]["hosts"]["linux-arm64"]
        report.bench.validate(run)
        for field, delta, reason in (("verified", -1, "verification count"),
                                     ("mark_hits", 1, "reader changed lifetime"),
                                     ("blocks", -1, "wrong block count")):
            with self.subTest(field=field):
                changed = deepcopy(run)
                changed["pairs"][0]["cpp"]["workers"][0][field] += delta
                with self.assertRaisesRegex(ValueError, reason):
                    report.bench.validate(changed)

    def test_replay_rejects_missing_publications_and_changed_controls(self):
        run = json.loads(gzip.decompress(report.ARCHIVE.read_bytes()))["repeat"]["hosts"]["macos-arm64"]
        changed = deepcopy(run)
        changed["pairs"][0]["sdk"]["writes"] = changed["pairs"][0]["sdk"]["writes"][:1]
        with self.assertRaisesRegex(ValueError, "no publication"):
            report.bench.validate(changed)

        changed = deepcopy(run)
        changed["parts"]["entropy"]["packed"]["value_sha256"] = "0" * 64
        with self.assertRaisesRegex(ValueError, "high-entropy control"):
            report.bench.validate(changed)

        changed = deepcopy(run)
        changed["parts"]["periodic"]["native"]["key_blocks"] = 1
        with self.assertRaisesRegex(ValueError, "eight native blocks"):
            report.bench.validate(changed)

    def test_reader_rows_compare_each_layout_to_legacy_at_matching_round(self):
        data = campaign()["results"]
        rows = report.summary(data)
        expected = len(report.bench.CASES) * len(report.bench.LAYOUTS) \
            * sum(len(report.bench.COUNTS[host]) for host in report.bench.HOSTS)
        self.assertEqual(len(rows), expected)
        packed = next(row for row in rows if row["case"] == "periodic" and row["layout"] == "packed"
                      and row["workers"] == 1)
        self.assertAlmostEqual(packed["sdk_vs_legacy_speedup_median"], 2)
        self.assertAlmostEqual(packed["cpp_vs_legacy_speedup_median"], 2)
        self.assertAlmostEqual(packed["sdk_vs_cpp_native_ratio_median"], 8)
        self.assertEqual(packed["sdk_vs_cpp_native_wins"], report.bench.ROUNDS)
        native = next(row for row in rows if row["case"] == "periodic" and row["layout"] == "native"
                      and row["workers"] == 1)
        self.assertAlmostEqual(native["sdk_vs_legacy_speedup_median"], 0.5)
        self.assertEqual(tuple(report.csv_text(rows, report.READ_CSV_FIELDS).splitlines()[0].split(",")),
                         report.READ_CSV_FIELDS)

    def test_writer_p95_paired_speedups_wins_and_sizes(self):
        data = campaign()
        rows = report.write_summary(data["results"], data["repeat"])
        row = next(item for item in rows if item["host"] == report.bench.HOSTS[0]
                   and item["case"] == "periodic")
        self.assertEqual(row["rounds"], 2 * report.bench.ROUNDS)
        self.assertEqual(row["legacy_write_p50_ns"], 302.5)
        self.assertEqual(row["legacy_write_p95_ns"], 305)
        self.assertEqual(row["packed_write_p95_ns"], 105)
        self.assertEqual(row["packed_vs_legacy_wins"], 2 * report.bench.ROUNDS)
        self.assertEqual(row["packed_vs_native_wins"], 2 * report.bench.ROUNDS)
        expected = median([(300 + n) / (100 + n) for n in range(report.bench.ROUNDS)])
        self.assertAlmostEqual(row["packed_vs_legacy_speedup_median"], expected)
        self.assertEqual(row["packed_value_bytes"], 80)
        self.assertEqual(row["legacy_part_bytes"], 1000 + len("legacy"))
        rendered = report.csv_text(rows, report.WRITE_CSV_FIELDS)
        self.assertEqual(tuple(next(csv.reader(io.StringIO(rendered)))), report.WRITE_CSV_FIELDS)

    def test_archive_replay_checks_cross_host_streams_and_native_metadata_warning(self):
        data = campaign()
        host = report.bench.HOSTS[1]
        for batch in data.values():
            current = batch["hosts"][host]["parts"]["periodic"]["native"]
            current["key_sha256"] = "d" * 64
            current["value_sha256"] = "e" * 64
            current["part_bytes"] += 1
        with patch.object(report.bench, "validate"):
            warnings = report.validate_campaign(data, False)
        self.assertTrue(any("native stream digest differs" in warning for warning in warnings))
        self.assertTrue(any("native part metadata size differs" in warning for warning in warnings))

        changed = deepcopy(data)
        changed["results"]["hosts"][host]["parts"]["periodic"]["native"]["value_bytes"] += 1
        with patch.object(report.bench, "validate"), self.assertRaisesRegex(ValueError, "native stream sizes"):
            report.validate_campaign(changed, False)

        changed = deepcopy(data)
        changed["repeat"]["hosts"][host]["parts"]["periodic"]["native"]["value_sha256"] = "f" * 64
        with patch.object(report.bench, "validate"), self.assertRaisesRegex(ValueError, "between repeats"):
            report.validate_campaign(changed, False)

    def test_non_native_digest_and_source_pin_mismatch_are_rejected(self):
        data = campaign()
        host = report.bench.HOSTS[-1]
        data["repeat"]["hosts"][host]["parts"]["entropy"]["packed"]["value_sha256"] = "f" * 64
        with patch.object(report.bench, "validate"), self.assertRaisesRegex(ValueError, "between repeats"):
            report.validate_campaign(data, False)

        data = {"format": 1, "hosts": {h: synthetic_run(h) for h in report.bench.HOSTS}}
        data["hosts"][report.bench.HOSTS[-1]]["sdk"] = "0" * 64
        with patch.object(report.bench, "validate"), self.assertRaisesRegex(ValueError, "differ across hosts"):
            report.validate(data)

    def test_a_well_formed_digest_cannot_substitute_for_the_changed_oracle(self):
        import hashlib
        with tempfile.TemporaryDirectory() as folder:
            raw = bytearray(report.bench.oracle_files(Path(folder))["entropy"].read_bytes())
        raw[-8] ^= 1
        generation = dict(version=1, part="b" * 64, oracle=hashlib.sha256(raw).hexdigest())
        pair = dict(case="entropy", sdk=dict(consumed=generation), cpp=dict(consumed=dict(generation)))
        batch = {"results": {"hosts": {"test": {"pairs": [pair]}}}}
        report.check_publications(batch)
        pair["cpp"]["consumed"]["oracle"] = report.bench.INPUTS["entropy"]
        with self.assertRaisesRegex(ValueError, "wrong generation"):
            report.check_publications(batch)

    def test_sample_replay_detects_misordered_raw_scans(self):
        b = report.bench
        spec = dict(case="periodic", layout="legacy", mode="writing", round=0, count=1, order=["sdk"])
        samples = [1, 2] * (b.SCANS // 2)
        raw_worker = dict(start_ns=1, end_ns=10_000, verified=b.SCANS, reads=samples)
        expected = b.summarize(deepcopy(raw_worker))
        data = {"hosts": {"example": {"pairs": [{"sdk": {"workers": [expected]}}]}}}
        with tempfile.TemporaryDirectory() as temp, patch.object(b, "schedule", return_value=[spec]):
            path = Path(temp) / "pack-example.samples.gz"
            for reverse in (False, True):
                with gzip.open(path, "wt") as stream:
                    stream.write(json.dumps([spec, "sdk", [raw_worker]]) + "\n")
                if reverse:
                    with self.assertRaisesRegex(ValueError, "raw observations"):
                        report.check_samples(data, Path(temp))
                else:
                    self.assertEqual(report.check_samples(data, Path(temp)), b.SCANS)
                samples.reverse()


@unittest.skipUnless(os.environ.get("S9_CLICKHOUSE") and shutil.which("crystal"),
                     "set S9_CLICKHOUSE and install Crystal for the multi-mark attach test")
class NativePackedPartTests(unittest.TestCase):
    def test_attach_both_pair_writers_with_a_short_final_mark(self):
        clickhouse = Path(os.environ["S9_CLICKHOUSE"]).resolve(strict=True)
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            probe = root / "generate.cr"
            probe.write_text("""\
require "crystal-click"
keys = Slice(UInt64).new(65_555) { |i| i.to_u64 }
values = Slice(UInt64).new(keys.size) { |i| (i % 251).to_u64 }
CrystalClick::WidePartWriter.write_uint64_typed_pair("typed", "pk", keys, "v", values)
CrystalClick::WidePartWriter.write_uint64_pair("plain", "pk", keys, "v", values)
""")
            stdlib = subprocess.check_output(["crystal", "env", "CRYSTAL_PATH"], text=True).strip()
            env = dict(os.environ, CRYSTAL_PATH=str(report.ROOT / "src") + os.pathsep + stdlib)
            subprocess.run(["crystal", "run", probe], cwd=root, env=env, check=True)
            expected = b"".join(struct.pack("<QQ", i, i % 251) for i in range(65_555))
            for name in ("typed", "plain"):
                with self.subTest(writer=name):
                    store = root / (name + "-store")

                    def query(sql):
                        return subprocess.check_output([clickhouse, "local", "--path", store, "--query", sql])

                    query("""CREATE TABLE default.p (pk UInt64, v UInt64) ENGINE=MergeTree ORDER BY pk
                        SETTINGS index_granularity=8192, index_granularity_bytes=1073741824,
                        min_rows_for_wide_part=0, min_bytes_for_wide_part=0, max_file_name_length=0,
                        replace_long_file_name_to_hash=1, compress_marks=0, compress_primary_key=0,
                        write_final_mark=1""")
                    table = Path(query("SELECT data_paths[1] FROM system.tables WHERE database='default' "
                                       "AND name='p' FORMAT TSVRaw").decode().strip()).resolve(strict=True)
                    self.assertTrue(table.is_relative_to(store))
                    part = root / name
                    self.assertLess((part / report.bench.VALUE).stat().st_size, 128 * 1024)
                    shutil.copytree(part, table / "detached" / "all_1_1_0")
                    query("ALTER TABLE default.p ATTACH PART 'all_1_1_0'")
                    self.assertEqual(query("SELECT pk,v FROM default.p ORDER BY pk FORMAT RowBinary"), expected)
                    self.assertEqual(query("SELECT pk,v FROM default.p WHERE pk >= 8191 AND pk < 16385 "
                                           "ORDER BY pk FORMAT RowBinary"), expected[8191 * 16:16385 * 16])
                    self.assertEqual(query("CHECK TABLE default.p FORMAT TSVRaw").strip(), b"all_1_1_0\t1")


if __name__ == "__main__":
    unittest.main()
