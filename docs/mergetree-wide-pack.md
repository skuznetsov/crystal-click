# Wide part packing, writes and parallel reads

This archive measures the packing change at `6ac074f`. It predates the
subsequent optimizations to staged UInt64 readback and file hashing.

**Packing repeated UInt64 values sped up both writing and reading.**
Full CrystalClick writes improved by 1.10–1.47× on three hosts. At the
highest reader counts the SDK read the new parts 1.47–1.85× as fast
as the old ones. Native ClickHouse 27.1 still wrote parts faster in
71 of 72 paired rounds.

The C++ reader gained even more from the smaller file. Given the same
packed SDK part, it led at every reader count by median throughput.
With each reader on its own writer's part, CrystalClick led on EPYC
and Graviton5. On M2 Max it was near parity at four readers and behind
at eight.

[Write measurements](../benchmarks/mergetree_types/wide-pack-writes.csv) ·
[All reader counts and layouts](../benchmarks/mergetree_types/wide-pack.csv) ·
[Paired observations](../benchmarks/mergetree_types/wide-pack.json.gz) ·
[Reproduce](#reproduce)

## What changed on disk

Both `write_uint64_pair` and `write_uint64_typed_pair` with a UInt64
payload copy each granule to owned little-endian storage. On little-endian
hosts this is a bulk copy. The encoder samples for repetitions and
uses an 8,192-entry table of positions for inputs from 4 KiB through
4 MiB. A four-byte hash only nominates a candidate. The encoder checks
eight bytes before extending it, limits the backward distance to 65,535
bytes and leaves at least five final literals. It keeps the original
literal encoding when the sample misses, the size is out of range or the
result would not shrink. The sample can miss compressible inputs.

The timing comparison uses the typed API. Each part contains 65,536
ordered pairs, a single data mark and a terminal mark. The key is
`pk = i`. The periodic value is `v = i % 251`. The entropy control
uses deterministic high-entropy UInt64 bytes. All writers produced
LZ4 frames and uncompressed adaptive marks. Stream digests and sizes
agreed across both series and all three hosts for each input and layout.

| Writer | Key bytes | Periodic v bytes | Periodic part bytes | Entropy v bytes | Entropy part bytes |
|:---|---:|---:|---:|---:|---:|
| Previous SDK | 526,370 | 526,370 | 1,053,414 | 526,370 | 1,053,414 |
| Current SDK | 526,370 | 4,096 | 531,139 | 526,370 | 1,053,414 |
| ClickHouse 27.1 | 262,622 | 10,332 | 273,927 | 526,552 | 790,144 |

The periodic value stream shrank by 128.5×. The full part shrank by
1.98× because the sequential key stayed literal. The key alone accounts
for 99% of the new SDK part and exceeds the size of the entire native
periodic part. Part size sums file lengths including metadata.

An exploratory M2 Max build lowered the minimum match from eight to
four bytes, with the equality check using the same shorter length. It
reduced the key to 262,211 bytes. Across eight alternating batches per
build the median of the full periodic write medians rose from 2.80 to
5.05 ms. The measured writer keeps the eight-byte threshold. This
separate local experiment is outside the three-host archive.

## Full part writes

Times are p50 / p95 in milliseconds, pooled over 144 calls per cell.
The last two columns divide the reference time by the current SDK
time. Each ratio is the median of 12 paired batch-median ratios.
Higher than 1 means faster SDK writes relative to that reference.

| Host | Values | Previous SDK | Current SDK | ClickHouse | vs previous | vs ClickHouse |
|:---|:---|---:|---:|---:|---:|---:|
| EPYC | Periodic | 3.061 / 3.953 | 2.803 / 3.672 | 1.438 / 1.531 | 1.10× | 0.50× |
| EPYC | Entropy | 3.106 / 4.062 | 2.585 / 3.441 | 1.629 / 1.700 | 1.25× | 0.62× |
| M2 Max | Periodic | 3.338 / 3.886 | 2.458 / 2.940 | 1.471 / 1.870 | 1.32× | 0.59× |
| M2 Max | Entropy | 3.263 / 4.079 | 2.761 / 3.512 | 1.590 / 1.978 | 1.17× | 0.57× |
| Graviton5 | Periodic | 1.951 / 2.311 | 1.353 / 1.728 | 1.080 / 1.184 | 1.47× | 0.83× |
| Graviton5 | Entropy | 1.928 / 2.193 | 1.490 / 1.715 | 1.217 / 1.403 | 1.31× | 0.83× |

The current SDK won 34 of 36 periodic batches and 35 of 36 entropy
batches against its predecessor. The two SDKs produced identical
key and value streams on the entropy control. The write gain includes
bulk serialization and routing the typed payload through the UInt64 writer. These measurements
do not separate their costs from the cost of finding LZ4 matches.

EPYC had the least stable periodic write gain. Its 12 batch ratios
ranged from 0.93× to 1.68×, with 10 wins and a median of 1.10×.
An earlier two-series run before a documentation-only rebuild gave
1.24× with 12 wins. That run also put the SDK at 1.22× the native
reader's throughput on their respective parts at eight readers, close
to the final 1.21×. Only the final build is included in the archive.

The [Crystal probe](../benchmarks/mergetree_wide_pack.cr) times the full
public call, including checksums, primary index, staged validation against
the original columns and exclusive publication to a fresh path. The
[native probe](../scripts/wide_pack_build.py) times
`MergeTreeDataWriter::writeTempPart`, finalization, the storage commit,
assignment of `all_1_1_0`, `renameTempPartAndAdd`, transaction commit
and cache prewarming. Both start with prepared columns. Context creation,
empty native table setup and independent checks of published files are
outside the timers. ClickHouse uses its own validation policy without
the SDK's extra staged column readback. The comparison excludes SQL
ingestion, sink deduplication, PartLog and background merges. It does
not establish equivalent crash durability.

## Parallel reads with one publisher

Throughput is in **billions of verified rows per second**. Every worker
repeats a hot scan of `v`. SDK before and after use the same reader on
the previous and current SDK layouts. C++ packed reads the current SDK
layout. C++ native reads the ClickHouse layout. The two ratios divide
current SDK throughput by those C++ rates in matching rounds. Wins
count rounds where the SDK led with each reader on its own layout.
Ratios are medians of paired ratios and can differ from ratios of
column medians.

### Periodic values

| Host | Readers | SDK before → after | Gain | C++ packed | C++ native | Same bytes | Own layouts | Own wins |
|:---|---:|---:|---:|---:|---:|---:|---:|---:|
| EPYC | 1 | 1.04 → 2.01 | 1.93× | 2.91 | 1.71 | 0.69× | 1.18× | 12/12 |
| EPYC | 2 | 2.08 → 4.01 | 1.92× | 5.73 | 3.38 | 0.70× | 1.19× | 12/12 |
| EPYC | 4 | 4.17 → 7.98 | 1.91× | 10.87 | 6.61 | 0.73× | 1.20× | 12/12 |
| EPYC | 8 | 8.29 → 15.33 | 1.85× | 18.62 | 12.90 | 0.86× | 1.21× | 10/12 |
| M2 Max | 1 | 1.18 → 2.33 | 2.00× | 2.52 | 1.87 | 0.93× | 1.25× | 12/12 |
| M2 Max | 2 | 2.27 → 4.31 | 1.91× | 4.89 | 3.57 | 0.88× | 1.21× | 12/12 |
| M2 Max | 4 | 4.14 → 6.92 | 1.67× | 9.51 | 6.93 | 0.73× | 1.00× | 5/12 |
| M2 Max | 8 | 6.67 → 9.82 | 1.47× | 16.28 | 11.50 | 0.65× | 0.89× | 3/12 |
| Graviton5 | 1 | 1.28 → 2.23 | 1.77× | 2.46 | 1.89 | 0.91× | 1.19× | 12/12 |
| Graviton5 | 2 | 2.15 → 3.77 | 1.76× | 4.02 | 3.08 | 0.92× | 1.22× | 12/12 |
| Graviton5 | 4 | 2.31 → 3.99 | 1.75× | 4.19 | 3.21 | 0.95× | 1.24× | 12/12 |

- **EPYC** reached 15.33 billion rows/s with eight readers. The SDK
  won 10/12 on each engine's own layout and 4/12 on the same packed
  part. On the latter, the median call was 21.41 µs for the SDK vs
  14.60 µs for C++. The slowest worker's p95 was 21.85 vs 27.09 µs.
- **M2 Max** had the largest gap between typical calls and the tail
  on this layout. With eight readers on the packed part the median call
  was 27.25 vs 14.00 µs and the slowest worker's p95 was 75.50 vs
  29.00 µs.
  With each reader on its own layout the SDK ratio at eight was
  0.88× in the first series and 0.89× on repeat.
- **Graviton5** gained little from the last two readers on a shared
  two-vCPU T9g.medium. Two readers already delivered 94% of the
  four-reader SDK rate. At four the two median calls on the packed
  part were close at 13.72 vs 13.67 µs. The ratio against C++ on its
  native layout was 1.23× and 1.25× in the two series.

On the previous SDK part C++ recorded five file-descriptor reads per
scan. On the new periodic part it recorded zero and processed one
compressed block. On its own periodic part it recorded zero and
processed eight blocks. These are buffered operations. The counters
do not measure physical disk traffic. The packed column also fits the
[SDK frame cache](mergetree-wide-hot.md) with 128 KiB encoded and
1 MiB decoded limits. Source, checksum and encoded-byte checks remain
in place. At the largest reader counts C++ improved 3.18×, 5.07× and
3.06× respectively on moving from previous to current SDK parts. The
observations do not isolate the contribution of each mechanism.

### High-entropy control

| Host | Readers | SDK before → after | Gain | C++ packed | C++ native | Same bytes | Own layouts |
|:---|---:|---:|---:|---:|---:|---:|---:|
| EPYC | 8 | 8.30 → 8.32 | 1.00× | 5.58 | 6.09 | 1.49× | 1.36× |
| M2 Max | 8 | 6.45 → 6.78 | 1.05× | 3.01 | 3.47 | 2.04× | 1.91× |
| Graviton5 | 4 | 2.28 → 2.30 | 1.02× | 1.39 | 1.49 | 1.65× | 1.51× |

With identical SDK stream bytes the before/after ratios cluster around
one. Small differences reflect run variation. All three layouts gave
five C++ descriptor reads per scan. This control limits the claim of
faster reading to data for which the layout actually changed.

## Measurement and checks

- Two series each used all six permutations of writer and layout order.
  Case order, reader counts and which reader ran first were balanced.
  For each writer batch a fresh process performed three warm-ups and
  12 measured calls. There were 2,592 timed full writes in 72 paired
  rounds. The driver checked both streams and marks of every output,
  checked representative keys in order and used both readers to check
  the value bytes. The old periodic part matched the
  [earlier study](mergetree-wide-scale.md) by full manifest.
- The reader experiment held the publisher fixed across all layouts.
  A separate current SDK process published immutable generations,
  changing the final value and pausing 6 ms between calls. Timed readers
  stayed on one immutable snapshot. All 1,584 groups saw at least one
  complete write inside the interval shared by all workers. In total
  20,989 publications finished in those intervals. Both readers then
  reopened and verified the latest such generation. This checks
  publication and explicit reopen. It excludes live switching by
  existing readers and simultaneous competition between two writers.
- Each worker retained its own reader and destination across 24 warm-ups
  and 2,048 measured scans. The C++ `readRows` loop used a warm MarkCache
  and recorded zero measured cache lookups or loads. Wall time runs
  from the first worker's start to the last worker's finish and includes
  byte verification on every pass. Call times exclude that verification.
  Each group contributes its median worker p50 and maximum worker p95.
  The report takes medians across groups. The 792 paired rounds used
  5,328 workers for 10,911,744 measured scans. These are repeated rows
  from one hot mark. They do not represent a partitioned scan or an
  end-to-end Cloud query.
- Across the six host runs the readers rejected 144 negative
  controls in total covering an altered payload and a wrong final reference byte.
  Separate checks used ClickHouse local 27.1.1.2425 to attach both SDK
  writers' 65,555-row parts, check all ordered pairs, seek across mark
  boundaries and run `CHECK TABLE`. An additional local differential
  run decoded 514 inputs with the SDK and ClickHouse's bundled liblz4,
  including lengths around both size cutoffs and match distances near
  65,535. Every input round-tripped and 392 frames shrank.
- Crystal 1.22.3 release builds used the baseline at `36c382d` and
  the current SDK source digest recorded in the archive. Native Release
  libraries came from ClickHouse 27.1.1.1 at
  `5990dbacadd0f1d4cfbc52e5301140dd274fb90a`. Linux x86-64 used AMD
  EPYC 9R14 with CPUs 8–15 for readers and CPU 16 for writes. macOS
  ARM64 used Apple M2 Max under shared scheduling. Linux ARM64 used a
  shared Graviton5 T9g.medium with CPUs 0–1 for all processes. Its
  low-priority benchmark scope peaked at 283 and 306 MiB with a 512 MiB
  limit, swap disabled for that scope and zero OOM events. Host-wide
  swap-in counters advanced. Four readers plus a writer oversubscribe
  this machine. Small margins and tails on shared hosts warrant caution.

## Reproduce

Replay the [report](../scripts/report_wide_pack.py) from the repository
root. It checks the recorded sources, writer batches, reader intervals,
verification counts, generation identities and both CSVs. The archive
stores per-worker summaries and ordered timing digests. Per-scan streams
stay in the measurement directories. Import recomputes summaries and
digests from these streams. A later checkout can replay the historical
observations without `--check-source`. Remeasure after changing builds,
hardware, granularity, inputs, checks, pacing or reader lifetimes.

```sh
python3 -B scripts/report_wide_pack.py --check --check-source
python3 -B scripts/test_mergetree_types_pack.py
crystal spec spec/wide_lz4_numeric_packing_spec.cr
```

Set `S9_CLICKHOUSE` to an official ClickHouse executable to include
the optional multi-mark attach test with Crystal installed. To collect
new timings, start with a clean [Release Ninja tree](mergetree-wide-first-use.md#reproduce)
for each target. Set `CH_SRC` and `CH_BUILD` to the source and build
directories. Set `host` to `linux-x86_64`, `macos-arm64` or `linux-arm64`.
The specified CPU sets must be available. Use a fresh directory and Bash.

```bash
set -euo pipefail
out="$PWD/build/pack-new"
mkdir -p "$out"/{legacy-src,results,repeat}
git archive 36c382d446928e3e4da579a583d423ffc2336ffd src | tar xf - -C "$out/legacy-src"
stdlib=$(crystal env CRYSTAL_PATH)
cp benchmarks/mergetree_wide_pack.cr "$out/legacy-src/probe.cr"
(
  cd "$out/legacy-src"
  CRYSTAL_PATH="$PWD/src:$stdlib" crystal build --release probe.cr -o "$out/legacy"
)
export CRYSTAL_PATH="$PWD/src:$stdlib"
crystal build --release benchmarks/mergetree_wide_pack.cr -o "$out/packed"
crystal build --release benchmarks/mergetree_wide_scale.cr -o "$out/sdk"
crystal build --release benchmarks/mergetree_wide_scale_writer.cr -o "$out/writer"
python3 -B scripts/wide_scale_build.py --clickhouse "$CH_SRC" \
  --build-dir "$CH_BUILD" --output "$out/cpp"
python3 -B scripts/wide_pack_build.py --clickhouse "$CH_SRC" \
  --build-dir "$CH_BUILD" --output "$out/native"
for series in results repeat; do
  python3 -B scripts/benchmark_wide_pack.py --host "$host" \
    --legacy "$out/legacy" --packed "$out/packed" --writer "$out/writer" \
    --sdk "$out/sdk" --cpp-dir "$out/cpp" --native-dir "$out/native" \
    --work "$out/work" --output "$out/$series/pack-$host.json"
done
```

For the measured Graviton builds the x86-64 builder used the
[ClickHouse ARM toolchain](mergetree-wide-hot.md#reproduce) and added
`--cross-compile --target aarch64-linux-gnu` to the Crystal builds.
Link the resulting objects with the emitted libraries on ARM64. Run
the [driver](../scripts/benchmark_wide_pack.py) there under
`systemd-run --user --scope --quiet -p MemoryMax=512M -p MemorySwapMax=0 nice -n 10`.
Use `--pilot` with a separate output path for a short preflight.
Collect each host's JSON and matching `.samples.gz` files in the
corresponding series directory on the reporting machine. Import
replaces the tracked archive and CSVs.

```sh
python3 -B scripts/report_wide_pack.py --import-dir build/pack-new
python3 -B scripts/report_wide_pack.py --check --check-source --samples-dir build/pack-new
```
