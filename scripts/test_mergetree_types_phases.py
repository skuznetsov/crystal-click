"""Falsifiers for the matched Wide phase and ownership runner."""

from collections import Counter
from copy import deepcopy
import gzip
from itertools import permutations
import json
from pathlib import Path
import tempfile
import unittest

import benchmark_wide_phases as bench
import benchmark_wide_rowbinary as wide
import mergetree_types as matrix
from compact_nested_read_rows import SOURCE_VERSIONS
import report_wide_ownership as ownership_report


def phase_object():
    result = {key: {"ns": 0, "calls": 0, "bytes": 0} for key in bench.PHASE_KEYS}
    result["checksum"] = {"ns": 2, "calls": bench.FRAME_COUNT, "bytes": bench.CHECKSUM_BYTES}
    result["lz4"] = {"ns": 3, "calls": bench.FRAME_COUNT, "bytes": bench.ROWS * 8}
    result["direct"] = {"ns": 0, "calls": 7, "bytes": bench.ROWS * 7}
    result["copy"] = {"ns": 4, "calls": 1, "bytes": bench.ROWS}
    result["reader"] = {"ns": 1, "calls": 1, "bytes": 0}
    result["prefix"] = {"ns": 1, "calls": 8, "bytes": 0}
    result["pread"] = {"ns": 1, "calls": 2, "bytes": 10362}
    for key in ("stream", "init", "data", "estimate", "pipeline"):
        result[key] = {"ns": 1, "calls": 1, "bytes": 0}
    for key in ("alloc", "free", "new_alloc", "new_free"):
        result[key] = {"ns": 1, "calls": 1, "bytes": 1024 if key in ("alloc", "new_alloc") else 0}
    return result


def native_row(source, *, arm=None, index=0):
    row = {
        "source_revision": matrix.SOURCE_REVISIONS[source],
        "version": SOURCE_VERSIONS[source],
        "worker_marks": [[0]],
        "effective_workers": 1,
        "rows": bench.ROWS,
        "rowbinary_bytes": bench.ROWS * 8,
        "checksum_on_read_policy": "enabled",
        "prepare_ns": 20,
        "read_ns": 100,
        "write_ns": 12,
        "write_comparison": {
            "server_ns": 13,
            "per_value_ns": 12,
            "bulk_ns": 11,
            "order": list(wide.WRITERS[index % len(wide.WRITERS)]),
        },
    }
    if arm is not None:
        row["wide_phases"] = phase_object()
    return row


class WilliamsTests(unittest.TestCase):
    def test_positions_and_ordered_neighbors_are_balanced(self):
        bench.check_williams_design()
        orders = [bench.order(index) for index in range(bench.ROUNDS)]
        self.assertTrue(all(Counter(position) == Counter({arm: 2 for arm in bench.ARMS})
                            for position in zip(*orders)))
        neighbors = Counter(pair for row in orders for pair in zip(row, row[1:]))
        self.assertEqual(neighbors, Counter({pair: 2 for pair in permutations(bench.ARMS, 2)}))

    def test_compressed_stream_frame_inventory_is_checked(self):
        block = b"\0" * 16 + b"\x82" + (9).to_bytes(4, "little") + (65536).to_bytes(4, "little")
        with tempfile.TemporaryDirectory() as directory:
            stream = Path(directory) / "v.bin"
            stream.write_bytes(block * bench.FRAME_COUNT)
            self.assertEqual(bench.frame_count(stream), bench.FRAME_COUNT)
            stream.write_bytes(block[:-1])
            with self.assertRaises(ValueError):
                bench.frame_count(stream)


class ProfileTests(unittest.TestCase):
    def test_cpp_phase_profile_covers_input_and_output_with_exclusive_time(self):
        bench.check_phase_object(phase_object(), 100, bench.ROWS * 8)

    def test_cpp_phase_profile_rejects_coverage_shape_and_nesting_errors(self):
        mutations = (
            lambda value: value.pop("lz4"),
            lambda value: value["checksum"].update(bytes=value["checksum"]["bytes"] - 1),
            lambda value: value["lz4"].update(bytes=value["lz4"]["bytes"] - 1),
            lambda value: value["copy"].update(bytes=value["copy"]["bytes"] - 1),
            lambda value: value["direct"].update(ns=1),
            lambda value: value["reader"].update(bytes=1),
            lambda value: value["reader"].update(calls=0),
            lambda value: value["lz4"].update(ns=101),
            lambda value: value["lz4"].update(calls=True),
        )
        for mutate in mutations:
            with self.subTest(mutate=mutate):
                bad = deepcopy(phase_object())
                mutate(bad)
                with self.assertRaises(ValueError):
                    bench.check_phase_object(bad, 100, bench.ROWS * 8)

    def test_native_revision_and_writer_rotation_are_required(self):
        source = next(iter(matrix.SOURCE_REVISIONS))
        arm = next(name for name in bench.CPP_ARMS if name.startswith("plain_") and "fresh" in name)
        row = native_row(source)
        bench.check_native_row(row, source, arm, 0, bench.ROWS * 8)
        wrong_rotation = deepcopy(row)
        wrong_rotation["write_comparison"]["order"].reverse()
        with self.assertRaises(ValueError):
            bench.check_native_row(wrong_rotation, source, arm, 0, bench.ROWS * 8)
        wrong_revision = deepcopy(row)
        wrong_revision["source_revision"] = "0" * 40
        with self.assertRaises(ValueError):
            bench.check_native_row(wrong_revision, source, arm, 0, bench.ROWS * 8)

        profile_arm = next(name for name in bench.PROFILE_ARMS if name == "profile_fresh")
        profiled = native_row(source, arm="profile")
        bench.check_native_row(profiled, source, profile_arm, 0, bench.ROWS * 8)

    def test_crystal_profile_requires_eight_frames_and_one_mapping(self):
        sample = {
            "checksum_ns": 1,
            "checksum_calls": bench.FRAME_COUNT,
            "lz4_ns": 2,
            "lz4_calls": bench.FRAME_COUNT,
            "transport_ns": 0,
            "io_lifecycle_ns": 0,
            "mmap_calls": 1,
            "munmap_calls": 1,
        }
        bench.check_crystal_profile(sample)
        for field, value in (("checksum_calls", 7), ("lz4_calls", 9), ("mmap_calls", 2), ("lz4_ns", 0)):
            bad = dict(sample, **{field: value})
            with self.subTest(field=field), self.assertRaises(ValueError):
                bench.check_crystal_profile(bad)

    def test_fresh_allocator_payload_must_exceed_reused_payload(self):
        def run(bytes_per_scan, requests_per_scan=1):
            profile = {"alloc": {"calls": requests_per_scan, "bytes": bytes_per_scan},
                       "new_alloc": {"calls": 0, "bytes": 0}}
            return {"samples": [{"wide_phases": profile}] * bench.SAMPLES}

        group = {"profile_reuse": run(64), "profile_fresh": run(4096)}
        shape = bench.check_allocator_shape(group)
        self.assertGreater(shape["fresh_payload_bytes"], shape["reuse_payload_bytes"])
        with self.assertRaises(ValueError):
            bench.check_allocator_shape({"profile_reuse": run(4096), "profile_fresh": run(64)})


class ReferenceTests(unittest.TestCase):
    def test_fixture_identity_is_anchored_to_prior_ownership_archive(self):
        archive = json.loads(gzip.decompress(ownership_report.ARCHIVE.read_bytes()))
        direct = archive["runs"][0]["direct"]
        candidate, reference, sha = bench.input_reference(direct["host"]["platform"], direct["source"])
        self.assertEqual(candidate["sdk_sha256"], direct["sdk_sha256"])
        self.assertEqual(sha, bench.digest(ownership_report.ARCHIVE))
        bench.check_cell_identity(reference, reference)
        altered = dict(reference, oracle="0" * 64)
        with self.assertRaises(ValueError):
            bench.check_cell_identity(altered, reference)

    def test_negative_controls_cover_every_declared_arm(self):
        self.assertEqual(bench.CONTROLS,
                         [f"{arm}.{check}" for arm in bench.ARMS for check in ("checksum", "oracle")])


if __name__ == "__main__":
    unittest.main()
