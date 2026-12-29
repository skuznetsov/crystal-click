#!/usr/bin/env python3
"""Offline counterexamples for the public Wide merge fixture pipeline."""
import hashlib
import json
from pathlib import Path
import struct
import tempfile
import unittest
from unittest.mock import patch

import benchmark_wide_merge_datasets as bench
import prepare_wide_merge_datasets as prep
import smoke_wide_merge_datasets as smoke
import verify_wide_merge_datasets as proof
import benchmark_wide_dataset_readers as readers


class DatasetTest(unittest.TestCase):
    def test_retained_scan_smoke_contract(self):
        sample = dict(scan_ns=2000, verify_ns=0, rows=4, scan_scope='retained_columns_v1')
        self.assertEqual(smoke.validate_sample(json.dumps(sample), 4), sample)
        for field in sample:
            with self.assertRaises(ValueError):
                smoke.validate_sample(json.dumps({k: v for k, v in sample.items() if k != field}), 4)
        for field, value in (('scan_ns', 0), ('scan_ns', True), ('verify_ns', -1),
                             ('verify_ns', False), ('verify_ns', 0.5), ('rows', 5),
                             ('rows', 4.0), ('scan_scope', 'with_row_checks')):
            with self.assertRaises(ValueError):
                smoke.validate_sample(json.dumps({**sample, field: value}), 4)
        for invalid in ('', '[]', 'null', '{}{}'):
            with self.assertRaises(ValueError):
                smoke.validate_sample(invalid, 4)

    def test_stable_local_sort(self):
        rows = [(9, b'\x00'), (0, b''), (9, b'\xff')] * 4
        record = struct.Struct('<QI')
        expected = b''.join(record.pack(k, len(v)) + v for k, v in
                            [(0, b''), (9, b'\x00'), (9, b'\xff')] * 4)
        self.assertEqual(prep.pack(rows), expected)
        for invalid in ([], rows[1:]):
            with self.assertRaises(ValueError):
                prep.pack(invalid)

    def test_rowbinary(self):
        header = struct.pack('<Q', 2**64 - 1)
        value = b'\x00\xff' * 32768
        raw = header + b'\x80\x80\x04' + value
        self.assertEqual(prep.decode(raw, 1), [(2**64 - 1, value)])
        for bad in (raw[:-1], raw + b'x', header, header + b'\x80',
                    header + b'\x80\x80\x80', header + b'\x81\x80\x04' + value + b'x'):
            with self.assertRaises(ValueError):
                prep.decode(bad, 1)

    def test_source_oracle_orders_ties_and_encodes_binary_strings(self):
        rows = [(3, b'after'), (0, b''), (3, b'\xff' * 128), (1, b'\x00')]
        raw = proof.rowbinary(rows)
        self.assertEqual(prep.decode(raw, 4), [rows[1], rows[3], rows[0], rows[2]])

    def test_read_rates_use_paired_ratios_and_individual_worker_windows(self):
        def pair(a, b):
            def sample(scans):
                return [dict(idle_scans=scans, idle_ns=20_000_000),
                        dict(idle_scans=scans, idle_ns=40_000_000)]
            return dict(sample=dict(sdk=sample(a), cpp=sample(b)))
        result = readers.stats(dict(rows=1000, pairs=[pair(5, 10), pair(15, 5), pair(16, 8)]))
        self.assertAlmostEqual(result['sdk'], 1.125)
        self.assertAlmostEqual(result['cpp'], 0.6)
        self.assertEqual(result['ratio'], 2.0)
        self.assertEqual(result['wins'], 2)

    def test_replay_rejects_drift(self):
        with tempfile.TemporaryDirectory() as d, patch.dict(prep.DATASETS, test=(4, 'id', 'v', 'id')):
            root = Path(d)
            raw = b''.join(struct.pack('<QB', k, 1) + b'x' for k in range(4))
            source = root / 'test.rowbinary'
            source.write_bytes(raw)
            meta = prep.prepare('test', root, False)
            self.assertEqual(meta['source_sha256'], hashlib.sha256(raw).hexdigest())
            self.assertEqual(meta['fixture_sha256'], bench.sha(root / 'test.bin'))
            source.write_bytes(raw[:-1] + b'y')
            with self.assertRaises(ValueError):
                prep.prepare('test', root, False)
            with self.assertRaises(FileExistsError):
                prep.prepare('test', root, True)

    def test_fixture(self):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / 'test.bin'
            data = (struct.pack('<QI', 7, 2) + b'xy') * 4
            path.write_bytes(data)
            self.assertEqual(bench.inspect(path)['sha256'], hashlib.sha256(data).hexdigest())
            self.assertEqual(bench.inspect(path)['rows_per_part'], 1)
            for bad in (data[:-1], data + b'x', struct.pack('<QI', 1, 65537), b''):
                path.write_bytes(bad)
                with self.assertRaises(ValueError):
                    bench.inspect(path)

    def test_probe(self):
        p = dict(insert_ns=1, start_ns=10, end_ns=20, merge_ns=10, rows=4,
                 input_bytes=1, output_bytes=2, readers=[])
        bench.check(p, 1, 0, 'sdk')
        for field, value in [('insert_ns', 0), ('merge_ns', 9), ('rows', 3), ('input_bytes', 0)]:
            with self.assertRaises(ValueError):
                bench.check({**p, field: value}, 1, 0, 'sdk')
        attached = dict(p, insert_ns=0, visible_parts=1, max_concurrent_readers=0, reader_overlap_ns=0)
        bench.check(attached, 1, 0, 'cpp', attached=True)
        with self.assertRaises(ValueError):
            bench.check(attached, 1, 0, 'cpp')
        reader = dict(idle_ns=20_000_000, idle_scans=1, scans=1, first_ns=10, last_ns=20)
        bench.check(dict(p, readers=[reader]), 1, 1, 'sdk')
        for invalid in (dict(reader, first_ns=9), dict(reader, last_ns=21), dict(reader, idle_ns=1)):
            with self.assertRaises(ValueError):
                bench.check(dict(p, readers=[invalid]), 1, 1, 'sdk')

    def test_same_input_checks_all_four_parts(self):
        def invoke(binary, engine, *args):
            files = {f'all_{i}_{i}_0': 'abc' for i in range(1, 5)}
            if engine == 'cpp':
                files['all_4_4_0'] = 'changed'
            return dict(files=files)
        with tempfile.TemporaryDirectory() as d, patch.object(bench, 'invoke', invoke):
            args = bench.argparse.Namespace(same_input=True, retain_pair=False, work=Path(d))
            case = dict(data=dict(rows_per_part=1), readers=0)
            with self.assertRaisesRegex(ValueError, 'all_4_4_0'):
                bench.measure(case, dict(sdk='', cpp=''), None, [], args, Path(d))


if __name__ == '__main__':
    unittest.main()
