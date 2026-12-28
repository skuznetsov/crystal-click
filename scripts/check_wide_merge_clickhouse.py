#!/usr/bin/env python3
"""Read a synthetic SDK merge or time a native FINAL over the same four inputs.

Use only on the disposable, immutable fixtures from mergetree_merge*.cr.
The fresh store must be on the same filesystem as the inputs. Hard links
avoid copying hundreds of GB. No source or store is deleted by this script.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import time


def require(condition, error):
    if not condition:
        raise RuntimeError(error)


def run(args):
    small = args.mode == 'small'
    native = args.mode == 'native'
    n = args.rows
    require(n > 0 and (not small or n <= 1000000), 'bad rows per part')
    require(small or args.oracle, 'large fixtures require the RowBinary oracle')
    mark = 8192 if small else 256
    store = args.store.resolve()
    store.mkdir(mode=0o700)
    binary = args.clickhouse.resolve(strict=True)
    version = subprocess.check_output([binary, 'local', '--version'], text=True).strip()
    require('27.1.' in version, 'expected ClickHouse 27.1')
    command = [binary, 'local', '--path', store, '--multiquery', '--query']

    def query(sql):
        return subprocess.check_output(command + [sql]).decode().strip()

    query(f"""CREATE TABLE default.p (pk UInt64, v String)
      ENGINE=MergeTree ORDER BY pk
      SETTINGS index_granularity={mark},index_granularity_bytes=1073741824,
      min_rows_for_wide_part=0,min_bytes_for_wide_part=0,
      max_file_name_length=0,replace_long_file_name_to_hash=1,
      compress_marks=0,compress_primary_key=0,write_final_mark=1""")
    data = Path(query("SELECT data_paths[1] FROM system.tables WHERE database='default' AND name='p' FORMAT TSVRaw"))
    require(store in data.resolve().parents, 'unexpected data path')
    names = [f'all_{p}_{p}_0' for p in range(1, 5)] if native else ['all_1_4_1']
    inputs = 0
    for name in names:
        source = args.table / 'parts' / name
        require(source.is_dir() and not source.is_symlink() and
                all(f.is_file() and not f.is_symlink() for f in source.iterdir()), 'invalid fixture')
        inputs += sum(f.stat().st_size for f in source.glob('*.bin'))
        shutil.copytree(source, data / 'detached' / name, copy_function=os.link)

    def emit(**values):
        print(json.dumps(values), flush=True)

    emit(version=version, mode=args.mode, bin_bytes=inputs, rows=4*n)
    attach = ''.join(f"ALTER TABLE default.p ATTACH PART '{name}';" for name in names)
    status = ("SELECT count(), sum(rows), countIf(part_type='Wide') FROM system.parts "
              "WHERE database='default' AND table='p' AND active FORMAT TSVRaw;")
    before = f'{len(names)}\t{n*4}\t{len(names)}'
    after = f'1\t{n*4}\t1'
    setup = 'SYSTEM STOP MERGES default.p;' + attach + status
    if native:
        # Fence the four ATTACH operations. Both clocks are evaluated by
        # separate SELECTs in the same process, excluding startup and ATTACH.
        clock = 'SELECT toUnixTimestamp64Nano(now64(9)) FORMAT TSVRaw;'
        # OPTIMIZE may otherwise report success when it cannot reserve enough disk.
        optimize = 'OPTIMIZE TABLE default.p FINAL SETTINGS optimize_throw_if_noop=1;'
        commands = setup + clock + 'SYSTEM START MERGES default.p;' + optimize + clock + status
        start = time.monotonic_ns()
        lines = query(commands).splitlines()
        total = time.monotonic_ns() - start
        require(len(lines) == 4 and lines[0] == before and lines[3] == after, f'unexpected active parts {lines}')
        elapsed = int(lines[2]) - int(lines[1])
        require(0 < elapsed < total, 'invalid server interval')
        name = query("SELECT name FROM system.parts WHERE database='default' AND table='p' AND active FORMAT TSVRaw")
        require(name.startswith('all_') and '/' not in name, 'bad output part')
        emit(phase='native_merge', elapsed_ns=elapsed, process_ns=total,
             output_bin_bytes=sum(f.stat().st_size for f in (data / name).glob('*.bin')))
    else:
        require(query(setup) == after, 'failed to attach SDK merge')

    sql = 'SELECT pk,v FROM default.p SETTINGS max_threads=1,max_block_size=256 FORMAT RowBinary'
    if small:
        actual = subprocess.check_output(command + [sql])
        expected = b''.join(struct.pack('<QBQQ', i, 16, i % 4, i // 4) for i in range(4*n))
        require(actual == expected, 'wrong key, length or binary payload')
        emit(verified=n*4, format='RowBinary')
    else:
        with subprocess.Popen(command + [sql], stdout=subprocess.PIPE) as process:
            try:
                subprocess.run([args.oracle.resolve(strict=True), str(n)], stdin=process.stdout, check=True)
            finally:
                process.stdout.close()
            require(process.wait() == 0, 'ClickHouse read failed')
    result = query('CHECK TABLE default.p FORMAT TSVRaw').splitlines()
    require(len(result) == 1 and result[0].split('\t')[1:] == ['1'], f'CHECK TABLE failed {result}')
    emit(check=result[0])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=['small', 'large', 'native'])
    parser.add_argument('clickhouse', type=Path)
    parser.add_argument('table', type=Path)
    parser.add_argument('store', type=Path)
    parser.add_argument('rows', type=int)
    parser.add_argument('--oracle', type=Path)
    run(parser.parse_args())
