"""Focused contract tests for reusable-mapping probe output."""
import argparse
import json
import unittest
from pathlib import Path
from unittest.mock import patch

import compact_nested_read_rows as probe


class ReusedProbeTests(unittest.TestCase):
    def setUp(self):
        self.args = argparse.Namespace(crystal="probe", samples=20, profile=True, crystal_mode="reused")
        self.prep = dict.fromkeys(probe.REUSED_PROFILE_KEYS, 0)
        self.prep.update(mapping_calls=1, mapping_ns=10)
        self.scan = dict.fromkeys(probe.REUSED_PROFILE_KEYS, 0)
        self.scan.update(checksum_calls=4, lz4_calls=4, physical_calls=4, storage_calls=4,
                         direct_decode_calls=4, checksum_bytes=100, lz4_bytes=100)
        self.lines = [
            "release_build=true", "gc=default Boehm via GC.stats.total_bytes",
            "columnar_physical_mode=reused", "rows=8192", "positive_marks=4",
            "measured_samples=20 warmup_samples=6",
            "reader_open_scope=one_reader_per_process,columnar:true,descriptor_preparation_excluded",
            "mapping_scope=one_prepared_mapping_per_process,fresh_scan_per_sample",
            "transport_budget_operations=28", "preparation_ms=1.0", "preparation_gc_bytes=42",
            "first_scan_read_ms=2.0", "first_scan_read_gc_bytes=64", "preparation_profile=" + json.dumps(self.prep),
        ]
        self.lines.extend(["scan_profile=" + json.dumps(self.scan)] * probe.WARMUPS)
        for i in range(20):
            self.lines.extend([f"{i},reused,1,2,3,10,20,40,1", "profile=" + json.dumps(self.scan)])

    def parse(self):
        with patch.object(probe, "checked_run", return_value=self.lines), patch.object(Path, "stat") as stat:
            stat.return_value.st_size = 1
            return probe.crystal(self.args, "part", Path("oracle"), 4)

    def test_valid(self):
        samples = self.parse()
        self.assertEqual(len(samples), 20)
        self.assertEqual(samples.preparation["preparation_ms"], 1)

    def test_partial_profile_rejected(self):
        del self.prep["checksum_calls"]
        self.lines[12] = "preparation_profile=" + json.dumps(self.prep)
        with self.assertRaises(ValueError):
            self.parse()

    def test_remapping_warmup_rejected(self):
        self.lines[13] = "scan_profile=" + json.dumps(dict(self.scan, mapping_calls=1))
        with self.assertRaises(ValueError):
            self.parse()

    def test_remapping_measured_rejected(self):
        self.lines[-1] = "profile=" + json.dumps(dict(self.scan, mapping_calls=1))
        with self.assertRaises(ValueError):
            self.parse()

    def test_missing_warmup_decode_rejected(self):
        self.lines[13] = "scan_profile=" + json.dumps(dict(self.scan, lz4_calls=3))
        with self.assertRaises(ValueError):
            self.parse()

    def test_missing_preparation_rejected(self):
        self.lines.remove("preparation_ms=1.0")
        with self.assertRaises(ValueError):
            self.parse()

    def test_slab_requires_first_scan_allocation(self):
        self.args.crystal_mode = "reused-slab"
        self.args.require_first_scan_bytes = True
        self.lines = [line.replace("columnar_physical_mode=reused", "columnar_physical_mode=reused-slab")
                      .replace(",reused,", ",reused-slab,") for line in self.lines]
        self.assertEqual(self.parse().preparation["first_scan_read_gc_bytes"], 64)
        self.lines.remove("first_scan_read_gc_bytes=64")
        with self.assertRaises(ValueError):
            self.parse()

    def test_baseline_options_follow_reuse_flag(self):
        args = argparse.Namespace(baseline_crystal="base", baseline_profile_crystal="base-profile",
                                  baseline_reuse_mapping=False, baseline_slab=False, crystal_mode="reused")
        profiled = argparse.Namespace(crystal="candidate-profile", profile=True)
        for reuse, slab, mode in ((False, False, "immutable"), (True, False, "reused"),
                                 (True, True, "reused-slab")):
            args.baseline_reuse_mapping = reuse
            args.baseline_slab = slab
            plain, profile = probe.baseline_options(args, profiled)
            self.assertEqual((plain.crystal, profile.crystal), ("base", "base-profile"))
            self.assertEqual((plain.crystal_mode, profile.crystal_mode), (mode, mode))
            self.assertTrue(profile.profile)

    def test_baseline_slab_requires_candidate_slab(self):
        argv = ["probe", "--crystal", "crystal", "--cpp", "cpp", "--fixtures", "parts",
                "--scratch", "tmp", "--output", "unused", "--baseline-slab"]
        with patch("sys.argv", argv), self.assertRaisesRegex(ValueError, "requires a scoped candidate"):
            probe.main()

    def test_owned_samples_rejected_in_slab_comparison(self):
        self.args.crystal_mode = "reused-slab"
        self.lines[2] = "columnar_physical_mode=reused-slab"
        with self.assertRaisesRegex(ValueError, "invalid Crystal sample"):
            self.parse()

    def test_both_reused_profile_mapping_counts(self):
        elements = sum(i % 6 for i in range(8192))
        size = 8192 * 8 + elements * 9
        base = dict(lz4_calls=4, checksum_calls=4, lz4_bytes=size, lz4_ns=1, checksum_ns=1,
                    mapping_calls=0, mapping_ns=0, storage_calls=4, storage_ns=1,
                    offset_bytes=2 * 8192 * 8, null_bytes=elements, physical_bytes=size,
                    physical_calls=4, direct_decode_bytes=size, direct_decode_calls=4,
                    slice_copy_bytes=0, slice_copy_calls=0)
        native = dict(lz4_calls=4, checksum_calls=4, lz4_bytes=size, lz4_ns=1, checksum_ns=1,
                      payload_copy_bytes=elements * 9, array_offsets_calls=4,
                      tuple_validate_calls=4, nullable_validate_calls=8)
        def row(counters):
            return dict(read_ms=1, **{"profile_" + k: v for k, v in counters.items()})
        series = {"profile_crystal": [row(base)], "profile_baseline": [row(base)],
                  "profile_cpp": [row(native)]}
        probe.validate_profiles(series, "marks4", 4, reuse_mapping=True, baseline_reuse_mapping=True)
        with self.assertRaises(ValueError):
            probe.validate_profiles(series, "marks4", 4, reuse_mapping=True)
        series["profile_baseline"] = [row(dict(base, mapping_calls=1))]
        with self.assertRaises(ValueError):
            probe.validate_profiles(series, "marks4", 4, reuse_mapping=True, baseline_reuse_mapping=True)


if __name__ == "__main__":
    unittest.main()
