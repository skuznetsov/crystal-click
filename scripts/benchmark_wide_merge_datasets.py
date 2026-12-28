#!/usr/bin/env python3
"""Compare stock SDK and ClickHouse fixture probes."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import random
import shutil
import struct
import subprocess
import tempfile
import time
from statistics import median


def require(ok, message):
    if not ok:
        raise ValueError(message)


def sha(path):
    h = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def inspect(path):
    h = hashlib.sha256()
    count = size = 0
    low = high = None
    with path.open('rb') as f:
        while header := f.read(12):
            require(len(header) == 12, 'truncated fixture header')
            key, n = struct.unpack('<QI', header)
            require(n <= 65536, 'payload too large')
            payload = f.read(n)
            require(len(payload) == n, 'truncated fixture payload')
            h.update(header)
            h.update(payload)
            count += 1
            size += n
            low = key if low is None else min(low, key)
            high = key if high is None else max(high, key)
    require(size <= 64 * 1024 * 1024, 'aggregate payload too large')
    require(count > 0 and count % 4 == 0 and count // 4 <= 1_000_000, 'invalid row count')
    return dict(sha256=h.hexdigest(), records=count, rows_per_part=count//4,
                payload_bytes=size, min_pk=low, max_pk=high, bytes=path.stat().st_size)


def check(p, n, readers, engine, attached=False):
    require(p['insert_ns'] == 0 if attached else p['insert_ns'] > 0, 'invalid writer interval')
    require(0 < p['start_ns'] < p['end_ns']
            and p['merge_ns'] == p['end_ns'] - p['start_ns'], 'invalid timing')
    require(p['rows'] == 4*n and p['input_bytes'] > 0 and p['output_bytes'] > 0, 'invalid work')
    require(len(p['readers']) == readers, 'wrong reader count')
    if engine == 'cpp':
        require(p['visible_parts'] == 1 and 0 <= p['max_concurrent_readers'] <= readers
                and 0 <= p['reader_overlap_ns'] <= p['merge_ns'], 'invalid native state')
        require((p['max_concurrent_readers'] >= 2) == (p['reader_overlap_ns'] > 0),
                'inconsistent native overlap')
    for w in p['readers']:
        require(w['idle_ns'] >= 20_000_000 and w['idle_scans'] > 0 and w['scans'] >= 0, 'invalid reader')
        if w['scans']:
            require(p['start_ns'] <= w['first_ns'] < w['last_ns'] <= p['end_ns'], 'reader outside merge')
        else:
            require(w['first_ns'] == w['last_ns'] == 0, 'invalid empty reader')


def tree_hash(path):
    require(path.is_dir() and not path.is_symlink(), 'missing physical part')
    h = hashlib.sha256()
    for f in sorted(path.rglob('*')):
        require(not f.is_symlink(), 'unexpected symlink')
        if f.is_file():
            h.update(json.dumps([f.relative_to(path).as_posix(), f.stat().st_size, sha(f)],
                                separators=(',', ':')).encode() + b'\n')
    return h.hexdigest()


def invoke(binary, engine, fixture, n, readers, root, sources=None):
    env = dict(os.environ, WIDE_MERGE_FIXTURE=str(fixture), MERGE_KEEP='1')
    if sources:
        require(engine == 'cpp', 'only the C++ control accepts attached inputs')
        env['WIDE_MERGE_PARTS'] = str(sources)
    shape = 'fixture-parts' if sources else 'fixture'
    start = time.perf_counter_ns()
    proc = subprocess.run([str(binary), str(root), shape, '4', str(n), str(readers), '1'],
                          env=env, capture_output=True, timeout=1800)
    wall = time.perf_counter_ns() - start
    if proc.returncode:
        raise RuntimeError(f'{engine} failed: {proc.stderr.decode(errors="replace")}')
    p = json.loads(proc.stdout)
    check(p, n, readers, engine, sources is not None)
    # getBytesOnDisk need not include the same metadata as a directory sum.
    # Measure both engines from the actual files, after the timed intervals.
    storage = root / 'table-0' / 'parts' if engine == 'sdk' else root / 'round-0' / 'db' / 'store'
    files = {}
    for name in [f'all_{i}_{i}_0' for i in range(1, 5)] + ['all_1_4_1']:
        path, = storage.rglob(name)
        entries = list(path.iterdir())
        require(all(f.is_file() and not f.is_symlink() for f in entries), 'invalid physical entry')
        # ClickHouse may use Sparse serialization for a default-heavy String.
        streams = {f.stem for f in entries if f.suffix == '.bin'}
        require(streams == {f.stem for f in entries if f.suffix == '.mrk2'}
                and len(streams) >= 3 and (path / 'checksums.txt').is_file(), 'wrong data or marks')
        files[name] = dict(tree=tree_hash(path), streams=len(streams), bytes=sum(f.stat().st_size for f in entries),
                           bin_bytes=sum(f.stat().st_size for f in entries if f.suffix == '.bin'))
    return dict(probe=p, wall_ns=wall, files=files)


def measure(case, bins, fixture, orders, args, tmp):
    n = case['data']['rows_per_part']
    sources = tmp / 'warmup' / 'table-0' / 'parts' if args.same_input else None
    stable = {}

    def group(order, warmup=False):
        samples = {}
        for e in order:
            keep = args.retain_pair and not warmup
            seed = warmup and e == 'sdk'
            d = tmp if seed else Path(tempfile.mkdtemp(prefix='wide-', dir=args.work.resolve()))
            root = d / ('warmup' if seed else 'fresh')
            try:
                sample = invoke(bins[e], e, fixture, n, case['readers'], root, sources if e == 'cpp' else None)
                files = sample.pop('files')
                require(e not in stable or stable[e] == files, f'{e} part files changed')
                stable[e] = files
                if keep:
                    sample['retained_root'] = str(root)
                samples[e] = sample
            finally:
                if not keep and not seed:
                    shutil.rmtree(d)
        if sources:
            for index in range(1, 5):
                name = f'all_{index}_{index}_0'
                require(stable['sdk'][name] == stable['cpp'][name], f'different input files for {name}')
        return dict(order=list(order), samples=samples)

    case['warmup'] = group(('sdk', 'cpp'), warmup=True)
    case['rounds'] = [group(order) for order in orders]
    case['files'] = stable


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    for name in ('sdk', 'cpp', 'work', 'output'):
        ap.add_argument('--' + name, required=True, type=Path)
    ap.add_argument('--fixture', action='append', required=True, type=Path)
    ap.add_argument('--rounds', type=int, default=12)
    ap.add_argument('--readers', nargs='+', type=int, default=[0, 2])
    ap.add_argument('--retain-pair', action='store_true')
    ap.add_argument('--same-input', action='store_true',
                    help='attach copies of the SDK warmup parts in C++ and check each digest')
    a = ap.parse_args()
    require(a.rounds > 0 and a.rounds % 2 == 0 or a.retain_pair and a.rounds == 1,
            'rounds must be positive and even, or one with --retain-pair --rounds 1')
    require(all(0 <= r <= 8 for r in a.readers) and len(set(a.readers)) == len(a.readers), 'invalid readers')
    require(not a.retain_pair or (len(a.fixture) == len(a.readers) == a.rounds == 1),
            'retention requires one fixture, reader setting and round')
    require(a.work.is_dir() and not a.output.exists() and a.output.parent.is_dir(), 'invalid work/output')
    bins = {e: getattr(a, e).resolve(strict=True) for e in ('sdk', 'cpp')}
    fixtures = [p.resolve(strict=True) for p in a.fixture]
    require(len({p.stem for p in fixtures}) == len(fixtures), 'duplicate fixture stem')
    data = dict(schema='real-merge-v1', complete=False, host=platform.system() + '-' + platform.machine(),
                same_input=a.same_input, binaries={e: sha(p) for e, p in bins.items()},
                cases=[])
    infos = [(p, inspect(p)) for p in fixtures]
    rng = random.Random(160016)
    for fixture, info in infos:
        for readers in a.readers:
            print(f'{fixture.stem} readers={readers}', flush=True)
            orders = [('sdk', 'cpp'), ('cpp', 'sdk')] * (a.rounds // 2)
            if a.retain_pair:
                orders = [('sdk', 'cpp')]
            rng.shuffle(orders)
            case = dict(name=fixture.stem, fixture=fixture.name, data=info, readers=readers, warmup={}, rounds=[])
            with tempfile.TemporaryDirectory(prefix='sources-', dir=a.work.resolve()) as tmp:
                measure(case, bins, fixture, orders, a, Path(tmp))
            ratios = [g['samples']['cpp']['probe']['merge_ns'] / g['samples']['sdk']['probe']['merge_ns']
                      for g in case['rounds']]
            case['paired_merge_cpp_ns_over_sdk_ns'] = dict(median=median(ratios),
                cpp_wins=sum(r < 1 for r in ratios), sdk_wins=sum(r > 1 for r in ratios),
                ties=sum(r == 1 for r in ratios), pairs=len(ratios))
            case['median_ns'] = {e: {field: median(g['samples'][e]['probe'][field] for g in case['rounds'])
                for field in ('insert_ns', 'merge_ns') if field != 'insert_ns' or not a.same_input}
                for e in ('sdk', 'cpp')}
            data['cases'].append(case)
        require(sha(fixture) == info['sha256'], 'fixture changed during run')
    require(data['binaries'] == {e: sha(p) for e, p in bins.items()}, 'probe binary changed during run')
    data['complete'] = True
    with a.output.open('x') as f:
        json.dump(data, f, separators=(',', ':'))
        f.write('\n')


if __name__ == '__main__':
    main()
