# WidePart open, MarkCache and LZ4

[Measured results](#measured-results) · [CSV](../benchmarks/mergetree_types/wide-first-use.csv) ·
[Raw samples](../benchmarks/mergetree_types/wide-first-use.json.gz) · [Reproduce](#reproduce)

**A verified mark-cache hit removes much of the first-read difference.**
On one 65,536-row UInt64 mark, Linux x86-64 with ClickHouse 27.1 took
67.90 µs with no cache and 51.89 µs with a hit. The macOS arm64 medians
were 68.08 and 47.00 µs. Hits won all 12 rounds on both machines, even
with reader preparation included. An empty cache was slightly slower
than no cache in all four host and version comparisons.

Two changes to LZ4 match copying reduced **warm-cache C++ read time**
from 51.47 to 48.18 µs on Linux and from 46.69 to 38.79 µs on macOS.
These numbers come from a separate four-way experiment with its own
stock control. The changes exist only in generated benchmark objects.

**The SDK change reduces the cost of opening a path.** For UInt64,
`WidePart.open_primitive_numeric_columns` fell from 121.39 to 106.56 µs
on Linux and from 149.42 to 141.35 µs on macOS. This includes metadata
validation and mark parsing. The read itself still takes about 39–41 µs.
Opening and reading together costs 146.36 and 188.23 µs respectively.
The C++ harness starts with an attached, loaded part. Its preparation
plus cached read took 67.40 and 49.88 µs. Keep that difference in
starting state visible when choosing what to optimize.

## What changes on open

The [same release probe](../benchmarks/mergetree_wide_ownership.cr)
opens an immutable directory on every iteration. The baseline uses the
SDK at `c940849546549490f91f5df368fabb4f0529e4dc`. The candidate combines
the following changes, so the timings measure their **joint** effect.

- Inspect each plain and hashed `.bin`, `.mrk2` and `.cmrk2` candidate
  once without following links. Reuse that result for file type and
  symlink checks. Still reject dangling alternatives, partial pairs,
  ambiguous streams and unsupported extensions.
- Reuse the non-following metadata lookup for file size. Check the
  last LF byte directly and build stream prefixes once per directory
  scan. No stored metadata or slice escapes into a cross-open cache.

The same limits, checksums, preallocated typed output and fresh
RowBinary sink apply in both builds. This assumes immutable snapshots.
A separate check followed by a read cannot protect against concurrent
file replacement. Open p50 improved on all ten numeric types per host.
Linux won all 120 paired rounds. Mac UInt32 won only 6 of 12, and Mac
Float32 open p95 rose from 208.12 to 217.17 µs. For Mac UInt64 the
open-plus-read win count was 8 of 12. Whole-iteration allocation counts
include the output sink. They do not isolate the allocations of open.

## How to tell a hit from a miss

The [previous phase study](mergetree-wide-phases.md) included synchronous
lazy mark loading inside `estimateMarkRangeBytes`. The new
[harness](../scripts/wide_cache_build.py) changes the cache supplied to
a fresh reader on every scan. The original executable is an independent
control for harness overhead. The other three modes share one executable.
Snapshots of thread ProfileEvents surround preparation and reading,
outside both timers. No allocation or phase timers run inside the reader.

| Mode | Before a scan | Hits | Misses | Loaded mark files |
|---|---|---:|---:|---:|
| Null | No cache supplied | 0 | 0 | 1 |
| Miss | Clear the 64 MiB LRU outside the timer | 0 | 1 | 1 |
| Hit | Reuse the process cache after its first miss | 1 | 0 | 0 |

Passing a cache pointer alone failed to populate it in a pilot. With
`save_marks_in_cache` false the [27.1 loader](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/MergeTreeMarksLoader.cpp#L434-L453)
does a lookup without metrics and loads on a miss. Enabling insertion
uses `getOrSet`. The [runner](../scripts/benchmark_wide_first_use.py)
checks the first miss and every subsequent scan. A miss here means a
mark-cache miss on warm OS pages. Loaded files count logical loads,
not physical disk reads. The hit comparison includes lookup cost and
all avoided mark-loading work. It cannot isolate the range arithmetic.

## Why the LZ4 gap changes

The UInt64 input cycles modulo 251. Its 10,314-byte value stream expands
into eight 64 KiB frames. [Parsing the LZ4 sequences](../scripts/profile_compact_lz4_sequences.py)
finds two distinct workloads. The percentages below use different denominators.

- **Short matches dominate dispatch.** Of 2,017 matches, 1,986 qualify
  for a short copy. Of those, 1,972 have one literal, distance eight
  and length seven. They occur in the [27.1 decoder's](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Compression/LZ4_decompress_faster.cpp#L273-L357)
  16-byte shuffle path. CrystalClick's exact decoder handles seven
  non-overlapping bytes with two bounded four-byte copies. The C++
  experiment uses one eight-byte copy for distances of at least eight
  and lengths four through eight. Its small overstore relies on the
  existing ClickHouse padding contract. Do not use it on an exact slice.
- **Long repeats dominate bytes.** Eight overlapping matches supply
  508,176 of 524,288 output bytes (96.9%). The stock large-offset loop
  copies 32 bytes per step. The Grow experiment seeds one period, then
  copies at most the initialized prefix each time, as in CrystalClick.
  Every individual copy is disjoint. This branch requires a positive
  distance below the match length and a length of at least 1,024 bytes.
  This threshold is an experimental choice.

[Four versions of the same source](../scripts/benchmark_wide_match_copy.py)
test stock, Short, Grow and Both. Each version is compiled using the
27.1 Release build's commands and linked before the static archives.
All four readers must show cache hits and checked results. The
[standalone experiment](../scripts/wide_lz4_compare.py) adds the bundled
LZ4 library and both Crystal paths. For UInt64 on Linux, stock took
24.483 µs, Both 18.139 µs and Crystal exact 17.910 µs. On the Mac,
Both took 14.633 µs versus 15.955 µs for Crystal exact. The padded
Crystal control was slower on both hosts. The checked full-frame SDK
read uses the exact path.

The two changes account for most of the isolated gap on this input.
They do not establish a universal decoder ranking. On Linux, Short
alone increased p50 on all seven narrower types, which have zero to
three eligible matches. Branch and code layout effects remain possible.
Grow alone saved 3.63 µs in isolated Linux UInt64 decoding but only
0.33 µs in the linked reader. The standalone executable uses the host
runtime with ClickHouse decoder objects, separate frame buffers and
different call boundaries. The linked reader uses the ClickHouse link
command and actual column storage. The experiment does not separate
runtime `memcpy`, layout, alignment and cache effects. Compare each
intervention with its own stock arm. Avoid adding independently measured
median differences.

## Measurement and server checks

The 2026-12-27 runs used the [pinned builds](mergetree-wide-rowbinary.md#builds-and-scope).
Linux x86-64 used AMD EPYC 9R14, Clang 22.1.8 and jemalloc for the
linked reader, CPU 8 for direct runs and CPUs 8–9 for HTTP. macOS arm64
used Apple M2 Max, Clang 23.1.8, the system allocator and shared
scheduling. The Mac 26.12 link used the prior cached Release commands
with clean replacement objects. Both SDK builds used Crystal 1.22.3
`--release`. Each host used the same files and ordered RowBinary oracles.

1. Direct ClickHouse builds were 26.12.4.1 and 27.1.1.1. The cache
   comparison covers both. The decoder interventions target 27.1 only.
   The SDK reads the same files once per host and type, independently
   of server version. There is one worker and one data mark. Each of
   12 rounds starts a fresh process per arm, with 12 warmups followed
   by 48 retained scans. Two arms alternate. Four arms rotate a balanced
   Williams order. The 36,864 measured scans include all 20 SDK cells,
   four cache comparisons and two decoder comparisons. Each arm also had
   to reject a bad checksum and an incorrect oracle. The C++ harness
   verifies unique output storage and three RowBinary writers. Read
   time excludes writing. Preparation plus read is summed per scan.
2. The [C++](../benchmarks/wide_lz4_decode.cpp) and
   [Crystal](../benchmarks/wide_lz4_decode.cr) isolated probes use only
   the checked value stream. Each batch averages 1,000 full-stream
   decodes into reused memory. There are 30 batches per arm and type.
   Process order and Crystal order alternate. Five C++ arms rotate
   through a ten-order balanced design. Probes compare all bytes before
   and after timing. Frame parsing, checksum work and byte verification
   are outside this decoder-only comparison. Each C++ frame buffer includes
   the required padding. The integrated scans keep checksum verification on.
3. [Official loopback servers](../scripts/mergetree_rowbinary_server.py)
   26.12.3.7 and 27.1.1.2425 testing attached the same parts. For each
   host and build, ten types ran two warmup and six measured pairs of
   ordered RowBinary and Null queries, 240 measured pairs in all.
   A [separate four-arm SQL experiment](../scripts/benchmark_wide_server_cache.py)
   used 4 warmup and 32 retained rounds, 512 measured queries in total.
   It ran `SYSTEM DROP MARK CACHE` **only on a disposable private server**
   before each arm and primed hit arms with one untimed query. It varied
   `use_lz4_library_decompression` between 0 and 1, enabled asynchronous
   mark loading and disabled the query, condition, column, prefix and
   uncompressed caches. Each `SELECT v … ORDER BY pk FORMAT RowBinary`
   returned the expected 524,288 bytes. The query log showed two hits
   and zero loaded files, or two misses, two loaded files and four marks.
   Both read 272,812 compressed bytes across 16 blocks for `pk` and `v`.
   The table uses `X-ClickHouse-Summary.elapsed_ns`. Priming can warm
   more than marks. Query execution, ordering, serialization and both
   columns contribute. These stock servers never ran the experimental
   C++ variants.

No samples were trimmed. p50 is the median and p95 uses nearest rank.
Decoder quantiles describe batch averages. Other quantiles describe
individual scans or requests. The CSV also reports the number of lower
round medians and the median of paired savings (reference minus arm).
SQL pairs use the miss with the same decoder. SDK allocation units are
bytes per whole iteration. Read the [server notes](CLICKHOUSE_SERVER_PERFORMANCE.md)
before transferring these findings to other workloads.

## Reproduce

From the repository root, replay the published data without a server.
Omit `--check-source` for a historical snapshot after changing the SDK.
Add `--fixtures DIR` to reparse the original streams if available.

```sh
python3 -B scripts/report_wide_first_use.py --check --check-source
python3 -B -m unittest discover -s scripts -p 'test_mergetree_types*.py'
```

For fresh runs, follow the [build and fixture instructions](mergetree-wide-rowbinary.md#reproduce).
Copy the exact `parts-65536` tree, including the manifest, from Linux
to the Mac. Use clean pinned, unprofiled Release Ninja builds with
`compile_commands.json`, static libraries and no ThinLTO. The Mac build
volume must be case-sensitive. Set `CH26` and `CH27` to absolute paths
to the official binaries. Run the Bash block once on each native host
with a fresh output directory. Adjust CPU numbers for the host.

```bash
set -eo pipefail
root="$PWD/build/first-use"
out="$root/results"
fixtures="$PWD/build/wide/parts-65536"
mkdir -p "$out" "$root/base"
git archive c940849546549490f91f5df368fabb4f0529e4dc src benchmarks scripts |
  tar -xf - -C "$root/base"
(cd "$root/base" && python3 -B scripts/benchmark_wide_ownership.py build --build-dir "$root/before")
python3 -B scripts/benchmark_wide_ownership.py build --build-dir "$root/after"
host=macos-arm64
pin=()
http=()
if [ "$(uname -s)" = Linux ]; then
  host=linux-x86_64
  pin=(taskset -c 8)
  http=(taskset -c 8,9)
fi
"${pin[@]}" python3 -B scripts/benchmark_wide_first_use.py sdk \
  --before "$root/before" --after "$root/after" --expect-host "$host" \
  --fixtures "$fixtures" --output "$out/sdk-$host.json"
for v in 26.12 27.1; do
  tree="$PWD/build/wide/ch-$v"
  python3 -B scripts/wide_cache_build.py --source "$v" --clickhouse "$HOME/ch-$v" \
    --build-dir "$tree" --output "$root/cache-$v"
  "${pin[@]}" python3 -B scripts/benchmark_wide_first_use.py cache --source "$v" \
    --original "$tree/read_rows/clickhouse-read-rows" --cache "$root/cache-$v/clickhouse-read-rows" \
    --expect-host "$host" --fixtures "$fixtures" --output "$out/cache-$host-$v.json"
  if [ "$v" = 26.12 ]; then
    server=$CH26
    version=26.12.3.7
  else
    server=$CH27
    version=27.1.1.2425
  fi
  args=(--expect-host "$host" --clickhouse "$server" --expect-version "$version" --fixtures "$fixtures")
  "${http[@]}" python3 -B scripts/benchmark_wide_server_cache.py "${args[@]}" \
    --output "$out/sql-$host-$v.json"
  "${http[@]}" python3 -B scripts/mergetree_rowbinary_server.py "${args[@]}" \
    --warmups 2 --samples 6 --output "$out/http-$host-$v.json"
done
ch=(--clickhouse "$HOME/ch-27.1" --build-dir "$PWD/build/wide/ch-27.1")
python3 -B scripts/benchmark_wide_match_copy.py build "${ch[@]}" --variants "$root/variants"
"${pin[@]}" python3 -B scripts/benchmark_wide_match_copy.py run --variants "$root/variants" \
  --fixtures "$fixtures" --expect-host "$host" --output "$out/match-$host.json"
"${pin[@]}" python3 -B scripts/wide_lz4_compare.py "${ch[@]}" --label "$host" \
  --fixture-root "$fixtures" --rounds 30 --iterations 1000 --output-dir "$root/lz4-run"
cp "$root/lz4-run/results.jsonl" "$out/lz4-$host.jsonl"
```

Combine the nine files per host in one directory. Run
`python3 -B scripts/report_wide_first_use.py --summarize-dir DIR --fixtures PATH`
to print fresh tables using new executable hashes and the same checked
parts. The [report generator](../scripts/report_wide_first_use.py)
reserves `--import-dir DIR` for restoring the original baseline binaries,
manifest and measured inputs. Recheck conclusions when the source,
hardware, part geometry, cache state or workload changes.

## Measured results

All times below are **µs**. Slashes separate p50 and p95. Wins compare round medians.

### Mark cache and first read

| Host and source | Original | Null | Miss | Hit | Hit wins vs null |
|---|---:|---:|---:|---:|---:|
| Linux 26.12 | 79.33 / 96.71 | 78.87 / 93.73 | 81.07 / 98.58 | 63.49 / 80.79 | 12 of 12 |
| Linux 27.1 | 67.77 / 81.67 | 67.90 / 82.36 | 69.97 / 84.09 | 51.89 / 61.02 | 12 of 12 |
| macOS 26.12 | 68.67 / 107.08 | 68.08 / 124.08 | 68.83 / 126.08 | 49.04 / 88.46 | 12 of 12 |
| macOS 27.1 | 67.60 / 99.29 | 68.08 / 94.46 | 69.38 / 107.25 | 47.00 / 69.42 | 12 of 12 |

### Reader preparation plus read

| Host and source | Null | Miss | Hit | Hit wins vs null |
|---|---:|---:|---:|---:|
| Linux 26.12 | 94.06 / 109.05 | 96.50 / 113.95 | 78.48 / 96.05 | 12 of 12 |
| Linux 27.1 | 83.56 / 97.61 | 85.95 / 102.14 | 67.40 / 79.66 | 12 of 12 |
| macOS 26.12 | 71.31 / 138.00 | 71.98 / 139.92 | 52.12 / 98.21 | 12 of 12 |
| macOS 27.1 | 71.25 / 103.42 | 72.85 / 118.50 | 49.88 / 77.96 | 12 of 12 |

### Decoder changes inside readRows

| Host | Stock | Short | Grow | Both | Both wins vs stock |
|---|---:|---:|---:|---:|---:|
| Linux read | 51.47 / 64.80 | 49.00 / 61.56 | 51.13 / 63.97 | 48.18 / 55.21 | 12 of 12 |
| Linux prepare+read | 66.89 / 81.27 | 64.39 / 78.93 | 66.85 / 80.69 | 63.52 / 71.49 | 12 of 12 |
| macOS read | 46.69 / 64.29 | 42.12 / 62.00 | 41.88 / 62.29 | 38.79 / 59.08 | 12 of 12 |
| macOS prepare+read | 49.79 / 70.38 | 45.25 / 71.75 | 45.08 / 67.33 | 41.83 / 65.62 | 12 of 12 |

### Official server elapsed time

| Host and server | Custom miss | Custom hit | Library miss | Library hit |
|---|---:|---:|---:|---:|
| Linux 26.12 | 1744.00 / 1862.27 | 1650.07 / 1751.76 | 1949.35 / 2013.61 | 1857.92 / 1993.66 |
| Linux 27.1 | 1480.65 / 1543.94 | 1382.66 / 1455.27 | 1660.18 / 1734.31 | 1560.31 / 1641.22 |
| macOS 26.12 | 1790.88 / 2905.88 | 1570.02 / 3622.04 | 1854.58 / 4851.42 | 1551.56 / 2731.50 |
| macOS 27.1 | 1231.42 / 2428.38 | 1136.31 / 1518.00 | 1132.15 / 2000.88 | 1039.00 / 1239.21 |

### Linux WidePart open

| Type | Before | After | Open wins | Before + read | After + read |
|---|---:|---:|---:|---:|---:|
| UInt8 | 118.31 / 141.56 | 102.59 / 122.84 | 12 of 12 | 135.26 / 159.42 | 119.27 / 141.18 |
| UInt16 | 119.53 / 140.31 | 103.81 / 124.76 | 12 of 12 | 138.02 / 159.99 | 122.66 / 144.27 |
| UInt32 | 122.75 / 144.70 | 106.63 / 124.86 | 12 of 12 | 146.68 / 169.97 | 129.45 / 149.46 |
| UInt64 | 121.39 / 142.12 | 106.56 / 127.74 | 12 of 12 | 161.74 / 184.13 | 146.36 / 168.06 |
| Int8 | 117.67 / 140.63 | 102.93 / 124.10 | 12 of 12 | 134.74 / 162.07 | 119.80 / 142.09 |
| Int16 | 119.58 / 140.81 | 104.62 / 129.49 | 12 of 12 | 138.42 / 163.10 | 123.21 / 149.90 |
| Int32 | 121.64 / 143.15 | 106.43 / 125.75 | 12 of 12 | 144.88 / 166.71 | 129.19 / 149.55 |
| Int64 | 125.71 / 144.58 | 109.57 / 130.31 | 12 of 12 | 159.08 / 178.82 | 143.23 / 163.98 |
| Float32 | 123.32 / 145.03 | 107.74 / 130.63 | 12 of 12 | 146.82 / 170.89 | 130.88 / 153.77 |
| Float64 | 126.25 / 146.82 | 110.06 / 130.34 | 12 of 12 | 160.09 / 181.16 | 143.78 / 163.90 |

### macOS WidePart open

| Type | Before | After | Open wins | Before + read | After + read |
|---|---:|---:|---:|---:|---:|
| UInt8 | 164.44 / 286.92 | 151.00 / 241.88 | 9 of 12 | 191.06 / 339.50 | 177.65 / 323.29 |
| UInt16 | 157.38 / 213.17 | 146.06 / 195.17 | 11 of 12 | 186.19 / 241.54 | 174.42 / 225.92 |
| UInt32 | 168.04 / 518.12 | 156.42 / 385.04 | 6 of 12 | 200.75 / 573.29 | 191.92 / 439.92 |
| UInt64 | 149.42 / 210.29 | 141.35 / 204.88 | 12 of 12 | 194.65 / 256.21 | 188.23 / 250.38 |
| Int8 | 154.08 / 249.38 | 145.73 / 208.96 | 11 of 12 | 180.58 / 280.38 | 170.04 / 247.08 |
| Int16 | 147.19 / 188.08 | 137.44 / 173.92 | 12 of 12 | 173.48 / 221.00 | 164.98 / 201.21 |
| Int32 | 149.88 / 203.50 | 141.40 / 197.75 | 10 of 12 | 181.83 / 243.46 | 173.96 / 240.17 |
| Int64 | 152.75 / 194.08 | 139.62 / 176.17 | 12 of 12 | 195.42 / 239.83 | 180.42 / 215.62 |
| Float32 | 157.38 / 208.12 | 148.23 / 217.17 | 10 of 12 | 190.12 / 249.96 | 180.83 / 263.21 |
| Float64 | 151.10 / 204.71 | 143.19 / 188.62 | 11 of 12 | 195.75 / 250.25 | 186.35 / 234.79 |

### LZ4 match distribution

| Type | All | Short | Short bytes | Grow | Grow bytes | Output bytes |
|---|---:|---:|---:|---:|---:|---:|
| UInt8 | 1 | 0 | 0 | 1 | 65,280 | 65,536 |
| UInt16 | 2 | 0 | 0 | 2 | 130,058 | 131,072 |
| UInt32 | 5 | 0 | 0 | 4 | 258,108 | 262,144 |
| UInt64 | 2,017 | 1,986 | 13,902 | 8 | 508,176 | 524,288 |
| Int8 | 1 | 0 | 0 | 1 | 65,430 | 65,536 |
| Int16 | 2 | 0 | 0 | 2 | 130,658 | 131,072 |
| Int32 | 6 | 0 | 0 | 4 | 260,508 | 262,144 |
| Int64 | 816 | 773 | 5,411 | 8 | 517,784 | 524,288 |
| Float32 | 16 | 3 | 12 | 4 | 260,569 | 262,144 |
| Float64 | 792 | 760 | 5,270 | 8 | 517,994 | 524,288 |

### Linux isolated decoder p50

| Type | Stock | Short | Grow | Both | Library | Exact | Padded |
|---|---:|---:|---:|---:|---:|---:|---:|
| UInt8 | 2.057 | 2.107 | 0.965 | 0.920 | 1.027 | 0.980 | 2.721 |
| UInt16 | 3.142 | 3.217 | 1.917 | 1.823 | 2.038 | 1.941 | 4.304 |
| UInt32 | 5.754 | 5.913 | 3.840 | 3.636 | 4.042 | 3.865 | 8.275 |
| UInt64 | 24.483 | 22.252 | 20.852 | 18.139 | 26.340 | 17.910 | 26.855 |
| Int8 | 4.347 | 4.400 | 1.049 | 1.010 | 0.858 | 1.043 | 4.426 |
| Int16 | 4.833 | 4.936 | 2.088 | 2.003 | 1.881 | 2.073 | 5.462 |
| Int32 | 6.273 | 6.405 | 4.145 | 3.939 | 3.688 | 4.155 | 10.751 |
| Int64 | 17.403 | 16.675 | 13.451 | 12.187 | 14.358 | 12.585 | 19.806 |
| Float32 | 6.536 | 6.650 | 4.357 | 4.149 | 3.705 | 4.311 | 10.821 |
| Float64 | 17.341 | 16.571 | 13.345 | 12.075 | 13.918 | 12.261 | 21.510 |

### macOS isolated decoder p50

| Type | Stock | Short | Grow | Both | Library | Exact | Padded |
|---|---:|---:|---:|---:|---:|---:|---:|
| UInt8 | 1.512 | 1.513 | 1.021 | 1.011 | 0.911 | 0.983 | 1.746 |
| UInt16 | 2.899 | 2.876 | 1.985 | 1.968 | 2.200 | 1.968 | 3.119 |
| UInt32 | 6.424 | 6.363 | 4.956 | 4.977 | 6.433 | 5.447 | 6.649 |
| UInt64 | 20.269 | 16.837 | 18.279 | 14.633 | 16.948 | 15.955 | 17.976 |
| Int8 | 2.243 | 2.203 | 0.971 | 0.952 | 0.884 | 0.954 | 2.782 |
| Int16 | 2.962 | 2.959 | 2.035 | 2.059 | 2.380 | 1.924 | 4.089 |
| Int32 | 6.737 | 6.690 | 4.650 | 4.620 | 5.092 | 4.201 | 7.652 |
| Int64 | 15.320 | 14.239 | 14.621 | 12.770 | 12.353 | 12.963 | 15.421 |
| Float32 | 6.775 | 6.770 | 4.674 | 4.641 | 5.157 | 3.760 | 7.624 |
| Float64 | 16.382 | 15.123 | 14.201 | 12.904 | 11.950 | 13.305 | 15.579 |
