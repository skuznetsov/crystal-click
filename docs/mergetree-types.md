# MergeTree reads by type on Linux and macOS

The S9 matrix compares **120 SQL types and representative compositions**
on Wide and Compact parts. Each case runs against the actual ClickHouse
C++ storage reader at two source revisions on two native architectures.
Use the [summary CSV](../benchmarks/mergetree_types/summary.csv) for
absolute times, throughput, allocations, GC and the exact Crystal reader.

These are the original S9 measurements. Use commit `24a1e20` for the
historical `--check-source` and reproduction commands. The
[Wide and RowBinary follow-up](mergetree-wide-rowbinary.md) compares the
updated SDK with that commit and adds a direct ClickHouse formatter control.

Jump to the [results by host](#results-by-platform-and-reader),
[selected 27.1 latencies](#selected-latencies),
[Wide numeric control](#wide-numeric-control), [Wide types](#wide-per-type),
[Compact types](#compact-per-type) or
[reproduction commands](#reproduce).

## How to read the results

The 960 primary comparisons use one declared reader selection per type
and layout. A further 40 comparisons check how much the Wide result depends
on that choice. A faster path for the same physical bytes can change the
ranking. Check the reader name in the CSV before applying a result to an API.

On both hosts and both revisions, the Compact columnar reader had a lower
combined median for the same ten types, signed and unsigned integers up
to 64 bits and both floats. On macOS, `Nullable(Int64)` also qualified.
ClickHouse had a lower median in every primary Wide case. In the separate
[typed Wide runs](#wide-numeric-control), the Crystal combined median fell
by a factor of 6.3–27.5 across the 40 comparisons with the generic path.
On Linux, the typed path beat ClickHouse on combined time in 4 of 10 cases
on 26.12 and 3 of 10 on 27.1. ClickHouse still read faster in all 20.

The Mac was under load. For example, the same C++ Wide `UInt64` reference
on 27.1 measured 86.4 µs in the primary run and 142.4 µs in the numeric
control. That variation alone can change the ranking for a close result.

On Linux with the 27.1 testing tree, Compact `UInt64` took **52.9 µs**
in CrystalClick and **70.1 µs** in ClickHouse at p50. At p95 the respective
times were **241.4 µs** and **83.4 µs**. The two slowest Crystal scans
each recorded a GC cycle. The same type had no measured collections on
26.12 and still had a higher Crystal p95. The samples support investigating
GC and scheduling separately. They do not isolate a cause.

For Wide `UInt64` on the same Linux host, the generic Crystal scan took
1,207 µs at p50 and allocated 241 bytes per row. The typed control took
107 µs and allocated 47 bytes per row. ClickHouse took 62 µs in the
control. The change covers both the result representation and the writer.
Its effect cannot be assigned to a single copy or a specific allocation.

### Where to look in ClickHouse

The Linux `UInt8` Compact case on 27.1 separates two effects. The median
read was 47.1 µs in ClickHouse and 23.0 µs in CrystalClick. The median
write was 17.0 µs and 0.4 µs respectively. The C++ harness calls
`serializeBinary` for each row. The Crystal columnar writer can copy the
contiguous bytes directly. With Wide `Int16` the typed Crystal path
**lost the read** (47.7 vs 38.0 µs) but **won the combined median**
(50.6 vs 55.1 µs). A combined win alone cannot establish a faster
MergeTree reader.

Two experiments could separate the causes. First, keep the same part and
serializer and change only the C++ request size from one mark to the full
contiguous range. Compare read times and the number of column allocations.
Second, hold materialized columns fixed and compare the per-value writer
with a bulk copy on contiguous fixed-width little-endian data. Preserve
checked reads and verify the complete ordered bytes in both experiments.
The results here do not measure either change to the server.

## What is measured

The primary interval is **read a selected column and write its ordered
RowBinary representation into memory**. A ratio is the ClickHouse median
divided by the CrystalClick median. At 2.0× CrystalClick takes half the time.
At 0.25× it takes four times as long. Each comparison is within one machine,
one part and one server revision.

- The [C++ harness](../benchmarks/clickhouse_read_rows/read_rows.cpp) links
  ClickHouse's `dbms` and aggregate function implementations. It attaches
  the part once per process, prepares a fresh reader per scan, calls
  `IMergeTreeReader::readRows` once per positive mark, and serializes each
  value with the column's default serialization. It uses a contiguous mark
  range with continuation after the first mark, synchronous `pread`, checksums
  enabled and no prefetch or deserialization-prefix cache. The serializer
  and format settings are resolved outside the intervals.
- The [Crystal probe](../benchmarks/mergetree_types.cr) opens a fresh reader
  per scan. Wide usually materializes `BinaryValue` objects. Compact uses
  immutable columnar marks where the reader admits them, otherwise typed
  batches or [normalized bulk streams](../benchmarks/mergetree_types_compact.cr).
  JSON and Dynamic have dedicated readers. Benchmark adapters for Compact
  [QBit](../benchmarks/mergetree_types_qbit.cr) and [aggregate
  states](../benchmarks/mergetree_types_aggregate.cr) combine the SDK's
  physical window, callback cursor and bulk decoder. The normalized, QBit
  and aggregate paths measure those compositions. They do not establish
  support in the high-level typed adapter.
- The separate [Wide numeric probe](../benchmarks/mergetree_wide_numeric.cr)
  calls `WidePart.open_primitive_numeric_columns` with checksum verification
  enabled, reads the entire mark range into a typed array and writes its
  little-endian bytes in one call. The native process repeats the original
  C++ scan against the same part. This is a separate experiment with its
  own process pairs, timings and negative controls.
- A columnar scan writes each mark as it becomes available. Other paths
  materialize first and serialize afterwards. The Crystal read estimate
  subtracts measured writes from elapsed scan time. It includes callback
  overhead. C++ times the two sections directly. Treat the splits as
  diagnostics. The CSV reports Crystal open and C++ prepare separately.
  Their setup work differs. Both exclude output buffer creation, process
  launch, oracle comparison and exporting the first C++ result from the
  primary interval.
- These are warm-cache, single-reader wall times. There is no SQL planner,
  server scheduling, remote storage, Native TCP client or network in the
  timed path. The earlier [nested, multi-mark
  study](mergetree-benchmark.md) uses a different distribution and loop.
  Its ratios should stay with that experiment.

## Inputs and checks

[The generator](../scripts/mergetree_types.py) uses official ClickHouse
26.12.3.7 on Linux. One insert creates a private MergeTree table for each
[case](../scripts/mergetree_types_cases.py) and layout, with `pk UInt64`
and a value `v`. It sorts by `pk` and selects only `v`. Each part has 8,192
rows, four 2,048-row granules, one terminal mark, LZ4, uncompressed marks,
and a 65,536-byte maximum compression block. Wide uses MRK2 and Compact
uses per-substream MRK4 marks. Hashed stream names are explicit so the two
operating systems can use the same parts.

The registry exercises signed and unsigned widths through 256 bits, floats,
decimals, dates, times, intervals, strings, identifiers, IP addresses,
enums, nulls, dictionaries, arrays, tuples, maps, Nested, Variant, Dynamic,
JSON, QBit, geometry, aggregate states and simple aggregates. Each case
represents a bounded input, including its SQL expression. The JSON witnesses
use one dynamic path to avoid dependence on hash table iteration order.
The typed witness adds a fixed `id`. The table settings pin JSON shared data
and Variant discriminator encodings. Other parameter values, distributions
and combinations can behave differently.

The driver requires a successful `CHECK TABLE`, exactly one active part,
the requested shape, and `SELECT v FROM fixture ORDER BY pk FORMAT RowBinary`.
It hashes every part file and the complete oracle, checks the hashes before
and after timing and requires every warmup and measured scan to match the
ordered bytes. A separate control flips checksum bytes in compressed data
frames while preserving the payload. Another changes the last oracle byte.
Each reader must reject both for the expected reason, without emitting
a successful sample. Results from incomplete campaigns fail publication.

## Sampling and artifacts

Measurements ran on 2026-12-27 with Crystal 1.22.3 in release mode.
Both hosts used native executables. The driver checks the executable
architecture separately from the OS and rejects Rosetta.

| Host | CPU and OS | Crystal LLVM / C++ Clang | ClickHouse allocation and placement |
|---|---|---|---|
| Linux x86-64 | AMD EPYC 9R14, EC2 c7a.16xlarge, Ubuntu 24.04.5, kernel 7.0.0-1021-aws | 22.1.3 / 22.1.8 | jemalloc, both probes pinned to CPU 8 |
| macOS arm64 | Apple M2 Max, macOS 26.7.3 | 23.1.8 / 23.1.8 | system allocator, normal OS scheduling |

The Linux builds and the macOS 27.1 build used clean source checkouts.
The macOS 26.12 link reused the pinned Release build, rebuilding the
instrumented translation units without profiling and linking the aggregate
functions. The Mac is a shared workstation under load. Immediately before
timing, three one-second `iostat` samples showed 0–3% CPU idle. Other work
continued during the run. Treat the macOS results as observations under
contention, especially the tails and near ties. The two hosts differ in
more than CPU architecture. The versions ran sequentially, so changes between
versions need a separate interleaved test before attribution.

Each cell runs two process pairs. CrystalClick goes first in one pair and
ClickHouse in the other. Every process performs three warmups followed by
ten recorded scans. The median uses the central pair of 20 observations.
The nearest-rank p95 is observation 19 after sorting. Combined percentiles
use each scan's read plus write time before sorting. The p95 is descriptive
with this sample size. Scans in the same process share state. Small
differences are sensitive to scheduling. No samples were discarded.
The CSV also reports how often CrystalClick had the lower combined median
within a process pair. Two agreeing pairs provide a consistency check
only. They cannot establish statistical significance.

The CSV gives nanoseconds, rows per second and output MiB per second at
the median combined time. The bytes are the RowBinary payload. The
allocation column divides the median Crystal GC heap bytes allocated during
the scan by 8,192. GC cycles are summed over recorded scans. Neither counter
measures live memory, native allocations or kernel buffers.

Each compressed JSON file contains raw per-scan samples, process order,
reader names, binary hashes, part manifest digests and the source fingerprint.

| Host | ClickHouse 26.12 | ClickHouse 27.1 testing |
|---|---|---|
| Linux x86-64 | [Raw JSON](../benchmarks/mergetree_types/linux-x86_64-26.12.json.gz) | [Raw JSON](../benchmarks/mergetree_types/linux-x86_64-27.1.json.gz) |
| macOS arm64 | [Raw JSON](../benchmarks/mergetree_types/macos-arm64-26.12.json.gz) | [Raw JSON](../benchmarks/mergetree_types/macos-arm64-27.1.json.gz) |

The [numeric observations](../benchmarks/mergetree_types/wide-numeric.json.gz)
include all four control runs and the SHA-256 of the additional Crystal
source. The source fingerprint covers the SDK, the primary Crystal probes,
the C++ harness and CMake target, the case registry and the benchmark driver.
The raw records identify executables by hash. A source hash alone cannot
prove how a binary was built.

## Reproduce

Check the archived calculations with Python 3.10 or later from the repository
root. Add `--check-source` to require the exact measured SDK and probe sources.
A successful replay verifies the records and arithmetic. A new measurement
also executes both implementations and the corruption controls.

```sh
python3 -B scripts/report_mergetree_types.py --check
python3 -B -m unittest discover -s scripts -p 'test_mergetree_types*.py'
```

Build a release probe on each host. Use a fresh output directory. Prepare
the parts **once** on Linux and transfer the whole fixtures directory to
macOS, preserving relative paths. It contains synthetic data only. A short
smoke run can pass `--cases uint64,string,array_uint64` to `prepare`. The
report requires the complete registry. To repeat the native SQL tests
with a second installed ClickHouse binary, set `S9_CLICKHOUSE` to its
absolute path when running the unit tests above.

```sh
mkdir -p build/s9
crystal build --release benchmarks/mergetree_types.cr -o build/s9/probe
crystal build --release benchmarks/mergetree_wide_numeric.cr -o build/s9/numeric
python3 -B scripts/mergetree_types.py prepare \
  --clickhouse /path/to/clickhouse --fixtures build/s9/fixtures
```

Use the [source build instructions](mergetree-benchmark.md#build-the-server-reader)
for each pinned checkout. The [build helper](../scripts/build_mergetree_reference.py)
registers the [harness target](../benchmarks/clickhouse_read_rows/CMakeLists.txt)
through a [CMake include](../benchmarks/clickhouse_read_rows/register.cmake).
Set `CC` and `CXX` to the appropriate Clang paths.
A case-sensitive filesystem avoids submodule filename collisions on macOS.
The harness embeds the source commit and reports the source-tree version,
which differs from the package used for fixtures.

| Source | Tree version | Commit |
|---|---|---|
| 26.12 | 26.12.4.1 | [4eee6cb](https://github.com/ClickHouse/ClickHouse/tree/4eee6cbf676da4861116da8b739389ae5e73c9a6) |
| 27.1 testing | 27.1.1.1 | [5990dba](https://github.com/ClickHouse/ClickHouse/tree/5990dbacadd0f1d4cfbc52e5301140dd274fb90a) |

The following Bash commands expect clean trees with dependencies at
`$HOME/ch-26.12` and `$HOME/ch-27.1`. The Linux runs use jemalloc and CPU
8. Choose an available CPU on another host. macOS uses its system allocator
and scheduler. Build both references before timing to avoid compiler load.

```bash
set -eu
host=macos-arm64
allocator=()
runner=()
if [ "$(uname -s)" = Linux ]; then
  host=linux-x86_64
  allocator=(--jemalloc)
  runner=(taskset --cpu-list 8)
fi
for source in 26.12 27.1; do
  python3 -B scripts/build_mergetree_reference.py \
    "$HOME/ch-$source" "build/s9/ch-$source" --jobs 8 \
    --clickhouse-source "$source" "${allocator[@]}"
done
for source in 26.12 27.1; do
  "${runner[@]}" python3 -B scripts/mergetree_types.py run \
    --fixtures build/s9/fixtures --crystal build/s9/probe \
    --cpp "build/s9/ch-$source/read_rows/clickhouse-read-rows" \
    --source "$source" --expect-host "$host" --work "build/s9/$host-$source"
  "${runner[@]}" python3 -B scripts/mergetree_types.py run \
    --fixtures build/s9/fixtures --crystal build/s9/numeric \
    --cpp "build/s9/ch-$source/read_rows/clickhouse-read-rows" \
    --source "$source" --expect-host "$host" --work "build/s9/numeric-$source" \
    --layouts wide --cases uint8,uint16,uint32,uint64,int8,int16,int32,int64,float32,float64
  cp "build/s9/numeric-$source/run.json" "build/s9/$host-$source/numeric.json"
done
```

For an end-to-end smoke test, run the following with either pinned source
and a matching local ClickHouse executable. This also checks wrong types,
out-of-range marks and both corruption controls. Without those environment
variables the fast tests use archived runs and synthetic failures.

```sh
S9_CLICKHOUSE=/path/to/clickhouse S9_SOURCE=27.1 \
  S9_CPP=build/s9/ch-27.1/read_rows/clickhouse-read-rows \
  S9_CRYSTAL=build/s9/probe \
  python3 -B -m unittest discover -s scripts -p 'test_mergetree_types*.py'
```

To replace the tables with a complete new experiment, gather all four
output directories under `build/s9` on the same host. The [report
script](../scripts/report_mergetree_types.py) checks their compatibility
before writing the compressed records, CSV and generated section below.
Update the dated observations and environment above when replacing a run.

```sh
python3 -B scripts/report_mergetree_types.py --import-runs \
  build/s9/linux-x86_64-26.12/run.json build/s9/linux-x86_64-27.1/run.json \
  build/s9/macos-arm64-26.12/run.json build/s9/macos-arm64-27.1/run.json
python3 -B scripts/report_mergetree_types.py --check --check-source
```

<!-- generated results -->

## Results by platform and reader

Read and combined counts use the number of cases with a lower CrystalClick median.
The **Both percentiles** column requires lower combined times at p50 and p95.
The **All pairs** column counts cases with a lower combined median in every process pair.
The two rightmost columns show the smallest and largest **ClickHouse / CrystalClick** ratios
for the combined interval. Ratios above 1 favor CrystalClick. The counts include close calls.

| Host | ClickHouse | Part | Read | Read + write | Both percentiles | All pairs | Lowest ratio | Highest ratio |
|---|---|---|---:|---:|---:|---:|---|---|
| linux-x86_64 | 26.12 | Wide | 0/120 | 0/120 | 0/120 | 0/120 | `aggregate_max` 0.013× | `qbit_int8_stride` 0.150× |
| linux-x86_64 | 26.12 | Compact | 12/120 | 10/120 | 2/120 | 9/120 | `aggregate_max` 0.010× | `int8` 2.847× |
| linux-x86_64 | 27.1 | Wide | 0/120 | 0/120 | 0/120 | 0/120 | `aggregate_min` 0.013× | `qbit_int8_stride` 0.144× |
| linux-x86_64 | 27.1 | Compact | 12/120 | 10/120 | 2/120 | 10/120 | `aggregate_min` 0.010× | `int8` 3.396× |
| macos-arm64 | 26.12 | Wide | 0/120 | 0/120 | 0/120 | 0/120 | `aggregate_min` 0.015× | `dynamic` 0.319× |
| macos-arm64 | 26.12 | Compact | 14/120 | 11/120 | 6/120 | 10/120 | `geo_geometry` 0.006× | `int8` 3.331× |
| macos-arm64 | 27.1 | Wide | 0/120 | 0/120 | 0/120 | 0/120 | `aggregate_max` 0.012× | `dynamic` 0.182× |
| macos-arm64 | 27.1 | Compact | 13/120 | 11/120 | 5/120 | 11/120 | `aggregate_max` 0.013× | `int8` 2.906× |

## Selected latencies

The 27.1 times are **p50 / p95 in µs** for a complete read and buffered write.
B/row is the median Crystal heap allocation per input row. GC counts collections
during the recorded Crystal scans. The full CSV covers both revisions.

| Host | Part | Type | ClickHouse µs | CrystalClick µs | B/row | GC |
|---|---|---|---:|---:|---:|---:|
| linux-x86_64 | Wide | `UInt64` | 62.2 / 65.2 | 1,207.0 / 1,581.6 | 240.9 | 16 |
| linux-x86_64 | Wide typed | `UInt64` | 61.7 / 64.7 | 107.2 / 596.9 | 46.7 | 6 |
| linux-x86_64 | Compact | `UInt8` | 64.1 / 68.0 | 23.3 / 36.1 | 2.1 | 0 |
| linux-x86_64 | Compact | `UInt64` | 70.1 / 83.4 | 52.9 / 241.4 | 9.0 | 2 |
| linux-x86_64 | Compact | `String` | 115.7 / 130.6 | 177.4 / 606.6 | 24.5 | 7 |
| linux-x86_64 | Compact | `Nested(id UInt64, label String, score Nullable(Int32))` | 403.1 / 416.5 | 22,714.8 / 22,933.4 | 5,160.0 | 36 |
| linux-x86_64 | Compact | `AggregateFunction(min, Int32)` | 101.3 / 114.1 | 10,625.1 / 10,822.0 | 2,401.0 | 176 |
| macos-arm64 | Wide | `UInt64` | 86.4 / 148.5 | 864.9 / 994.5 | 240.5 | 20 |
| macos-arm64 | Wide typed | `UInt64` | 142.4 / 411.5 | 81.2 / 315.0 | 46.7 | 4 |
| macos-arm64 | Compact | `UInt8` | 62.4 / 65.7 | 24.0 / 49.4 | 2.6 | 1 |
| macos-arm64 | Compact | `UInt64` | 90.8 / 368.2 | 50.7 / 352.2 | 9.3 | 2 |
| macos-arm64 | Compact | `String` | 139.3 / 145.4 | 360.2 / 611.6 | 24.4 | 12 |
| macos-arm64 | Compact | `Nested(id UInt64, label String, score Nullable(Int32))` | 749.0 / 1,019.8 | 40,826.0 / 49,329.3 | 5,159.6 | 31 |
| macos-arm64 | Compact | `AggregateFunction(min, Int32)` | 117.3 / 169.7 | 7,880.1 / 8,376.2 | 2,401.1 | 153 |

## Wide numeric control

Each cell shows **ClickHouse / typed CrystalClick** for read and combined medians, then
**generic / typed CrystalClick** for the combined median. The last ratio compares
separate Crystal runs on identical inputs. The CSV marks these controls as `wide_numeric`.

| SQL type | Linux 26.12 | Linux 27.1 | macOS 26.12 | macOS 27.1 |
|---|---:|---:|---:|---:|
| `UInt8` | 0.635 / 0.888 · 18.3× | 0.603 / 0.848 · 17.9× | 0.909 / 1.276 · 16.6× | 1.006 / 1.400 · 17.3× |
| `UInt16` | 0.843 / 1.192 · 24.3× | 0.696 / 1.005 · 20.7× | 1.126 / 1.523 · 18.8× | 2.139 / 2.955 · 16.5× |
| `UInt32` | 0.720 / 1.001 · 17.4× | 0.695 / 0.992 · 17.5× | 0.828 / 1.146 · 19.2× | 0.805 / 1.126 · 15.5× |
| `UInt64` | 0.569 / 0.764 · 11.9× | 0.419 / 0.576 · 11.3× | 0.681 / 0.939 · 10.4× | 1.384 / 1.753 · 10.6× |
| `Int8` | 0.787 / 1.068 · 22.1× | 0.751 / 1.038 · 21.7× | 1.776 / 2.546 · 22.6× | 1.611 / 2.079 · 19.1× |
| `Int16` | 0.750 / 1.067 · 21.7× | 0.798 / 1.091 · 22.6× | 1.189 / 1.664 · 27.5× | 1.617 / 2.043 · 18.3× |
| `Int32` | 0.692 / 0.963 · 17.5× | 0.612 / 0.867 · 16.1× | 0.781 / 1.083 · 10.2× | 0.936 / 1.258 · 16.5× |
| `Int64` | 0.696 / 0.906 · 14.4× | 0.610 / 0.832 · 13.3× | 0.696 / 0.942 · 8.2× | 0.775 / 0.994 · 11.4× |
| `Float32` | 0.662 / 0.921 · 16.7× | 0.659 / 0.934 · 18.3× | 0.875 / 1.194 · 11.1× | 0.740 / 1.014 · 19.7× |
| `Float64` | 0.661 / 0.890 · 14.1× | 0.581 / 0.796 · 12.9× | 0.670 / 0.904 · 6.3× | 0.766 / 1.001 · 9.9× |

## Wide per type

Each cell gives the **read / combined** median ratios, in that order. Both ratios divide
ClickHouse time by CrystalClick time. The CSV includes absolute p50 and p95 values in ns.

| SQL type | Linux 26.12 | Linux 27.1 | macOS 26.12 | macOS 27.1 |
|---|---:|---:|---:|---:|
| `UInt8` | 0.038 / 0.049 | 0.036 / 0.047 | 0.094 / 0.106 | 0.070 / 0.085 |
| `UInt16` | 0.039 / 0.049 | 0.037 / 0.050 | 0.090 / 0.102 | 0.088 / 0.101 |
| `UInt32` | 0.047 / 0.057 | 0.046 / 0.056 | 0.073 / 0.079 | 0.097 / 0.102 |
| `UInt64` | 0.053 / 0.063 | 0.096 / 0.052 | 0.076 / 0.089 | 0.090 / 0.100 |
| `UInt128` | 0.056 / 0.066 | 0.057 / 0.067 | 0.100 / 0.111 | 0.056 / 0.056 |
| `UInt256` | 0.061 / 0.070 | 0.054 / 0.065 | 0.102 / 0.118 | 0.091 / 0.109 |
| `Int8` | 0.038 / 0.048 | 0.036 / 0.049 | 0.134 / 0.144 | 0.071 / 0.085 |
| `Int16` | 0.039 / 0.049 | 0.037 / 0.048 | 0.097 / 0.103 | 0.069 / 0.082 |
| `Int32` | 0.044 / 0.054 | 0.043 / 0.054 | 0.091 / 0.099 | 0.085 / 0.086 |
| `Int64` | 0.054 / 0.062 | 0.051 / 0.061 | 0.084 / 0.096 | 0.069 / 0.083 |
| `Int128` | 0.058 / 0.068 | 0.056 / 0.067 | 0.099 / 0.110 | 0.086 / 0.098 |
| `Int256` | 0.066 / 0.074 | 0.057 / 0.067 | 0.098 / 0.116 | 0.071 / 0.075 |
| `Float32` | 0.044 / 0.054 | 0.042 / 0.050 | 0.074 / 0.083 | 0.072 / 0.074 |
| `Float64` | 0.054 / 0.064 | 0.051 / 0.062 | 0.099 / 0.112 | 0.084 / 0.097 |
| `BFloat16` | 0.039 / 0.050 | 0.037 / 0.048 | 0.109 / 0.121 | 0.077 / 0.089 |
| `Bool` | 0.187 / 0.064 | 0.067 / 0.057 | 0.102 / 0.119 | 0.220 / 0.172 |
| `String` | 0.113 / 0.132 | 0.096 / 0.119 | 0.179 / 0.214 | 0.129 / 0.143 |
| `Date` | 0.038 / 0.049 | 0.033 / 0.044 | 0.099 / 0.108 | 0.076 / 0.089 |
| `Date32` | 0.046 / 0.056 | 0.042 / 0.050 | 0.086 / 0.094 | 0.076 / 0.085 |
| `DateTime` | 0.047 / 0.057 | 0.041 / 0.051 | 0.089 / 0.096 | 0.065 / 0.071 |
| `DateTime('UTC')` | 0.043 / 0.052 | 0.046 / 0.057 | 0.080 / 0.087 | 0.077 / 0.085 |
| `DateTime64(3)` | 0.052 / 0.062 | 0.048 / 0.059 | 0.075 / 0.085 | 0.066 / 0.079 |
| `DateTime64(9, 'UTC')` | 0.042 / 0.051 | 0.051 / 0.062 | 0.100 / 0.110 | 0.075 / 0.087 |
| `Time` | 0.052 / 0.062 | 0.050 / 0.060 | 0.079 / 0.087 | 0.083 / 0.088 |
| `Time64(3)` | 0.054 / 0.064 | 0.052 / 0.062 | 0.081 / 0.094 | 0.115 / 0.124 |
| `Time64(9)` | 0.061 / 0.071 | 0.066 / 0.074 | 0.095 / 0.106 | 0.079 / 0.090 |
| `UUID` | 0.102 / 0.110 | 0.105 / 0.115 | 0.126 / 0.136 | 0.122 / 0.133 |
| `IPv4` | 0.051 / 0.058 | 0.044 / 0.054 | 0.085 / 0.084 | 0.067 / 0.075 |
| `IPv6` | 0.055 / 0.061 | 0.053 / 0.058 | 0.091 / 0.100 | 0.078 / 0.087 |
| `FixedString(1)` | 0.042 / 0.071 | 0.039 / 0.069 | 0.088 / 0.105 | 0.074 / 0.110 |
| `FixedString(3)` | 0.061 / 0.091 | 0.054 / 0.085 | 0.095 / 0.152 | 0.070 / 0.098 |
| `FixedString(8)` | 0.091 / 0.109 | 0.076 / 0.098 | 0.120 / 0.141 | 0.095 / 0.115 |
| `FixedString(32)` | 0.084 / 0.103 | 0.075 / 0.093 | 0.172 / 0.186 | 0.108 / 0.136 |
| `FixedString(255)` | 0.091 / 0.102 | 0.085 / 0.103 | 0.099 / 0.118 | 0.080 / 0.098 |
| `Decimal(9, 3)` | 0.048 / 0.059 | 0.047 / 0.058 | 0.063 / 0.065 | 0.070 / 0.079 |
| `Decimal(18, 4)` | 0.054 / 0.063 | 0.053 / 0.063 | 0.067 / 0.066 | 0.068 / 0.070 |
| `Decimal(38, 5)` | 0.056 / 0.066 | 0.053 / 0.063 | 0.083 / 0.096 | 0.076 / 0.090 |
| `Decimal(76, 7)` | 0.062 / 0.071 | 0.052 / 0.063 | 0.104 / 0.122 | 0.057 / 0.059 |
| `Enum8('red' = -1, 'green' = 2, 'blue' = 7)` | 0.043 / 0.053 | 0.036 / 0.046 | 0.084 / 0.097 | 0.077 / 0.093 |
| `Enum16('red' = -300, 'green' = 2, 'blue' = 300)` | 0.049 / 0.059 | 0.037 / 0.047 | 0.181 / 0.186 | 0.051 / 0.058 |
| `IntervalNanosecond` | 0.054 / 0.064 | 0.052 / 0.063 | 0.087 / 0.099 | 0.076 / 0.088 |
| `IntervalMicrosecond` | 0.055 / 0.063 | 0.053 / 0.063 | 0.077 / 0.090 | 0.102 / 0.113 |
| `IntervalMillisecond` | 0.055 / 0.064 | 0.053 / 0.063 | 0.083 / 0.091 | 0.072 / 0.083 |
| `IntervalSecond` | 0.054 / 0.063 | 0.051 / 0.061 | 0.102 / 0.112 | 0.061 / 0.070 |
| `IntervalMinute` | 0.054 / 0.063 | 0.052 / 0.063 | 0.098 / 0.107 | 0.079 / 0.082 |
| `IntervalHour` | 0.054 / 0.064 | 0.078 / 0.051 | 0.083 / 0.096 | 0.074 / 0.087 |
| `IntervalDay` | 0.056 / 0.065 | 0.097 / 0.062 | 0.076 / 0.090 | 0.073 / 0.085 |
| `IntervalWeek` | 0.054 / 0.064 | 0.051 / 0.061 | 0.073 / 0.087 | 0.066 / 0.078 |
| `IntervalMonth` | 0.053 / 0.063 | 0.052 / 0.062 | 0.084 / 0.089 | 0.081 / 0.094 |
| `IntervalQuarter` | 0.053 / 0.063 | 0.053 / 0.063 | 0.090 / 0.104 | 0.071 / 0.084 |
| `IntervalYear` | 0.056 / 0.064 | 0.057 / 0.065 | 0.080 / 0.090 | 0.080 / 0.091 |
| `Nullable(Int64)` | 0.039 / 0.052 | 0.036 / 0.049 | 0.052 / 0.064 | 0.044 / 0.057 |
| `Nullable(String)` | 0.072 / 0.087 | 0.076 / 0.091 | 0.078 / 0.080 | 0.091 / 0.096 |
| `LowCardinality(String)` | 0.066 / 0.113 | 0.063 / 0.109 | 0.145 / 0.191 | 0.116 / 0.154 |
| `LowCardinality(Nullable(String))` | 0.043 / 0.081 | 0.042 / 0.080 | 0.078 / 0.113 | 0.066 / 0.095 |
| `LowCardinality(UInt64)` | 0.066 / 0.094 | 0.061 / 0.090 | 0.090 / 0.115 | 0.133 / 0.158 |
| `LowCardinality(Nullable(UInt64))` | 0.043 / 0.075 | 0.042 / 0.073 | 0.074 / 0.098 | 0.068 / 0.091 |
| `Array(UInt64)` | 0.060 / 0.072 | 0.066 / 0.074 | 0.054 / 0.064 | 0.069 / 0.075 |
| `Array(Nullable(Int64))` | 0.036 / 0.047 | 0.035 / 0.048 | 0.042 / 0.051 | 0.037 / 0.046 |
| `Array(Array(String))` | 0.047 / 0.062 | 0.044 / 0.061 | 0.063 / 0.076 | 0.050 / 0.060 |
| `Tuple(UInt64, String, Nullable(Int32))` | 0.029 / 0.039 | 0.029 / 0.039 | 0.026 / 0.032 | 0.036 / 0.045 |
| `Tuple(id UInt64, labels Array(String))` | 0.044 / 0.056 | 0.039 / 0.051 | 0.042 / 0.057 | 0.042 / 0.055 |
| `Map(String, Nullable(Int64))` | 0.034 / 0.053 | 0.028 / 0.047 | 0.031 / 0.043 | 0.042 / 0.057 |
| `Array(Tuple(id UInt64, label String))` | 0.021 / 0.031 | 0.020 / 0.030 | 0.017 / 0.023 | 0.025 / 0.035 |
| `Array(Nullable(Decimal(18, 4)))` | 0.036 / 0.047 | 0.033 / 0.045 | 0.038 / 0.045 | 0.043 / 0.054 |
| `Nested(id UInt64, label String, score Nullable(Int32))` | 0.020 / 0.027 | 0.016 / 0.023 | 0.022 / 0.029 | 0.024 / 0.033 |
| `Variant(String, UInt64)` | 0.074 / 0.092 | 0.073 / 0.087 | 0.086 / 0.095 | 0.098 / 0.112 |
| `Dynamic` | 0.156 / 0.148 | 0.144 / 0.134 | 0.416 / 0.319 | 0.192 / 0.182 |
| `JSON` | 0.059 / 0.053 | 0.058 / 0.052 | 0.069 / 0.072 | 0.064 / 0.064 |
| `JSON(max_dynamic_paths=8, id UInt64)` | 0.073 / 0.059 | 0.066 / 0.053 | 0.092 / 0.070 | 0.075 / 0.072 |
| `Array(JSON)` | 0.049 / 0.048 | 0.047 / 0.049 | 0.046 / 0.044 | 0.060 / 0.063 |
| `Array(Dynamic)` | 0.094 / 0.136 | 0.091 / 0.122 | 0.103 / 0.148 | 0.127 / 0.159 |
| `Array(Variant(String, UInt64))` | 0.044 / 0.059 | 0.045 / 0.058 | 0.050 / 0.058 | 0.062 / 0.076 |
| `QBit(Int8, 16)` | 0.075 / 0.138 | 0.053 / 0.118 | 0.071 / 0.085 | 0.075 / 0.141 |
| `QBit(BFloat16, 16)` | 0.085 / 0.138 | 0.070 / 0.137 | 0.077 / 0.104 | 0.089 / 0.149 |
| `QBit(Float32, 16)` | 0.080 / 0.125 | 0.071 / 0.126 | 0.144 / 0.167 | 0.104 / 0.141 |
| `QBit(Float64, 16)` | 0.089 / 0.125 | 0.076 / 0.120 | 0.198 / 0.203 | 0.125 / 0.157 |
| `QBit(Int8, 16, 8)` | 0.108 / 0.150 | 0.092 / 0.144 | 0.119 / 0.159 | 0.096 / 0.150 |
| `Nullable(QBit(Float32, 16))` | 0.057 / 0.088 | 0.056 / 0.087 | 0.091 / 0.112 | 0.078 / 0.085 |
| `Array(QBit(Float32, 16))` | 0.065 / 0.107 | 0.060 / 0.115 | 0.102 / 0.139 | 0.140 / 0.166 |
| `Point` | 0.012 / 0.019 | 0.010 / 0.017 | 0.014 / 0.021 | 0.013 / 0.021 |
| `MultiPoint` | 0.009 / 0.014 | 0.009 / 0.015 | 0.011 / 0.018 | 0.020 / 0.029 |
| `LineString` | 0.009 / 0.014 | 0.009 / 0.014 | 0.012 / 0.018 | 0.011 / 0.016 |
| `Ring` | 0.008 / 0.013 | 0.009 / 0.014 | 0.012 / 0.017 | 0.015 / 0.021 |
| `MultiLineString` | 0.010 / 0.014 | 0.009 / 0.014 | 0.015 / 0.020 | 0.016 / 0.022 |
| `Polygon` | 0.010 / 0.014 | 0.010 / 0.014 | 0.013 / 0.018 | 0.016 / 0.021 |
| `MultiPolygon` | 0.016 / 0.022 | 0.016 / 0.022 | 0.026 / 0.029 | 0.023 / 0.026 |
| `Geometry` | 0.019 / 0.023 | 0.021 / 0.024 | 0.033 / 0.033 | 0.031 / 0.033 |
| `AggregateFunction(sum, UInt64)` | 0.099 / 0.039 | 0.103 / 0.043 | 0.094 / 0.031 | 0.119 / 0.048 |
| `AggregateFunction(sumWithOverflow, UInt64)` | 0.106 / 0.046 | 0.104 / 0.046 | 0.099 / 0.040 | 0.164 / 0.076 |
| `AggregateFunction(sumKahan, UInt64)` | 0.105 / 0.043 | 0.107 / 0.045 | 0.095 / 0.034 | 0.086 / 0.035 |
| `AggregateFunction(avg, UInt64)` | 0.094 / 0.044 | 0.092 / 0.042 | 0.127 / 0.070 | 0.084 / 0.040 |
| `AggregateFunction(min, Int32)` | 0.022 / 0.013 | 0.019 / 0.013 | 0.028 / 0.015 | 0.027 / 0.016 |
| `AggregateFunction(max, Int32)` | 0.021 / 0.013 | 0.021 / 0.013 | 0.033 / 0.020 | 0.027 / 0.012 |
| `AggregateFunction(groupBitAnd, UInt64)` | 0.114 / 0.048 | 0.104 / 0.046 | 0.231 / 0.068 | 0.103 / 0.046 |
| `AggregateFunction(groupBitOr, UInt64)` | 0.107 / 0.040 | 0.103 / 0.046 | 0.086 / 0.034 | 0.110 / 0.046 |
| `AggregateFunction(groupBitXor, UInt64)` | 0.103 / 0.047 | 0.107 / 0.046 | 0.083 / 0.038 | 0.102 / 0.043 |
| `AggregateFunction(count)` | 0.087 / 0.050 | 0.081 / 0.048 | 0.082 / 0.049 | 0.065 / 0.033 |
| `AggregateFunction(count, UInt64)` | 0.078 / 0.046 | 0.081 / 0.047 | 0.106 / 0.056 | 0.095 / 0.052 |
| `AggregateFunction(sum, Nullable(UInt64))` | 0.123 / 0.061 | 0.104 / 0.052 | 0.091 / 0.034 | 0.103 / 0.054 |
| `Array(AggregateFunction(sum, UInt64))` | 0.065 / 0.046 | 0.058 / 0.039 | 0.051 / 0.039 | 0.072 / 0.048 |
| `SimpleAggregateFunction(any, UInt64)` | 0.050 / 0.053 | 0.051 / 0.054 | 0.051 / 0.057 | 0.053 / 0.057 |
| `SimpleAggregateFunction(anyLast, UInt64)` | 0.049 / 0.054 | 0.051 / 0.054 | 0.055 / 0.060 | 0.038 / 0.035 |
| `SimpleAggregateFunction(any_respect_nulls, Nullable(UInt64))` | 0.047 / 0.053 | 0.044 / 0.050 | 0.089 / 0.093 | 0.046 / 0.051 |
| `SimpleAggregateFunction(anyLast_respect_nulls, Nullable(UInt64))` | 0.047 / 0.053 | 0.044 / 0.050 | 0.037 / 0.042 | 0.025 / 0.027 |
| `SimpleAggregateFunction(min, Int64)` | 0.026 / 0.031 | 0.025 / 0.030 | 0.033 / 0.040 | 0.029 / 0.033 |
| `SimpleAggregateFunction(max, String)` | 0.065 / 0.078 | 0.061 / 0.074 | 0.082 / 0.103 | 0.038 / 0.045 |
| `SimpleAggregateFunction(sum, UInt64)` | 0.056 / 0.059 | 0.051 / 0.054 | 0.052 / 0.057 | 0.045 / 0.050 |
| `SimpleAggregateFunction(sumWithOverflow, UInt8)` | 0.026 / 0.032 | 0.025 / 0.033 | 0.051 / 0.062 | 0.020 / 0.024 |
| `SimpleAggregateFunction(groupBitAnd, UInt64)` | 0.050 / 0.053 | 0.049 / 0.053 | 0.055 / 0.057 | 0.056 / 0.060 |
| `SimpleAggregateFunction(groupBitOr, UInt64)` | 0.053 / 0.056 | 0.051 / 0.054 | 0.055 / 0.061 | 0.062 / 0.066 |
| `SimpleAggregateFunction(groupBitXor, UInt64)` | 0.049 / 0.052 | 0.051 / 0.053 | 0.056 / 0.062 | 0.060 / 0.063 |
| `SimpleAggregateFunction(sumMap, Map(Int32, Int64))` | 0.035 / 0.050 | 0.030 / 0.046 | 0.042 / 0.068 | 0.039 / 0.059 |
| `SimpleAggregateFunction(minMap, Map(Int32, Int64))` | 0.034 / 0.050 | 0.030 / 0.046 | 0.036 / 0.056 | 0.065 / 0.087 |
| `SimpleAggregateFunction(maxMap, Map(Int32, Int64))` | 0.034 / 0.049 | 0.030 / 0.047 | 0.040 / 0.064 | 0.040 / 0.062 |
| `SimpleAggregateFunction(groupArrayArray, Array(UInt64))` | 0.047 / 0.055 | 0.048 / 0.055 | 0.041 / 0.046 | 0.048 / 0.052 |
| `SimpleAggregateFunction(groupArrayLastArray(3), Array(UInt64))` | 0.048 / 0.057 | 0.048 / 0.054 | 0.048 / 0.052 | 0.043 / 0.049 |
| `SimpleAggregateFunction(groupUniqArrayArray, Array(UInt64))` | 0.047 / 0.055 | 0.048 / 0.054 | 0.036 / 0.040 | 0.046 / 0.050 |
| `SimpleAggregateFunction(groupUniqArrayArrayMap, Map(Int32, Array(Int64)))` | 0.039 / 0.049 | 0.034 / 0.047 | 0.044 / 0.052 | 0.043 / 0.052 |
| `SimpleAggregateFunction(timeSeriesGroupArray, Array(Tuple(UInt32, Float64)))` | 0.019 / 0.025 | 0.017 / 0.024 | 0.017 / 0.025 | 0.021 / 0.029 |

## Compact per type

Each cell gives the **read / combined** median ratios, in that order. Both ratios divide
ClickHouse time by CrystalClick time. The CSV includes absolute p50 and p95 values in ns.

| SQL type | Linux 26.12 | Linux 27.1 | macOS 26.12 | macOS 27.1 |
|---|---:|---:|---:|---:|
| `UInt8` | 1.853 / 2.527 | 2.052 / 2.754 | 1.905 / 2.655 | 1.842 / 2.599 |
| `UInt16` | 1.845 / 2.486 | 1.747 / 2.405 | 1.828 / 2.402 | 1.815 / 2.449 |
| `UInt32` | 1.339 / 1.286 | 1.173 / 1.260 | 1.716 / 2.231 | 1.875 / 2.352 |
| `UInt64` | 1.448 / 1.344 | 1.240 / 1.325 | 1.523 / 1.971 | 1.505 / 1.790 |
| `UInt128` | 0.069 / 0.078 | 0.065 / 0.074 | 0.207 / 0.217 | 0.104 / 0.112 |
| `UInt256` | 0.077 / 0.086 | 0.068 / 0.078 | 0.073 / 0.081 | 0.088 / 0.106 |
| `Int8` | 2.100 / 2.847 | 2.649 / 3.396 | 2.349 / 3.331 | 2.159 / 2.906 |
| `Int16` | 1.751 / 2.345 | 1.803 / 2.332 | 1.969 / 2.656 | 1.725 / 2.368 |
| `Int32` | 1.200 / 1.220 | 1.286 / 1.312 | 1.569 / 2.115 | 1.772 / 2.262 |
| `Int64` | 1.370 / 1.274 | 1.273 / 1.250 | 1.090 / 1.460 | 2.005 / 2.406 |
| `Int128` | 0.074 / 0.082 | 0.066 / 0.075 | 0.113 / 0.122 | 0.127 / 0.132 |
| `Int256` | 0.082 / 0.090 | 0.071 / 0.081 | 0.120 / 0.135 | 0.081 / 0.098 |
| `Float32` | 1.323 / 1.285 | 1.406 / 1.309 | 1.570 / 2.072 | 2.380 / 2.733 |
| `Float64` | 1.216 / 1.278 | 1.148 / 1.147 | 1.585 / 2.113 | 1.521 / 2.054 |
| `BFloat16` | 0.049 / 0.059 | 0.045 / 0.056 | 0.099 / 0.109 | 0.248 / 0.232 |
| `Bool` | 0.063 / 0.076 | 0.074 / 0.085 | 0.077 / 0.095 | 0.090 / 0.096 |
| `String` | 0.980 / 0.771 | 0.716 / 0.652 | 0.385 / 0.451 | 0.289 / 0.387 |
| `Date` | 0.112 / 0.116 | 0.142 / 0.138 | 0.087 / 0.081 | 0.065 / 0.077 |
| `Date32` | 0.042 / 0.052 | 0.038 / 0.048 | 0.099 / 0.103 | 0.082 / 0.070 |
| `DateTime` | 0.042 / 0.051 | 0.039 / 0.050 | 0.077 / 0.080 | 0.083 / 0.090 |
| `DateTime('UTC')` | 0.041 / 0.051 | 0.043 / 0.051 | 0.148 / 0.167 | 0.074 / 0.082 |
| `DateTime64(3)` | 0.044 / 0.054 | 0.045 / 0.055 | 0.085 / 0.097 | 0.066 / 0.076 |
| `DateTime64(9, 'UTC')` | 0.045 / 0.054 | 0.042 / 0.052 | 0.090 / 0.100 | 0.078 / 0.076 |
| `Time` | 0.046 / 0.055 | 0.057 / 0.065 | 0.084 / 0.091 | 0.074 / 0.076 |
| `Time64(3)` | 0.050 / 0.058 | 0.047 / 0.056 | 0.079 / 0.088 | 0.083 / 0.095 |
| `Time64(9)` | 0.050 / 0.059 | 0.046 / 0.055 | 0.108 / 0.114 | 0.074 / 0.084 |
| `UUID` | 0.112 / 0.119 | 0.127 / 0.134 | 0.179 / 0.176 | 0.133 / 0.143 |
| `IPv4` | 0.050 / 0.056 | 0.058 / 0.065 | 0.084 / 0.091 | 0.050 / 0.050 |
| `IPv6` | 0.069 / 0.073 | 0.078 / 0.080 | 0.148 / 0.145 | 0.092 / 0.098 |
| `FixedString(1)` | 0.051 / 0.076 | 0.048 / 0.079 | 0.107 / 0.127 | 0.073 / 0.095 |
| `FixedString(3)` | 0.069 / 0.098 | 0.134 / 0.078 | 0.104 / 0.133 | 0.070 / 0.097 |
| `FixedString(8)` | 0.069 / 0.088 | 0.062 / 0.084 | 0.111 / 0.125 | 0.100 / 0.118 |
| `FixedString(32)` | 0.102 / 0.121 | 0.092 / 0.112 | 0.159 / 0.166 | 0.244 / 0.277 |
| `FixedString(255)` | 0.202 / 0.190 | 0.132 / 0.139 | 0.195 / 0.214 | 0.105 / 0.141 |
| `Decimal(9, 3)` | 0.044 / 0.053 | 0.042 / 0.052 | 0.121 / 0.117 | 0.116 / 0.114 |
| `Decimal(18, 4)` | 0.051 / 0.060 | 0.049 / 0.058 | 0.097 / 0.109 | 0.112 / 0.117 |
| `Decimal(38, 5)` | 0.070 / 0.078 | 0.052 / 0.062 | 0.113 / 0.120 | 0.158 / 0.162 |
| `Decimal(76, 7)` | 0.074 / 0.083 | 0.063 / 0.074 | 0.110 / 0.125 | 0.094 / 0.109 |
| `Enum8('red' = -1, 'green' = 2, 'blue' = 7)` | 0.051 / 0.061 | 0.052 / 0.061 | 0.102 / 0.115 | 0.064 / 0.077 |
| `Enum16('red' = -300, 'green' = 2, 'blue' = 300)` | 0.072 / 0.080 | 0.064 / 0.057 | 0.093 / 0.105 | 0.246 / 0.247 |
| `IntervalNanosecond` | 0.050 / 0.059 | 0.048 / 0.057 | 0.103 / 0.111 | 0.089 / 0.098 |
| `IntervalMicrosecond` | 0.051 / 0.059 | 0.051 / 0.058 | 0.124 / 0.102 | 0.075 / 0.060 |
| `IntervalMillisecond` | 0.049 / 0.057 | 0.046 / 0.055 | 0.107 / 0.084 | 0.103 / 0.079 |
| `IntervalSecond` | 0.052 / 0.061 | 0.052 / 0.059 | 0.104 / 0.100 | 0.259 / 0.271 |
| `IntervalMinute` | 0.051 / 0.060 | 0.046 / 0.056 | 0.079 / 0.090 | 0.083 / 0.091 |
| `IntervalHour` | 0.051 / 0.060 | 0.047 / 0.057 | 0.072 / 0.080 | 0.070 / 0.080 |
| `IntervalDay` | 0.050 / 0.059 | 0.048 / 0.057 | 0.075 / 0.083 | 0.119 / 0.127 |
| `IntervalWeek` | 0.052 / 0.060 | 0.051 / 0.059 | 0.073 / 0.083 | 0.070 / 0.073 |
| `IntervalMonth` | 0.050 / 0.059 | 0.049 / 0.059 | 0.083 / 0.091 | 0.095 / 0.091 |
| `IntervalQuarter` | 0.052 / 0.061 | 0.049 / 0.059 | 0.046 / 0.049 | 0.082 / 0.087 |
| `IntervalYear` | 0.051 / 0.060 | 0.046 / 0.056 | 0.131 / 0.165 | 0.080 / 0.092 |
| `Nullable(Int64)` | 1.371 / 0.973 | 1.284 / 0.922 | 1.714 / 1.337 | 1.890 / 1.493 |
| `Nullable(String)` | 1.164 / 0.936 | 1.154 / 0.942 | 1.139 / 0.896 | 1.048 / 0.766 |
| `LowCardinality(String)` | 0.043 / 0.087 | 0.039 / 0.083 | 0.096 / 0.127 | 0.068 / 0.129 |
| `LowCardinality(Nullable(String))` | 0.026 / 0.058 | 0.024 / 0.059 | 0.039 / 0.079 | 0.041 / 0.081 |
| `LowCardinality(UInt64)` | 0.041 / 0.068 | 0.038 / 0.067 | 0.071 / 0.097 | 0.075 / 0.109 |
| `LowCardinality(Nullable(UInt64))` | 0.024 / 0.050 | 0.023 / 0.049 | 0.035 / 0.063 | 0.037 / 0.063 |
| `Array(UInt64)` | 0.280 / 0.338 | 0.962 / 0.807 | 1.109 / 0.843 | 1.383 / 0.916 |
| `Array(Nullable(Int64))` | 0.957 / 0.875 | 0.819 / 0.700 | 1.028 / 0.953 | 0.662 / 0.724 |
| `Array(Array(String))` | 0.698 / 0.502 | 0.288 / 0.340 | 0.581 / 0.503 | 0.517 / 0.506 |
| `Tuple(UInt64, String, Nullable(Int32))` | 0.852 / 0.917 | 0.388 / 0.520 | 0.573 / 0.737 | 0.757 / 0.882 |
| `Tuple(id UInt64, labels Array(String))` | 0.809 / 0.694 | 0.669 / 0.599 | 0.426 / 0.463 | 0.412 / 0.492 |
| `Map(String, Nullable(Int64))` | 0.020 / 0.041 | 0.014 / 0.033 | 0.016 / 0.030 | 0.019 / 0.038 |
| `Array(Tuple(id UInt64, label String))` | 0.784 / 0.582 | 0.349 / 0.455 | 0.519 / 0.559 | 0.459 / 0.565 |
| `Array(Nullable(Decimal(18, 4)))` | 0.020 / 0.030 | 0.018 / 0.029 | 0.016 / 0.023 | 0.025 / 0.036 |
| `Nested(id UInt64, label String, score Nullable(Int32))` | 0.012 / 0.020 | 0.010 / 0.018 | 0.012 / 0.020 | 0.009 / 0.018 |
| `Variant(String, UInt64)` | 0.047 / 0.060 | 0.049 / 0.064 | 0.054 / 0.072 | 0.056 / 0.072 |
| `Dynamic` | 0.080 / 0.109 | 0.077 / 0.099 | 0.085 / 0.125 | 0.093 / 0.136 |
| `JSON` | 0.039 / 0.041 | 0.027 / 0.032 | 0.031 / 0.040 | 0.032 / 0.041 |
| `JSON(max_dynamic_paths=8, id UInt64)` | 0.038 / 0.037 | 0.033 / 0.033 | 0.039 / 0.053 | 0.034 / 0.046 |
| `Array(JSON)` | 0.016 / 0.032 | 0.015 / 0.029 | 0.018 / 0.038 | 0.019 / 0.035 |
| `Array(Dynamic)` | 0.046 / 0.093 | 0.047 / 0.081 | 0.021 / 0.049 | 0.046 / 0.090 |
| `Array(Variant(String, UInt64))` | 0.030 / 0.045 | 0.029 / 0.044 | 0.021 / 0.027 | 0.039 / 0.056 |
| `QBit(Int8, 16)` | 0.018 / 0.106 | 0.015 / 0.107 | 0.009 / 0.051 | 0.013 / 0.095 |
| `QBit(BFloat16, 16)` | 0.016 / 0.094 | 0.012 / 0.096 | 0.011 / 0.077 | 0.013 / 0.109 |
| `QBit(Float32, 16)` | 0.013 / 0.087 | 0.010 / 0.089 | 0.012 / 0.085 | 0.009 / 0.086 |
| `QBit(Float64, 16)` | 0.011 / 0.079 | 0.008 / 0.078 | 0.010 / 0.068 | 0.006 / 0.055 |
| `QBit(Int8, 16, 8)` | 0.019 / 0.122 | 0.016 / 0.120 | 0.028 / 0.188 | 0.016 / 0.121 |
| `Nullable(QBit(Float32, 16))` | 0.009 / 0.052 | 0.006 / 0.050 | 0.006 / 0.041 | 0.005 / 0.031 |
| `Array(QBit(Float32, 16))` | 0.010 / 0.072 | 0.008 / 0.072 | 0.011 / 0.074 | 0.008 / 0.068 |
| `Point` | 0.009 / 0.015 | 0.009 / 0.016 | 0.007 / 0.013 | 0.009 / 0.017 |
| `MultiPoint` | 0.005 / 0.010 | 0.005 / 0.010 | 0.010 / 0.018 | 0.007 / 0.014 |
| `LineString` | 0.005 / 0.010 | 0.005 / 0.011 | 0.006 / 0.012 | 0.012 / 0.025 |
| `Ring` | 0.005 / 0.010 | 0.005 / 0.010 | 0.006 / 0.011 | 0.014 / 0.025 |
| `MultiLineString` | 0.006 / 0.011 | 0.006 / 0.011 | 0.007 / 0.012 | 0.008 / 0.015 |
| `Polygon` | 0.006 / 0.011 | 0.006 / 0.010 | 0.006 / 0.010 | 0.008 / 0.014 |
| `MultiPolygon` | 0.008 / 0.014 | 0.007 / 0.014 | 0.010 / 0.019 | 0.011 / 0.016 |
| `Geometry` | 0.006 / 0.011 | 0.010 / 0.015 | 0.004 / 0.006 | 0.013 / 0.016 |
| `AggregateFunction(sum, UInt64)` | 0.116 / 0.044 | 0.094 / 0.037 | 0.058 / 0.023 | 0.103 / 0.041 |
| `AggregateFunction(sumWithOverflow, UInt64)` | 0.127 / 0.047 | 0.106 / 0.040 | 0.083 / 0.032 | 0.095 / 0.040 |
| `AggregateFunction(sumKahan, UInt64)` | 0.066 / 0.031 | 0.068 / 0.033 | 0.097 / 0.035 | 0.092 / 0.043 |
| `AggregateFunction(avg, UInt64)` | 0.089 / 0.041 | 0.086 / 0.040 | 0.083 / 0.039 | 0.080 / 0.037 |
| `AggregateFunction(min, Int32)` | 0.017 / 0.010 | 0.016 / 0.010 | 0.022 / 0.012 | 0.026 / 0.015 |
| `AggregateFunction(max, Int32)` | 0.015 / 0.010 | 0.017 / 0.010 | 0.025 / 0.015 | 0.022 / 0.013 |
| `AggregateFunction(groupBitAnd, UInt64)` | 0.126 / 0.046 | 0.106 / 0.041 | 0.084 / 0.032 | 0.121 / 0.042 |
| `AggregateFunction(groupBitOr, UInt64)` | 0.115 / 0.043 | 0.093 / 0.036 | 0.089 / 0.035 | 0.081 / 0.025 |
| `AggregateFunction(groupBitXor, UInt64)` | 0.124 / 0.046 | 0.103 / 0.040 | 0.081 / 0.033 | 0.101 / 0.039 |
| `AggregateFunction(count)` | 0.070 / 0.041 | 0.142 / 0.040 | 0.106 / 0.054 | 0.114 / 0.058 |
| `AggregateFunction(count, UInt64)` | 0.080 / 0.048 | 0.189 / 0.065 | 0.135 / 0.057 | 0.102 / 0.050 |
| `AggregateFunction(sum, Nullable(UInt64))` | 0.137 / 0.058 | 0.105 / 0.046 | 0.108 / 0.051 | 0.094 / 0.047 |
| `Array(AggregateFunction(sum, UInt64))` | 0.043 / 0.030 | 0.043 / 0.031 | 0.045 / 0.033 | 0.070 / 0.045 |
| `SimpleAggregateFunction(any, UInt64)` | 0.070 / 0.072 | 0.054 / 0.057 | 0.048 / 0.053 | 0.052 / 0.056 |
| `SimpleAggregateFunction(anyLast, UInt64)` | 0.077 / 0.077 | 0.062 / 0.064 | 0.046 / 0.052 | 0.054 / 0.058 |
| `SimpleAggregateFunction(any_respect_nulls, Nullable(UInt64))` | 0.034 / 0.041 | 0.034 / 0.041 | 0.026 / 0.034 | 0.028 / 0.035 |
| `SimpleAggregateFunction(anyLast_respect_nulls, Nullable(UInt64))` | 0.033 / 0.040 | 0.033 / 0.040 | 0.019 / 0.023 | 0.039 / 0.044 |
| `SimpleAggregateFunction(min, Int64)` | 0.027 / 0.033 | 0.026 / 0.032 | 0.034 / 0.041 | 0.016 / 0.020 |
| `SimpleAggregateFunction(max, String)` | 0.035 / 0.049 | 0.028 / 0.042 | 0.053 / 0.077 | 0.070 / 0.096 |
| `SimpleAggregateFunction(sum, UInt64)` | 0.064 / 0.066 | 0.053 / 0.057 | 0.044 / 0.048 | 0.025 / 0.026 |
| `SimpleAggregateFunction(sumWithOverflow, UInt8)` | 0.033 / 0.038 | 0.032 / 0.037 | 0.029 / 0.035 | 0.053 / 0.062 |
| `SimpleAggregateFunction(groupBitAnd, UInt64)` | 0.077 / 0.078 | 0.061 / 0.063 | 0.042 / 0.043 | 0.117 / 0.117 |
| `SimpleAggregateFunction(groupBitOr, UInt64)` | 0.076 / 0.077 | 0.063 / 0.065 | 0.049 / 0.056 | 0.063 / 0.065 |
| `SimpleAggregateFunction(groupBitXor, UInt64)` | 0.073 / 0.074 | 0.063 / 0.065 | 0.049 / 0.055 | 0.055 / 0.058 |
| `SimpleAggregateFunction(sumMap, Map(Int32, Int64))` | 0.021 / 0.038 | 0.018 / 0.037 | 0.021 / 0.047 | 0.020 / 0.046 |
| `SimpleAggregateFunction(minMap, Map(Int32, Int64))` | 0.021 / 0.038 | 0.019 / 0.038 | 0.023 / 0.050 | 0.018 / 0.043 |
| `SimpleAggregateFunction(maxMap, Map(Int32, Int64))` | 0.021 / 0.038 | 0.019 / 0.037 | 0.022 / 0.050 | 0.041 / 0.071 |
| `SimpleAggregateFunction(groupArrayArray, Array(UInt64))` | 0.040 / 0.049 | 0.040 / 0.048 | 0.032 / 0.040 | 0.034 / 0.041 |
| `SimpleAggregateFunction(groupArrayLastArray(3), Array(UInt64))` | 0.038 / 0.048 | 0.039 / 0.047 | 0.031 / 0.039 | 0.036 / 0.042 |
| `SimpleAggregateFunction(groupUniqArrayArray, Array(UInt64))` | 0.039 / 0.048 | 0.040 / 0.048 | 0.026 / 0.032 | 0.032 / 0.039 |
| `SimpleAggregateFunction(groupUniqArrayArrayMap, Map(Int32, Array(Int64)))` | 0.026 / 0.040 | 0.023 / 0.038 | 0.019 / 0.028 | 0.022 / 0.033 |
| `SimpleAggregateFunction(timeSeriesGroupArray, Array(Tuple(UInt32, Float64)))` | 0.010 / 0.018 | 0.011 / 0.019 | 0.009 / 0.017 | 0.010 / 0.020 |
