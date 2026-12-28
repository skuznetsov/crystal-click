#!/usr/bin/env python3
"""Repeat two warmed key scans on each producer's exact first part."""

import argparse
import json
from pathlib import Path
from statistics import median
import random
import struct
import subprocess
import tempfile
from benchmark_wide_merge_datasets import require, sha, tree_hash, invoke
from prepare_wide_merge_datasets import decode


def run(a):
    bins = {'sdk': a.reader.resolve(strict=True), 'cpp': a.cpp.resolve(strict=True)}
    digests = {e: sha(p) for e, p in bins.items()}
    rng = random.Random(99818)
    result = dict(binaries=digests, cases=[])
    for saved in sorted(a.retained):
        record = json.loads(saved.read_text())
        (case,) = record['cases']
        name = case['name']
        n = case['data']['rows_per_part']
        fixture = (a.data / case['fixture']).resolve()
        require(sha(fixture) == case['data']['sha256'], 'fixture drift')
        raw = decode((a.data / (name + '.rowbinary')).read_bytes(), 4 * n)
        with tempfile.TemporaryDirectory(dir=a.work) as tmp:
            root = Path(tmp).resolve()
            oracle = root / 'oracle'
            oracle.write_bytes(b''.join(struct.pack('<Q', k) for k in sorted(k for k, v in raw[:n])))
            for producer in ('sdk', 'cpp'):
                src = Path(case['rounds'][0]['samples'][producer]['retained_root'])
                (first,) = (p for p in src.rglob('all_1_1_0') if (p / 'checksums.txt').is_file())
                tree = case['files'][producer][first.name]['tree']
                require(tree_hash(first) == tree, 'wrong retained part')

                def pair(order):
                    sample = {}
                    for e in order:
                        with tempfile.TemporaryDirectory(dir=root) as t:
                            if e == 'sdk':
                                proc = subprocess.run(
                                    [bins[e], first, oracle], capture_output=True, text=True, timeout=60
                                )
                                require(proc.returncode == 0, proc.stderr[:500])
                                workers = json.loads(proc.stdout)
                                require(
                                    len(workers) == 2
                                    and abs(workers[0]['start_ns'] - workers[1]['start_ns']) < 20000000,
                                    'overlap',
                                )
                            else:
                                m = invoke(bins[e], e, fixture, n, 2, Path(t) / 'cpp', first.parent)
                                require(m['files'][first.name]['tree'] == tree, 'native source differs')
                                workers = [
                                    dict(idle_scans=w['idle_scans'], idle_ns=w['idle_ns'])
                                    for w in m['probe']['readers']
                                ]
                            require(
                                all(w['idle_ns'] >= 20000000 and w['idle_scans'] > 0 for w in workers), 'idle'
                            )
                            sample[e] = workers
                    return dict(order=order, sample=sample)

                warmup = pair(('cpp', 'sdk'))
                orders = [('sdk', 'cpp'), ('cpp', 'sdk')] * 12
                rng.shuffle(orders)
                pairs = [pair(o) for o in orders]
                require(tree_hash(first) == tree, 'input changed')
                result['cases'].append(
                    dict(name=name, producer=producer, tree=tree, rows=n, warmup=warmup, pairs=pairs)
                )
                print(name, producer, stats(result['cases'][-1]), flush=True)
    require(digests == {e: sha(p) for e, p in bins.items()}, 'binary drift')
    with a.output.open('x') as f:
        json.dump(result, f)


def stats(c):
    def rate(g, e):
        return sum(w['idle_scans'] * c['rows'] * 1000 / w['idle_ns'] for w in g['sample'][e])

    sdk, cpp = ([rate(g, e) for g in c['pairs']] for e in ('sdk', 'cpp'))
    ratios = [x / y for x, y in zip(sdk, cpp)]
    return dict(sdk=median(sdk), cpp=median(cpp), ratio=median(ratios), wins=sum(x > 1 for x in ratios))


if __name__ == '__main__':
    p = argparse.ArgumentParser(description=__doc__)
    for key in ('reader', 'cpp', 'data', 'work', 'output'):
        p.add_argument('--' + key, type=Path, required=True)
    p.add_argument('retained', type=Path, nargs='+')
    run(p.parse_args())
