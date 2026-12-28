#!/usr/bin/env python3
"""Prepare bounded, four-part UInt64/String projections from trillionrows.com."""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess

ENDPOINT = 'https://play.clickhouse.com/'
PARTS = 4
MAX_SOURCE = 16 * 1024 * 1024
# Each ORDER BY fixes the *ingestion* order before splitting into four runs.
# Include a deterministic tie breaker, especially for the time-based sources.
DATASETS = {
    'mta_subway_station_monthly_ridership': (
        49512, 'ridership', 'station_complex', 'month, station_complex_id'),
    'musicbrainz_area': (120212, 'id', 'name', 'last_updated, id'),
    'georoc_references': (23512, 'id', 'reference', 'year NULLS LAST, id'),
    'chembl_docs': (8192, 'doc_id', "ifNull(abstract, '')", 'doc_id'),
}


def query(table):
    rows, key, payload, order = DATASETS[table]
    return (f'SELECT toUInt64({key}) AS pk, toString({payload}) AS v '
            f'FROM datasets.{table} ORDER BY {order} LIMIT {rows} '
            "FORMAT RowBinary")


def decode(raw, count):
    """Decode the RowBinary projection, rejecting truncated and surplus rows."""
    pos = 0
    rows = []
    for _ in range(count):
        if len(raw) - pos < 9:
            raise ValueError('missing key or length')
        key, = struct.unpack_from('<Q', raw, pos)
        pos += 8
        length = 0
        for shift in (0, 7, 14):
            if pos >= len(raw):
                raise ValueError('truncated string length')
            digit = raw[pos]
            pos += 1
            length |= (digit & 127) << shift
            if digit < 128:
                break
        else:
            raise ValueError('string length overflow')
        if length > 65536 or length > len(raw) - pos:
            raise ValueError('oversize or truncated string')
        rows.append((key, raw[pos:pos + length]))
        pos += length
    if pos != len(raw):
        raise ValueError('trailing source bytes')
    return rows


def pack(rows):
    if not rows or len(rows) % PARTS:
        raise ValueError('expected four equal nonempty runs')
    n = len(rows) // PARTS
    result = bytearray()
    for start in range(0, len(rows), n):
        for key, value in sorted(rows[start:start + n], key=lambda row: row[0]):
            result.extend(struct.pack('<QI', key, len(value)))
            result.extend(value)
    return result


def prepare(table, directory, fetch):
    source = directory / (table + '.rowbinary')
    target = directory / (table + '.bin')
    sql = query(table)
    if fetch:
        if source.exists() or target.exists():
            raise FileExistsError('use a new output directory to fetch another snapshot')
        raw = subprocess.check_output([
            'curl', '-fsS', '--max-time', '90', '--max-filesize', str(MAX_SOURCE),
            '-G', ENDPOINT, '--data-urlencode', 'user=play', '--data-urlencode', 'query=' + sql])
    else:
        if source.stat().st_size > MAX_SOURCE:
            raise ValueError('source exceeds size bound')
        raw = source.read_bytes()
    rows = decode(raw, DATASETS[table][0])
    fixture = pack(rows)
    if fetch:
        source.write_bytes(raw)
    if target.exists():
        if target.read_bytes() != fixture:
            raise ValueError(f'{table} differs from the existing fixture')
    else:
        target.write_bytes(fixture)
    return dict(table=table, sql=sql, rows=len(rows), source_bytes=len(raw),
                source_sha256=hashlib.sha256(raw).hexdigest(), fixture_bytes=len(fixture),
                fixture_sha256=hashlib.sha256(fixture).hexdigest())


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('directory', type=Path)
    p.add_argument('--fetch', action='store_true', help='download public projections into a new directory')
    args = p.parse_args()
    args.directory.mkdir(parents=True, exist_ok=True)
    results = [prepare(name, args.directory, args.fetch) for name in DATASETS]
    print(json.dumps(dict(endpoint=ENDPOINT, parts=PARTS, datasets=results), indent=2))


if __name__ == '__main__':
    main()
