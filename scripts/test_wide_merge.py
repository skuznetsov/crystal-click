#!/usr/bin/env python3
"""Counterexamples for the matched merge archive and its reported medians."""
from copy import deepcopy
import gzip
import json
import statistics
import unittest

import benchmark_wide_merge as m


def check_capacity(report):
    """Validate measured phases and size units, without inferring unrecorded runs."""
    sdk, ch = report['sdk'], report['clickhouse']
    m.require((report['parts'], report['rows_per_part'], report['string_bytes'],
               report['rows_per_granule']) == (4, 4590000, 8192, 256), 'capacity geometry')
    m.require(set(sdk) == {'prepare', 'merge', 'verify'} and set(ch) == {'sdk', 'native'},
              'missing or extra phases')
    n = report['parts'] * report['rows_per_part']
    disk, preflight = report['volume'], report['disk_preflight']
    m.require(disk['encrypted'] is True and disk['type'] == 'gp3' and
              preflight['volume_gib'] == disk['sdk_gib'] == 400 and disk['native_gib'] == 465 and
              preflight['clickhouse_code'] == 388 and
              0 < preflight['free_gib'] < preflight['required_gib'], 'disk reservation')
    for phase in (*sdk.values(), *ch.values()):
        m.require(phase['memory_max'] == 8000000000 and phase['memory_swap_max'] == 0 and
                  phase['swap_bytes'] == 0 and phase['peak_bytes'] > 0 and phase['max_rss_kib'] > 0,
                  'memory controls')
        m.require(all(phase['events'][k] == 0 for k in ('oom', 'oom_kill', 'oom_group_kill')), 'OOM')
    parts = sdk['prepare']['records'][:-1]
    prep = sdk['prepare']['records'][-1]
    merge, = sdk['merge']['records']
    scan, = sdk['verify']['records']
    m.require([r['part'] for r in parts] == [f'all_{i}_{i}_0' for i in range(1, 5)], 'part names')
    m.require(all(a < b for a, b in zip([0] + [r['bin_bytes'] for r in parts],
                                         [r['bin_bytes'] for r in parts])), 'cumulative bytes')
    m.require(prep['phase'] == 'prepare' and merge['phase'] == 'merge' and scan['phase'] == 'verify'
              and prep['rows'] == merge['rows'] == scan['verified'] == n, 'SDK row count')
    for name, phase in sdk.items():
        m.require(0 < phase['records'][-1]['elapsed_ns'] <= (phase['wall_s'] + 0.02) * 1e9,
                  'SDK interval ' + name)
    m.require(merge['elapsed_ns'] > 0 and
              parts[-1]['bin_bytes'] == prep['input_bin_bytes'] == merge['input_bin_bytes'] >= 150000000000
              and merge['output_bin_bytes'] == scan['output_bin_bytes'] > 0, 'compressed stream sizes')
    m.require(ch['sdk']['records'][0]['version'] == ch['native']['records'][0]['version'],
              'different ClickHouse readback versions')
    for mode, source in [('sdk', 'output_bin_bytes'), ('native', 'input_bin_bytes')]:
        start, *middle, read, check = ch[mode]['records']
        m.require('27.1.' in start['version'] and start['rows'] == n and
                  start['mode'] == ('large' if mode == 'sdk' else 'native') and
                  start['bin_bytes'] == merge[source], 'ClickHouse input')
        m.require(read == {'verified': n, 'format': 'RowBinary'} and
                  check['check'].split('\t')[1:] == ['1'], 'ClickHouse readback')
        if mode == 'native':
            run, = middle
            m.require(run['phase'] == 'native_merge' and run['output_bin_bytes'] > 0 and
                      0 < run['elapsed_ns'] < run['process_ns'] <= (ch[mode]['wall_s'] + 0.02) * 1e9,
                      'native interval')
        else:
            m.require(not middle, 'unexpected SDK readback phase')


class MergeEvidenceTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.runs = json.loads(gzip.decompress((m.OUT / 'wide-merge.json.gz').read_bytes()))

    def test_complete_evidence(self):
        self.assertEqual({r['host'] for r in self.runs}, m.HOSTS)
        self.assertEqual(len(self.runs), len(m.HOSTS))
        for run in self.runs:
            m.check_host(run, check_source=False)
            summary = list(m.summarize(run))
            self.assertEqual(len(summary), 33)
            self.assertEqual(sum(r['samples'] for r in summary), 198)
            for cell in summary:
                ident = [cell[k] for k in ('shape', 'parts', 'readers', 'engine')]
                batches = [b for b in run['batches'] if b['id'][:4] == ident]
                samples = [s for b in batches for s in b['samples'][1:]]
                self.assertEqual(len(samples), 6)
                ns = statistics.median(s['end_ns'] - s['start_ns'] for s in samples)
                self.assertEqual(cell['merge_ms'], round(ns / 1e6, 4))
                if cell['readers']:
                    rates = [sum(w['scans'] for w in s['readers']) * m.ROWS * 1000 /
                             (s['end_ns'] - s['start_ns']) for s in samples]
                    self.assertEqual(cell['busy_mrows_s'], round(statistics.median(rates), 3))

    def test_rejects_invalid_intervals_and_geometry(self):
        batch = next(b for b in self.runs[0]['batches'] if b['id'][2:4] == [4, 'cpp'])
        original = next(s for s in batch['samples'] if s['readers'][0]['scans'])
        for field, value in [('visible_parts', 2), ('merge_ns', 0), ('rows', m.ROWS),
                             ('output_bytes', 0), ('max_concurrent_readers', 5),
                             ('reader_overlap_ns', original['merge_ns'] + 1)]:
            with self.subTest(field=field), self.assertRaises(ValueError):
                m.check_sample({**original, field: value}, 4, 4, 'cpp')
        for field, value in [('idle_scans', 0), ('idle_ns', 100), ('scans', -1),
                             ('first_ns', original['start_ns'] - 1),
                             ('last_ns', original['end_ns'] + 1)]:
            sample = deepcopy(original)
            sample['readers'][0][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                m.check_sample(sample, 4, 4, 'cpp')

    def test_rejects_incomplete_or_mislabelled_series(self):
        bad = deepcopy(self.runs[0])
        bad['batches'].pop()
        with self.assertRaisesRegex(ValueError, 'incomplete host'):
            m.check_host(bad, False)
        bad['batches'].append(bad['batches'][0])
        with self.assertRaisesRegex(ValueError, 'duplicate'):
            m.check_host(bad, False)
        bad = deepcopy(self.runs[0])
        bad['binaries']['sdk'] = bad['binaries']['legacy']
        with self.assertRaisesRegex(ValueError, 'reused executable'):
            m.check_host(bad, False)
        bad = deepcopy(self.runs[0])
        bad['build']['revision'] = 'unrelated'
        with self.assertRaisesRegex(ValueError, 'build identity'):
            m.check_host(bad, False)

    def test_graviton_repeat(self):
        repeat = json.loads(gzip.decompress((m.OUT / 'wide-merge-graviton-repeat.json.gz').read_bytes()))
        first = next(r for r in self.runs if r['host'] == 'linux-arm64')
        m.check_host(repeat, check_source=False)
        self.assertEqual({k: v for k, v in repeat.items() if k != 'batches'},
                         {k: v for k, v in first.items() if k != 'batches'})
        self.assertNotEqual(repeat['batches'], first['batches'])

    def test_reader_rate_sensitivity(self):
        # Replay the published contrasts from individual worker intervals.
        # Revisit these values when refreshing the archived campaign.
        repeat = json.loads(gzip.decompress((m.OUT / 'wide-merge-graviton-repeat.json.gz').read_bytes()))
        for runs, expected in [(self.runs, (27, 22, 22)), ([repeat], (9, 6, 5))]:
            cells = {}
            for run in runs:
                for batch in run['batches']:
                    shape, parts, readers, engine, _ = batch['id']
                    if not readers:
                        continue
                    key = (run['host'], shape, parts, readers)
                    timings = cells.setdefault(key, {}).setdefault(engine, [])
                    for sample in batch['samples'][1:]:
                        workers = sample['readers']
                        duration = sample['end_ns'] - sample['start_ns']
                        scans = sum(w['scans'] for w in workers)
                        busy = scans / duration
                        idle = sum(w['idle_scans'] / w['idle_ns'] for w in workers)
                        span = sum(w['scans'] / (w['last_ns'] - w['first_ns']) for w in workers)
                        timings.append((busy, idle, busy / idle, span, (scans + 2 * readers) / duration))
            self.assertEqual(len(cells), expected[0])
            relative = alternate = 0
            for key, arms in cells.items():
                self.assertEqual({k: len(v) for k, v in arms.items()}, {'sdk': 6, 'cpp': 6})
                sdk, cpp = ([statistics.median(column) for column in zip(*arms[k])]
                            for k in ('sdk', 'cpp'))
                self.assertGreater(sdk[0], cpp[4], key)  # Give C++ two more scans per worker.
                self.assertGreater(sdk[3], cpp[3], key)  # Use each worker's own interval.
                relative += cpp[2] > sdk[2]
                alternate += cpp[0] / cpp[1] > sdk[0] / sdk[1]
            self.assertEqual((relative, alternate), expected[1:])


    def test_capacity(self):
        report = json.loads((m.OUT / 'wide-merge-large.json').read_bytes())
        check_capacity(report)
        for path, value in [
            (('volume', 'encrypted'), False),
            (('disk_preflight', 'required_gib'), 0),
            (('sdk', 'merge', 'memory_swap_max'), 1),
            (('sdk', 'merge', 'wall_s'), 10),
            (('sdk', 'verify', 'records', -1, 'elapsed_ns'), 0),
            (('sdk', 'prepare', 'records', -1, 'elapsed_ns'), -1),
            (('clickhouse', 'native', 'records', 0, 'version'), '27.1.other'),
            (('clickhouse', 'native', 'records', 1, 'elapsed_ns'), 10**15),
            (('sdk', 'merge', 'events', 'oom_kill'), 1),
            (('sdk', 'prepare', 'records', -1, 'input_bin_bytes'), 149999999999),
            (('sdk', 'verify', 'records', 0, 'verified'), 0),
            (('clickhouse', 'native', 'records', 0, 'bin_bytes'), 1),
            (('clickhouse', 'sdk', 'records', -1, 'check'), 'part\t0'),
        ]:
            bad = deepcopy(report)
            target = bad
            for key in path[:-1]:
                target = target[key]
            target[path[-1]] = value
            with self.subTest(path=path), self.assertRaises(ValueError):
                check_capacity(bad)


if __name__ == '__main__':
    unittest.main()
