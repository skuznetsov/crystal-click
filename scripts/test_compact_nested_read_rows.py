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
            "first_scan_read_ms=2.0", "preparation_profile=" + json.dumps(self.prep),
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


if __name__ == "__main__":
    unittest.main()
