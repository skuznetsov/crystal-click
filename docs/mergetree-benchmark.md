# Reading the same MergeTree parts with ClickHouse and CrystalClick

How long does a single reader take to materialize one nested column, and
how much extra time does it take to serialize the result? This benchmark
feeds the **same ClickHouse-created Compact parts** to the server's C++
`IMergeTreeReader::readRows` implementation and CrystalClick's immutable
columnar reader. Both readers verify compressed checksums and must produce
the exact same RowBinary bytes.

For results across 120 SQL types and compositions in both Wide and Compact
parts, see the [MergeTree type matrix](mergetree-types.md).

See the [Linux x86-64 measurements](mergetree-benchmark-linux.md) for the
same experiment on AMD EPYC with ClickHouse 26.12 and 27.1 testing.

On the Apple M2 Max used here, ClickHouse's median read time was
**1.15–1.58×** CrystalClick's across the three layouts and two runs.
Including RowBinary serialization gives **1.50–2.24×**. The largest
read gap was on the short arrays with 64 marks. The largest combined
gap came from writing the longer arrays.

This is a warm-cache storage microbenchmark. It excludes SQL execution,
network transport, Native TCP, connection setup and client decoding. The
parts are small and the reader gets one request per mark. The measurements
do not establish a general speedup for ClickHouse queries.

## Check the results without a build

Download the [per-process scan timings](../benchmarks/clickhouse_read_rows/scans.csv)
or use the file in this checkout. From the repository root, run

```sh
python3 -B scripts/benchmark_mergetree.py report benchmarks/clickhouse_read_rows/scans.csv
```

Each CSV row represents one process, in launch order. Its two vectors hold
20 paired read and write times in nanoseconds. The report checks the layout
order, alternating readers, sample counts and positive durations. Recomputing
the table audits the arithmetic. Repeating the experiment below also tests
the readers, data and oracle.

## Results on macOS arm64

Each latency cell shows **p50 / p95 in microseconds per 8,192 rows**, pooled
over 20 pairs × 20 scans per reader for that layout and run. The median
averages the two middle observations. The p95 is the 380th value in sorted
order. **CH / CC** divides the unrounded ClickHouse median by the
CrystalClick median. **CC lower** counts process pairs in which CrystalClick
had the lower median. Scans in one process share state, so the 400 values
are not 400 independent replications.

**Read** materializes all marks. **Write** serializes the retained results
to RowBinary in memory. **Sum** adds the two intervals for each individual
scan before computing percentiles. It excludes the gap between timers.

### Forward order

| Layout | Phase | ClickHouse µs | CrystalClick µs | CH / CC | CC lower |
| --- | --- | --- | --- | --- | --- |
| marks4 | Read | 121.5 / 129.1 | 104.7 / 122.4 | 1.16× | 20/20 |
| marks4 | Write | 220.0 / 229.0 | 123.8 / 132.3 | 1.78× | 20/20 |
| marks4 | Sum | 342.2 / 354.1 | 227.1 / 250.2 | 1.51× | 20/20 |
| marks64 | Read | 242.2 / 251.0 | 153.0 / 188.3 | 1.58× | 20/20 |
| marks64 | Write | 233.6 / 241.7 | 122.2 / 131.1 | 1.91× | 20/20 |
| marks64 | Sum | 476.7 / 489.5 | 276.9 / 315.4 | 1.72× | 20/20 |
| dense64 | Read | 372.3 / 400.8 | 267.3 / 329.6 | 1.39× | 20/20 |
| dense64 | Write | 780.1 / 811.5 | 246.3 / 270.7 | 3.17× | 20/20 |
| dense64 | Sum | 1155.1 / 1200.5 | 515.4 / 589.0 | 2.24× | 20/20 |

### Reverse order

| Layout | Phase | ClickHouse µs | CrystalClick µs | CH / CC | CC lower |
| --- | --- | --- | --- | --- | --- |
| dense64 | Read | 364.6 / 387.1 | 267.3 / 327.6 | 1.36× | 20/20 |
| dense64 | Write | 773.6 / 804.1 | 245.0 / 264.4 | 3.16× | 20/20 |
| dense64 | Sum | 1139.2 / 1185.0 | 514.2 / 586.4 | 2.22× | 20/20 |
| marks64 | Read | 244.2 / 259.2 | 156.1 / 195.3 | 1.56× | 20/20 |
| marks64 | Write | 236.1 / 245.4 | 123.1 / 133.1 | 1.92× | 20/20 |
| marks64 | Sum | 481.2 / 496.9 | 280.2 / 324.5 | 1.72× | 20/20 |
| marks4 | Read | 121.2 / 127.9 | 105.2 / 127.2 | 1.15× | 20/20 |
| marks4 | Write | 219.2 / 226.1 | 122.4 / 131.1 | 1.79× | 20/20 |
| marks4 | Sum | 341.0 / 352.2 | 226.9 / 255.3 | 1.50× | 20/20 |

## What each reader does

* **ClickHouse.** The [C++ harness](../benchmarks/clickhouse_read_rows/read_rows.cpp)
  loads a local MergeTree part using ClickHouse's `dbms` library. It calls
  `DB::createMergeTreeReader` for `items` only. At the pinned revision the
  [factory](https://github.com/ClickHouse/ClickHouse/blob/4eee6cbf676da4861116da8b739389ae5e73c9a6/src/Storages/MergeTree/MergeTreeDataPartCompact.cpp#L82-L101)
  selects `MergeTreeReaderCompactSingleBuffer`. A fresh reader follows one
  contiguous range with continuation enabled after the first mark. It uses
  `pread`, checksums on, no prefetch and no deserialization-prefix cache.
  `scanNestedOnce` holds a column per mark. The write loop calls the type's
  default `serializeBinary` for each row and finalizes `WriteBufferFromString`.
* **CrystalClick.** The [Crystal probe](../benchmarks/compact_columnar_mark_probe.cr)
  opens a fresh reader per scan. `each_columnar_mark(immutable: true)` maps
  the part once **inside** the read interval. The caller guarantees an
  unchanged part. The marks retain their decoded storage until
  `mark.write_row_binary` finishes writing to `IO::Memory`. This run uses
  neither a mapping retained across scans nor the reusable-slab variant.
* **Boundary.** Both read intervals include result-container creation. Both
  write intervals start after allocating a sink sized to the oracle. Part
  admission, reader preparation, the explicit Crystal `GC.collect` before
  reading, oracle comparison and startup are outside the two timers.
  ClickHouse keeps the loaded part open and reports reader preparation
  separately in the JSON. Crystal checks mark counts after the read timer.
  ClickHouse checks the returned shape inside the mark loop. The different
  I/O and lifetime choices matter when interpreting a small timing gap.

## Inputs and correctness

The [generator](../scripts/generate_compact_nested_readrows_fixtures.sh)
runs the official `clickhouse local` executable in a fresh store per layout.
It creates a MergeTree table ordered by `pk UInt64` with
`items Array(Tuple(x UInt32, y Nullable(Int32)))`. Keys run from 0 to 8,191.
Each key contributes an array of the length below. For element index
`i`, `x = pk + i` and `y = i - pk`, with NULL whenever `(pk + i) % 5 = 0`.

| Layout | Positive marks × rows | Array length | LZ4 block settings, min / max bytes | RowBinary bytes |
| --- | --- | --- | --- | --- |
| marks4 | 4 × 2,048 | pk % 6 | 0 / 4,096 | 176,096 |
| marks64 | 64 × 128 | pk % 6 | 0 / 4,096 | 176,096 |
| dense64 | 64 × 128 | pk % 5 + 8 | 1,048,576 / 1,048,576 | 679,913 |

The first two layouts have identical logical data and RowBinary. More
marks also change frame boundaries and the number of reader calls.
`dense64` changes both array lengths and compression settings. It cannot
isolate either change.

1. The generator requires `CHECK TABLE` to pass, selects the active part
   and obtains a separate oracle with
   `SELECT items FROM native_items ORDER BY pk FORMAT RowBinary`. It
   checks nine pinned SHA-256 values across `data.bin`, `data.mrk4` and
   the three oracles. Both readers receive the same paths within a run.
2. Before timing, the [driver](../scripts/compact_nested_read_rows.py)
   damages a checksum in the last frame of a **copy**, then separately
   changes the final oracle byte. Both readers must reject both cases
   for the expected reasons. Each warmup and measured scan checks the
   complete ordered output. The driver also checks the C++ binary's
   source revision, mark assignment, row count, checksum setting and
   exported bytes. It rechecks the input hashes after the series.
3. Each pair runs two separate processes sequentially. The first reader
   alternates each pair. Each process performs six warmups, then 20 timed
   scans. A second run regenerates all three parts and reverses layout
   order. Both runs include every measured scan, including outliers.
   Together they contain 4,800 measured scans plus 1,440 warmups.

## What to investigate in ClickHouse

The most useful comparison is `marks4` versus `marks64`. The output and
number of decoded bytes stay fixed. In the forward run ClickHouse's median
read grew from 121.5 to 242.2 µs, while CrystalClick's grew from 104.7 to
153.0 µs. The reverse run shows the same pattern. A first experiment would
let one `readRows` call span several marks and vary the batch size while
keeping both checksums and the full output comparison. This would test
how much of the gap depends on this benchmark's call granularity.

A separate instrumented pass checked 80 measured scans per reader and
layout. Both readers checked and decoded one `items` frame per positive
mark. All byte counts below are per scan. The final column is the median
time inside the instrumented ClickHouse transfers.

| Layout | Decoded bytes, both | CrystalClick direct decode | CrystalClick frame-slice copies | ClickHouse buffered payload copies | Copy µs |
| --- | --- | --- | --- | --- | --- |
| marks4 | 249,820 | 249,820 | 0 | 184,284 | 2.6 |
| marks64 | 249,820 | 249,820 | 0 | 184,284 | 5.5 |
| dense64 | 802,789 | 802,789 | 0 | 737,253 | 17.4 |

CrystalClick decodes whole aligned frames into storage retained by the
marks and binds the physical lanes there. The zero counts apply only to
copies of decoded frame slices. ClickHouse's counter covers buffered
`readBig` transfers of numeric fields and NULL maps, excluding the
65,536 bytes of array sizes. Neither counter measures all memory traffic.

The 5.5 µs copy scope on `marks64` is small beside the roughly 89 µs
plain read gap. Instrumentation changes timings, so subtracting these
numbers would give a misleading attribution. Test direct decoding with a
fallback for partial frames, then separately profile array-size conversion
and per-mark allocation. On `dense64`, the much larger gap is in the
**writer**. Benchmark the two serializers on already materialized data
before attributing that result to the storage engine.

## Reproduce from source

Use a clean CrystalClick checkout containing this guide. The benchmark
needs Python 3.9+, Crystal with Boehm, Bash, `shasum`, Git, Ninja, CMake
3.25+ and a Clang toolchain supported by the pinned ClickHouse source.
Use a case-sensitive volume with ample space for the ClickHouse tree,
dependencies and Release build. Avoid spaces and quotes in its physical
path. Some Linux headers differ only in case, and this revision's license
generator passes paths through `xargs`. Use a disposable checkout and
fresh output directories. No running server or production data is needed.

### Build the server reader

Run these commands from the CrystalClick root. Set `CC` and `CXX` to your
Clang binaries if the defaults are unsuitable. Fetching submodules and
building `dbms` is the expensive step. Reuse the resulting executable for
subsequent runs with this source revision.

```sh
set -eu
work=$(mktemp -d)
src="$work/ClickHouse"
pin=4eee6cbf676da4861116da8b739389ae5e73c9a6
git init -q "$src"
git -C "$src" remote add origin https://github.com/ClickHouse/ClickHouse.git
git -C "$src" fetch --depth 1 origin "$pin"
git -C "$src" checkout --detach FETCH_HEAD
git -C "$src" submodule update --init --recursive --depth 1 --jobs 4
python3 -B scripts/build_mergetree_reference.py "$src" "$work/build" --jobs 4
cpp="$work/build/read_rows/clickhouse-read-rows"
```

The commands above default to the 26.12 reference. The
[Linux instructions](mergetree-benchmark-linux.md#reproduce-on-linux) select
the pinned 27.1 testing revision for both the build and the timed runs.
They also show how to enable jemalloc with `--jemalloc`. The macOS
measurement used `ENABLE_JEMALLOC=OFF`.

The build helper checks the Git revision and rejects local changes and
existing build directories. It clears inherited compiler and linker flags
in the child process. A CMake project hook registers our
[executable target](../benchmarks/clickhouse_read_rows/CMakeLists.txt)
after ClickHouse declares `dbms`, without editing its source. The target
links both the core and aggregate function libraries. It compiles the
harness and ClickHouse function registration sources. It embeds the source commit. CMake uses Ninja,
Release, profiling off, and disables tests, benchmarks, optional libraries,
ThinLTO, Rust, the compiler cache and the embedded compiler. Inspect the
generated build graph with `--configure-only` followed by
`ninja -C "$work/build" -t commands clickhouse-read-rows`. After that check use
`cmake --build "$work/build" --target clickhouse-read-rows --parallel 4`
to complete the same build directory.

### Generate fresh parts and run

Set `clickhouse` to the path of an official executable accepted by the
generator. This measurement used 26.12.3.7. A different version must
be explicitly supported by the generator and reproduce every pinned hash.

```sh
clickhouse=/absolute/path/to/clickhouse
python3 -B scripts/benchmark_mergetree.py run \
  --clickhouse "$clickhouse" --cpp "$cpp" --work "$work/results"
```

The runner builds the Crystal probe with `--release`. It writes the
environment and binary hashes to `environment.json`, the two sets of
fixtures to `parts-forward/` and `parts-reverse/`, raw reports to
`forward.json` and `reverse.json`, and the portable results to `scans.csv`
and `tables.md`. Keep the fixture directories in place because they
record absolute part paths. Use `--pairs 2` with a different output
directory for a smoke test. The runner skips the separate macOS-only
allocation replay. The original driver still includes it by default.

### Reproduce the diagnostic counters

Only use a disposable ClickHouse checkout for profiling. Preserve the
plain executable before applying the [instrumentation](../benchmarks/clickhouse_read_rows/NESTED.md#stage-profiling).
The following commands modify that checkout and rebuild the target.
The optional counter pass runs after the two plain timing runs.

```sh
cp "$cpp" "$work/plain-cpp"
python3 -B benchmarks/clickhouse_read_rows/apply_profile_patch.py --nested "$src"
(
  unset CFLAGS CPPFLAGS CXXFLAGS LDFLAGS
  cmake -S "$src" -B "$work/build" -DCLICKHOUSE_READ_ROWS_PROFILE=ON
  cmake --build "$work/build" --target clickhouse-read-rows --parallel 4
)
python3 -B scripts/benchmark_mergetree.py run \
  --clickhouse "$clickhouse" --cpp "$work/plain-cpp" \
  --profile-cpp "$cpp" --work "$work/diagnostic"
```

Read `diagnostic/profile.json` for the four balanced rounds of plain and
instrumented builds. The driver validates frame counts, physical bytes and
stage counters. The published timings come only from the two plain runs.

## Run identity

Measured on 2026-12-27 on an Apple M2 Max with 64 GiB of RAM, macOS
26.7.3, native arm64, local SSD, Crystal 1.22.3 (LLVM 23.1.8), Clang
23.1.8 and Python 3.15.3. The host was shared, without CPU pinning.
The two reported runs followed a rehearsal during build preparation.
The tables on this page refer to the subsequent campaign after compilation
finished. Both platforms use warm caches and synthetic parts.

* CrystalClick reader and probe came from `d85154a300ef488a9aa79b60868d6d42b36b04ae`.
* The fixture generator was official ClickHouse 26.12.3.7 for macOS arm64.
* The timed C++ reference used `4eee6cbf676da4861116da8b739389ae5e73c9a6`,
  the source revision recorded for release 26.12.4.8. The binary reports
  source-tree version 26.12.4.1. The driver checks the full Git revision.
* The timing runs used an existing Release executable linked before the
  profiling patch. Its archived harness and CMake target match commit
  `2f2ff3d`. The Linux repeat adds a conditional include for the moved
  `StorageID.h` header. The macOS build added the target in the top-level
  CMake file and adjusted Git status and license generation for the local
  build path. The new hook was checked separately by configuring a clean
  pinned tree and compiling the six target translation units. The full
  `dbms` dependency tree was not relinked for this measurement.

| Artifact | SHA-256 |
| --- | --- |
| Fixture executable | `b54e1ab569e51a23d23543197237bfee074f477cbfc4147d9d24f51352f111b8` |
| ClickHouse reader | `cd13354e62cbcdecaab178d570ea65e7234483cbe926e2ce7fbc16e3ea59c684` |
| CrystalClick reader | `4d2a4023659b1cd414a4d40a5e5a7ee4374ac22240f9ceeeb45ad80e600ab877` |
| Timing CSV | `25a5c0c42aa4c80ee05ecd9f2000d24f2f8a612c19e820fff7bc9e71c69535fa` |

The hashes identify these artifacts. New builds can have different
binary hashes. Changing the ClickHouse revision, schema, codec, mark
layout, compiler, hardware or timing boundaries calls for a new
measurement. For other workloads see the [UInt64 scan experiments](PARALLEL_TYPED_SCAN_FRONTIER.md)
and the [Compact JSON benchmark](COMPACT_JSON_SCAN_BENCHMARK.md).
