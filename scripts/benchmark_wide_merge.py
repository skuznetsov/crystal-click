#!/usr/bin/env python3
"""Collect and replay matched, end-to-end embedded and native part merges."""
import argparse
import csv
import gzip
import hashlib
import json
from pathlib import Path
import os
import platform
import time
import statistics
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BASELINE = '6ac074fd8bc2624f8175adff1643b946e16a7b3b'
BASELINE_DIGEST = 'f532bf183ef3827ab76239c12194b901081d38acf773452b054e4cba2dc889d6'
CH = '5990dbacadd0f1d4cfbc52e5301140dd274fb90a'
HOSTS = {'linux-x86_64', 'linux-arm64', 'macos-arm64'}
CASES = [(s, 2, 0) for s in ('disjoint', 'partial', 'interleaved')] + [
    (s, 4, r) for s in ('disjoint', 'partial', 'interleaved') for r in (0, 1, 2, 4)]
ROWS = 32768
RUNS = 3
REPEATS = 2
OUT = ROOT / 'benchmarks' / 'mergetree_types'


def require(condition, error):
    if not condition:
        raise ValueError(error)


def digest(file):
    h = hashlib.sha256()
    with file.open('rb') as f:
        for block in iter(lambda: f.read(2**20), b''):
            h.update(block)
    return h.hexdigest()


def tree_digest(base, extras=()):
    h = hashlib.sha256()
    for p in sorted(list((base / 'src').rglob('*.cr')) + list(extras)):
        h.update((str(p.relative_to(base)) + '\0' + digest(p)).encode())
    return h.hexdigest()


def sources():
    return tree_digest(ROOT, [Path(__file__).resolve(),
            ROOT / 'benchmarks/mergetree_merge.cr', ROOT / 'benchmarks/mergetree_merge_large.cr',
            ROOT / 'benchmarks/clickhouse_read_rows/wide_merge.cpp', ROOT / 'scripts/wide_merge_build.py'])


def engines(parts):
    return ['legacy', 'sdk', 'cpp'] if parts == 2 else ['sdk', 'cpp']


def check_sample(row, parts, readers, engine):
    t0, t1 = row['start_ns'], row['end_ns']
    require(0 < t0 < t1 and row['merge_ns'] == t1 - t0, 'bad merge interval')
    require(row['rows'] == parts * ROWS and min(row['input_bytes'], row['output_bytes']) > 0, 'bad geometry')
    require(len(row['readers']) == readers, 'missing reader')
    if engine == 'cpp':
        require(row['visible_parts'] == 1, 'unexpected native active set')
        require(0 <= row['reader_overlap_ns'] <= row['merge_ns'] and
                0 <= row['max_concurrent_readers'] <= readers, 'impossible native overlap')
        # The native sweep counts time with at least two active intervals.
        require((row['max_concurrent_readers'] >= 2) == (row['reader_overlap_ns'] > 0),
                'inconsistent native overlap')
        if any(w['scans'] for w in row['readers']):
            require(row['max_concurrent_readers'] > 0, 'missing native overlap')
    for w in row['readers']:
        require(w['idle_ns'] >= 20_000_000 and w['idle_scans'] > 0, 'no idle control')
        if w['scans']:
            require(w['scans'] > 0 and t0 <= w['first_ns'] < w['last_ns'] <= t1, 'reader outside merge')
        else:
            require(w['first_ns'] == w['last_ns'] == 0, 'invalid empty interval')


def check_host(run, check_source=True):
    require(run['host'] in HOSTS and run['previous'] == BASELINE and run['native'] == CH, 'identity')
    require(run['build']['revision'] == CH and run['build']['binary'] == run['binaries']['cpp'] and
            run['baseline_digest'] == BASELINE_DIGEST, 'build identity')
    require(set(run['binaries']) == {'sdk', 'legacy', 'cpp'} and
            len(set(run['binaries'].values())) == 3, 'missing or reused executable')
    if check_source:
        require(run['build']['harness'] == harness_hash(), 'harness drift')
        require(run['source'] == sources(), 'source drift')
    expected = {(s, p, r, e, i) for s, p, r in CASES for e in engines(p) for i in range(REPEATS)}
    for batch in run['batches']:
        s, p, r, e, i = batch['id']
        require((s, p, r, e, i) in expected and batch['rss_bytes'] > 0, 'duplicate or unknown case, missing RSS')
        expected.remove((s, p, r, e, i))
        require(len(batch['samples']) == RUNS + 1, 'missing warmup or repetitions')
        for row in batch['samples']:
            check_sample(row, p, r, e)
    require(not expected, 'incomplete host')


def timed_process(command, timeout=180):
    # wait4 reports the individual child high-water mark, including setup and
    # the correctness oracle. RUSAGE_CHILDREN would mix earlier repetitions.
    with tempfile.TemporaryFile() as output, subprocess.Popen(command, stdout=output) as proc:
        deadline = time.monotonic() + timeout
        while True:
            pid, status, stats = os.wait4(proc.pid, os.WNOHANG)
            if pid:
                proc.returncode = os.waitstatus_to_exitcode(status)
                if proc.returncode:
                    raise subprocess.CalledProcessError(proc.returncode, command)
                break
            if time.monotonic() > deadline:
                proc.kill()
                raise subprocess.TimeoutExpired(command, timeout)
            time.sleep(0.02)
        output.seek(0)
        return output.read(), stats.ru_maxrss * (1 if platform.system() == 'Darwin' else 1024)


def harness_hash():
    text = (ROOT / 'benchmarks/clickhouse_read_rows/wide_merge.cpp').read_text()
    return hashlib.sha256(json.dumps(text, separators=(',', ':')).encode()).hexdigest()


def collect(args):
    machine = platform.machine().replace('aarch64', 'arm64')
    host = platform.system().lower().replace('darwin', 'macos') + '-' + machine
    require(host in HOSTS, 'unsupported host')
    binaries = {k: getattr(args, k).resolve(strict=True) for k in ('legacy', 'sdk', 'cpp')}
    require(tree_digest(ROOT / 'build/merges/legacy') == BASELINE_DIGEST, 'wrong baseline tree')
    native = json.loads((binaries['cpp'].parent / 'build.json').read_text())
    require(native['revision'] == CH and native['harness'] == harness_hash() and
            native['binary'] == digest(binaries['cpp']), 'wrong native build')
    run = dict(host=host, build=native, baseline_digest=BASELINE_DIGEST, previous=BASELINE, native=CH, source=sources(),
               binaries={k: digest(v) for k, v in binaries.items()}, batches=[])
    for series in range(REPEATS):
        for shape, parts, readers in (CASES if series == 0 else reversed(CASES)):
            choices = engines(parts)
            for engine in (choices if series == 0 else reversed(choices)):
                case = [shape, parts, readers, engine, series]
                samples, peaks = [], []
                for _ in range(RUNS + 1):
                    with tempfile.TemporaryDirectory(dir=args.work) as folder:
                        output, rss = timed_process([binaries[engine], Path(folder) / 'fresh', shape,
                                                     str(parts), str(ROWS), str(readers), '1'])
                    row = json.loads(output)
                    check_sample(row, parts, readers, engine)
                    samples.append(row)
                    peaks.append(rss)
                run['batches'].append(dict(id=case, samples=samples, rss_bytes=max(peaks)))
                print(case, [round(r['merge_ns'] / 1e6, 2) for r in samples], flush=True)
                args.output.write_text(json.dumps(run))
    check_host(run)


def summarize(run):
    median = statistics.median
    for shape, parts, readers in CASES:
        for engine in engines(parts):
            data = [sample for b in run['batches'] if b['id'][:4] == [shape, parts, readers, engine]
                    for sample in b['samples'][1:]]
            rate = lambda row: sum(w['scans'] for w in row['readers']) * ROWS * 1000 / row['merge_ns']
            idle = lambda row: sum(w['idle_scans'] * ROWS * 1000 / w['idle_ns'] for w in row['readers'])
            yield dict(host=run['host'], shape=shape, parts=parts, rows_per_part=ROWS, readers=readers,
                       engine=engine, samples=len(data), logical_bytes=parts * ROWS * 24,
                       max_process_rss_bytes=max(b['rss_bytes'] for b in run['batches']
                                                 if b['id'][:4] == [shape, parts, readers, engine]),
                       merge_ms=round(median(r['merge_ns'] for r in data) / 1e6, 4),
                       merge_mrows_s=round(median(r['rows'] * 1000 / r['merge_ns'] for r in data), 3),
                       input_bytes=median(r['input_bytes'] for r in data),
                       output_bytes=median(r['output_bytes'] for r in data),
                       idle_mrows_s=round(median(map(idle, data)), 3) if readers else '',
                       busy_mrows_s=round(median(map(rate, data)), 3) if readers else '',
                       overlap_workers=sum(w['scans'] > 0 for r in data for w in r['readers']),
                       total_workers=len(data) * readers)


def report(args):
    archive, summary = OUT / 'wide-merge.json.gz', OUT / 'wide-merge.csv'
    if args.import_dir:
        runs = [json.loads((args.import_dir / (host + '.json')).read_text()) for host in sorted(HOSTS)]
    else:
        runs = json.loads(gzip.decompress(archive.read_bytes()))
    require(len(runs) == len(HOSTS) and {r['host'] for r in runs} == HOSTS, 'missing host')
    require(len({r['source'] for r in runs}) == 1, 'mismatched builds')
    for run in runs:
        check_host(run, args.check_source or args.import_dir)
    data = [row for run in runs for row in summarize(run)]
    import io
    stream = io.StringIO()
    writer = csv.DictWriter(stream, fieldnames=list(data[0]), lineterminator='\n')
    writer.writeheader()
    writer.writerows(data)
    if args.import_dir:
        archive.write_bytes(gzip.compress(json.dumps(runs, sort_keys=True).encode(), mtime=0))
        summary.write_text(stream.getvalue())
    else:
        require(summary.read_text() == stream.getvalue(), 'summary disagrees with measurements')
    print(len(data), 'cells,', sum(r['samples'] for r in data), 'merges,',
          sum(r['overlap_workers'] for r in data), 'of', sum(r['total_workers'] for r in data),
          'workers completed a verified scan entirely inside the merge')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ('legacy', 'sdk', 'cpp', 'work', 'output', 'import-dir'):
        parser.add_argument('--' + key, type=Path)
    parser.add_argument('--check-source', action='store_true')
    options = parser.parse_args()
    if options.output:
        collect(options)
    else:
        report(options)
