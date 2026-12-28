#!/usr/bin/env python3
"""Independently attach each retained part and compare it with the original export."""

import argparse
import json
import shutil
import subprocess
import tempfile
import hashlib
from pathlib import Path
from prepare_wide_merge_datasets import DATASETS, decode
from benchmark_wide_merge_datasets import tree_hash, require


def rowbinary(rows):
    result = bytearray()
    for key, payload in sorted(rows, key=lambda r: r[0]):
        result.extend(key.to_bytes(8, 'little'))
        n = len(payload)
        while n >= 128:
            result.append(128 | (n & 127))
            n >>= 7
        result.append(n)
        result.extend(payload)
    return result


def verify(record, directory, binary):
    (case,) = record['cases']
    name = case['name']
    raw = (directory / (name + '.rowbinary')).read_bytes()
    rows = decode(raw, DATASETS[name][0])
    n = len(rows) // 4
    (group,) = case['rounds']
    with tempfile.TemporaryDirectory() as t:
        store = Path(t).resolve()

        def sql(text):
            return subprocess.check_output(
                [binary, 'local', '--path', store, '--multiquery', '--query', text]
            )

        for engine, sample in group['samples'].items():
            root = Path(sample['retained_root']).resolve()
            for i, part in enumerate(['all_1_1_0', 'all_2_2_0', 'all_3_3_0', 'all_4_4_0', 'all_1_4_1']):
                (src,) = [d for d in root.rglob(part) if d.is_dir() and (d / 'checksums.txt').is_file()]
                require(
                    not src.is_symlink() and all(f.is_file() and not f.is_symlink() for f in src.iterdir()),
                    'bad input',
                )
                require(tree_hash(src) == case['files'][engine][part]['tree'], 'retained part changed')
                expected = rowbinary(rows[i * n : (i + 1) * n] if i < 4 else rows)
                path = Path(
                    sql("""DROP TABLE IF EXISTS default.p SYNC;
                  CREATE TABLE default.p (pk UInt64, v String) ENGINE=MergeTree ORDER BY pk
                  SETTINGS index_granularity=8192,index_granularity_bytes=1073741824,
                  min_rows_for_wide_part=0,min_bytes_for_wide_part=0,max_file_name_length=0,
                  replace_long_file_name_to_hash=1,compress_marks=0,compress_primary_key=0,write_final_mark=1;
                  SELECT data_paths[1] FROM system.tables WHERE database='default' AND name='p' FORMAT TSVRaw""")
                    .decode()
                    .strip()
                )
                require(store in path.resolve().parents, 'wrong data path')
                shutil.copytree(src, path / 'detached' / part)
                status = (
                    sql(f"""ALTER TABLE default.p ATTACH PART '{part}';
                  SELECT rows,part_type FROM system.parts WHERE database='default' AND table='p' AND active FORMAT TSVRaw;
                  CHECK TABLE default.p FORMAT TSVRaw""")
                    .decode()
                    .strip()
                    .splitlines()
                )
                require(
                    len(status) == 2
                    and status[0] == f'{n if i < 4 else 4 * n}\tWide'
                    and status[1].split('\t')[1:] == ['1'],
                    status,
                )
                actual = sql('SELECT pk, v FROM default.p SETTINGS max_threads=1 FORMAT RowBinary')
                require(actual == expected, 'physical row order, key or payload differs')
                print(
                    json.dumps(
                        dict(
                            table=name,
                            engine=engine,
                            part=part,
                            bytes=sum(f.stat().st_size for f in src.iterdir()),
                            bin_bytes=sum(f.stat().st_size for f in src.glob('*.bin')),
                            tree=tree_hash(src),
                            rows=n if i < 4 else 4 * n,
                            sha256=hashlib.sha256(actual).hexdigest(),
                            check=True,
                        )
                    ),
                    flush=True,
                )


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('clickhouse', type=Path)
    p.add_argument('directory', type=Path)
    p.add_argument('retained', type=Path, nargs='+')
    a = p.parse_args()
    version = subprocess.check_output([a.clickhouse, 'local', '--version'], text=True).strip()
    require('27.1.' in version, 'ClickHouse 27.1 required')
    print(json.dumps(dict(version=version)), flush=True)
    for path in a.retained:
        verify(json.loads(path.read_text()), a.directory, a.clickhouse)
