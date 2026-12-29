#!/usr/bin/env python3
"""Exercise both built probes on ties, binary data and invalid fixtures."""

import argparse
import json
import os
from pathlib import Path
import struct
import subprocess
import tempfile


def validate_sample(stdout, expected_rows):
    try:
        sample = json.loads(stdout)
    except json.JSONDecodeError as exc:
        raise ValueError('benchmark output is not valid JSON') from exc
    if not isinstance(sample, dict):
        raise ValueError('benchmark output must be a JSON object')
    if type(sample.get('rows')) is not int or sample['rows'] != expected_rows:
        raise ValueError('benchmark output has an invalid row count')
    if type(sample.get('scan_scope')) is not str or sample['scan_scope'] != 'retained_columns_v1':
        raise ValueError('benchmark output has a missing or invalid scan_scope')
    for field in ('scan_ns', 'verify_ns'):
        value = sample.get(field)
        # A four-row oracle can fit inside one macOS monotonic clock tick.
        # The timed dataset matrix separately requires positive verification times.
        minimum = 0 if field == 'verify_ns' else 1
        if type(value) is not int or value < minimum:
            raise ValueError(f'benchmark output has a missing or invalid {field}')
    return sample


def exercise(binary, d, cpp):
    def rec(k, value):
        return struct.pack('<QI', k, len(value)) + value

    data = b''.join(
        rec(k, bytes([i, p, 0, 255, 128]) if i else b'')
        for p in range(4)
        for i, k in enumerate((0, 0, 1, 5, 2**64 - 1))
    )

    def run(name, raw, expect, n=5, shape='fixture', **env):
        path = d / name
        opts = dict(os.environ, MERGE_KEEP='1')
        opts.pop('WIDE_MERGE_FIXTURE', None)
        opts.pop('WIDE_MERGE_PARTS', None)
        opts.pop('WIDE_MERGE_REPEAT', None)
        if raw is not None:
            (d / 'fixture.bin').write_bytes(raw)
            opts['WIDE_MERGE_FIXTURE'] = str(d / 'fixture.bin')
        opts.update(env)
        p = subprocess.run(
            [binary, path, shape, '4', str(n), '1', '1'], env=opts, capture_output=True, text=True, timeout=60
        )
        if expect is None:
            if p.returncode:
                raise ValueError((binary.name, name, p.returncode, p.stdout[:200], p.stderr[:600]))
            try:
                validate_sample(p.stdout, 4 * n * int(env.get('WIDE_MERGE_REPEAT', 1)))
            except ValueError as exc:
                raise ValueError((binary.name, name, str(exc), p.stdout[:200], p.stderr[:600])) from exc
        elif not p.returncode or expect not in p.stderr:
            raise ValueError((binary.name, name, p.returncode, p.stdout[:200], p.stderr[:600]))
        return path

    run('good', data, None)
    run('repeat', rec(3, b'abc') * 4, None, n=1, WIDE_MERGE_REPEAT='3')
    run('repeat-overflow', data, 'fixture key overflow', WIDE_MERGE_REPEAT='2')
    run('repeat-range', data, 'invalid fixture repeat', WIDE_MERGE_REPEAT='513')
    run('repeat-limit', rec(1, b'x' * 65536) * 32, 'expansion limit', n=8, WIDE_MERGE_REPEAT='512')
    run('max-record', rec(0, b'Z' * 65536) * 4, None, n=1)
    run('sparse-both', rec(0, b'') * 80, None, n=20)
    run('trailing', data + b'x', 'trailing')
    run('header', data[:-12], 'truncated')
    run('body', data[:-1], 'truncated')
    run('unsorted', rec(1, b'') + rec(0, b'') + data, 'sort' if cpp else 'decrease')
    run('oversize', struct.pack('<QI', 0, 65537), 'exceeds')
    run('missing', None, 'WIDE_MERGE_FIXTURE')
    for shape in ('disjoint', 'partial', 'interleaved'):
        run(shape, None, None, shape=shape)
    if cpp:
        source = d / 'parts'
        source.mkdir()
        (source / 'all_1_1_0').mkdir()
        (source / 'all_1_1_0' / 'pk.bin').symlink_to(d / 'fixture.bin')
        run('symlink', data, 'regular files', shape='fixture-parts', WIDE_MERGE_PARTS=str(source))
    print(binary.name, 'passed binary, malformed input and synthetic controls')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('sdk', type=Path)
    parser.add_argument('cpp', type=Path)
    a = parser.parse_args()
    for binary in (a.sdk, a.cpp):
        with tempfile.TemporaryDirectory() as t:
            exercise(binary.resolve(strict=True), Path(t), binary == a.cpp)
