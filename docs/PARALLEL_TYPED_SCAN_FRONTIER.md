# Parallel typed scan and read comparison

The sequential reference is `main` at
`09d3d955f0b3cd37d1e114525d4f7e16d7a9e4f5`.

## Scan contract

`TypedPartTable#scan_typed_parallel` assigns nonempty physical marks of
selected immutable Wide and Compact parts to workers in round-robin order.
It accepts 1–32 workers, capped by the number of those marks.
`OfflineTable#scan_typed_parallel` uses the same catalog resolution and DDL
checks as `scan_typed`. A request for one worker runs the scan on the caller.
With execution contexts enabled, a single nonempty mark also takes this
path. The threaded path admits exact
`UInt8`–`UInt64`, `Int8`–`Int64`, `Float32`, and `Float64` columns in ordinary
parts with Crystal execution contexts enabled. It also admits one root JSON
column with Advanced SharedData v2 or v3 and two buckets in Compact MRK4
parts, or one root `LowCardinality(String)` in Compact MRK3 and MRK4 parts
on little-endian hosts. Either selection can include ordinary `UInt64`
columns. The exact ordinary `UInt64` and `Array(Nullable(UInt64))` pair
also supports Compact MRK4 parts on little-endian Unix hosts. The threaded
path rejects projection children and flattened `Nested` bindings.
See the [shared JSON part plan](COMPACT_TYPED_READER_FRONTIER.md#shared-advanced-json-part-plan)
and the [LowCardinality scan profile](#public-compact-lowcardinalitystring-parallel-scan)
and [nullable-array scan profile](#parallel-compact-uint64-and-nullable-array-scans).

Each worker decodes on its own system thread with private decode state. The
calling fiber consumes one physical mark at a time in source order, with the
same batch boundaries and offsets as `scan_typed`. Other workers can decode
their next assigned mark during each callback. A worker has at most one
outstanding batch and may reuse its buffers when the callback returns.
Workers on one Compact part share its file, record, decoded-byte, and
result-byte allowances across the complete worker group. For the
[retained LowCardinality reader](#reusing-an-admitted-compact-reader), each
scan starts with the charges incurred at admission. Other Compact profiles
use the reader's cumulative transport budget.
Operation exit waits for all scan work after normal completion, early exit,
and decoder or callback failures. Keep selected part files stable for the
lifetime of the reader and use a separate reader for each concurrent scan.

For the admitted ordinary, direct `UInt64` Compact path on little-endian
hosts, the workers borrow the table's selected column bindings and mark grid
for that physical context. Each worker owns its decode workspace. Compact
Advanced JSON workers also share the authenticated part plan. The caller
validates the source again after any prefetch and before each callback.

### Direct Compact UInt64 batches

An ordinary exact `UInt64` column in an admitted Compact MRK3 or MRK4
part uses the existing serialization profile, substream roster, and row
grid checks. For each selected mark, its physical interval must contain
exactly `rows * sizeof(UInt64)` logical bytes. The checked compressed-range
reader verifies the touched frames and charges the same shared transport
budget. All selected columns are validated for the mark before its first
callback. Wrapped types and projection children use their established
decoders.

On little-endian hosts, scans selecting only admitted ordinary `UInt64`
columns borrow typed slices from one slab per worker. The slab grows on
demand and can be reused across marks and parts. A worker keeps the current
mark in it through the last callback's acknowledgement. Complete LZ4 and
ZSTD frames decode straight into the selected column's slice after
checksum verification. Partial frames and Delta/ZSTD use a separate reusable
decode workspace, followed by a copy of the selected interval. Transport
and aggregate mark limits still apply. If the current mark's materialization
allowance accommodates only the detached result, the scan uses that path.
Mixed selections dispatch to the per-column readers. Callers must copy values
they retain beyond the callback.

When all selected columns are ordinary `UInt64` on a little-endian host,
table admission builds one mark grid and one `data.bin` frame index per
part. Full, window, and candidate-mark scans open one read-only `data.bin`
mapping per part read.
The scan checks the mapped headers against the admitted index and verifies
each accessed frame's checksum before decompression. The transport budget
charges the mapping and header pass once per scan and accumulates decode
work and result bytes across selected ranges and workers. The mapping stays
valid through the last scheduled worker's read. Cancellation and failure
join the workers before closing any remaining mappings.

Guard checks cover both mark layouts, exact batch offsets and values,
checksum corruption, inconsistent interval width, and budget exhaustion
before a callback sees the affected mark. The slab tests also cover
reentrant serial calls and distinct worker storage across parts. Reverting
the slab change restores the detached range buffers from `d46b678`.

### Wide reader admission

An ordinary parallel Wide scan of direct primitive numeric columns with
`.mrk2` marks shares the admitted part metadata, stream mark offsets, and
read-only data mappings between workers. Admission validates the selected
columns and their common row grid. A touched part opens one mapping per
selected data file and closes them after its last assigned worker finishes.
Each worker keeps its decode storage private and checks its selected data
ranges. The part files must stay immutable for the reader's lifetime.

A retained `TypedPartTable` also reuses admitted Wide metadata and mark
indexes across sequential calls to `scan_typed_parallel`. Each call opens
its own data mappings and uses exclusively owned decode storage. Open a new
reader when the selected parts or columns change. The catalog convenience
methods open a new reader for each call.

### Direct Wide UInt64 batches

When every selected part is ordinary Wide `.mrk2` and every selected
column is a direct `UInt64`, the parallel typed scan uses the checked
Wide mark-range reader on each worker, including the one-worker path.
Each worker reuses one frame decode workspace and writable storage for the
selected columns, sized to its largest assigned mark. Every selected part
passes backend preflight before the first callback. The worker validates the
full range for every selected column before publishing the first batch from
that mark. The callback receives `Slice(UInt64)` views over the corresponding
rows with the same batch limits, source order, and coordinates as the
general typed scan. The worker keeps the current mark through its last
callback acknowledgement. A direct batch stores the window into the
worker's selected slices and uses the admitted column metadata. The
ordinary `values_for` accessors read that window without constructing
per-batch slice arrays or the generic typed-carrier maps.

Repeated scans can borrow typed value and decode buffers from four
process-wide workspace slots. Each idle slot retains at most 512 KiB of
buffer payload. Busy slots and additional workers use scan-local buffers.
Oversized workspaces are dropped when released. Mappings belong to each
scan.

This path inherits the ordinary Wide data-frame verification policy.
The checked range reader validates frame sizes and boundaries and the exact
logical width of each mark. With `SizeChecked` admission the reader also
checks persisted file sizes.

### Retaining parallel workers

Repeated direct Wide UInt64 scans can lease one bounded group of isolated
workers and their channels for requests of two to four workers with two
or more nonempty marks. One-worker scans run on the caller. A busy group,
a larger request, or a selection outside the direct Wide UInt64 path uses
the existing scan-owned workers.
The lease covers the entire batch and acknowledgement exchange. Every
dispatched job releases its resources before the caller closes the residual
scan mappings and returns the group. The group holds no part images or user
callbacks between scans.

Admission requires a matched before-and-after scan on the pinned Wide
part, plus reuse across different readers and worker counts, reentrancy
while a callback has writable slices, and successful reuse after callback
failure, early exit, and decoder corruption. Reverting this slice restores
the scan-owned execution contexts and channels from `9b08b1e`.

## Comparison contract

- Scan the same ClickHouse-generated local Wide and Compact part files, with
  positive and negative checks for both layouts. Pin the reference revision,
  tool versions, codecs, types, mark layout, and worker counts. Bound scratch
  storage to one disposable work directory.
- Time the same external request-to-complete-response interval with a monotonic
  clock and preconnected loopback HTTP sockets. Warm the shared fixture and
  alternate the two engines' order across repeated samples. The processes are
  already running and the part metadata is loaded before the timer.
- Match output and compressed-block checksum policy within each layout. Use
  `checksum_on_read=0` on ClickHouse for Wide and `checksum_on_read=1` for
  Compact. The pinned Crystal Wide path checks framing and sizes. The Compact
  path also verifies the data-frame checksum. Check the exact decoded sequence
  and part identity outside the timed interval. Each engine retains its own
  decode, bounds, and scheduling implementation.

The reduction consumes both `UInt64` columns. It returns six `UInt64`
values in a 48-byte RowBinary response. The values are the count, key sum,
value sum, sum of the bitwise XOR, value minimum, and value maximum. Crystal
runs the reducer on the calling fiber. The native query runs through the
server's query pipeline. Each Crystal request uses a fresh selected-part reader
prepared outside the timer, so the Compact transport budget belongs to one
scan. The timed request includes any per-worker reader creation in Crystal
and per-query planning in ClickHouse, along with the read, reduction, and
loopback HTTP request and response. Native query-result, query-condition,
uncompressed, and deserialization-prefix caches are disabled. The OS page
cache is warm.

### Compressed-block checksum control

The official ClickHouse 26.10.1.1201 binary has SHA-256
`5bb43958f4c0806cc363b84b9858e7206e56ac80263a24acc704271322e531ae`.
On disposable 2,048-row LZ4 parts, changing just the first compressed frame's
checksum byte made `checksum_on_read=1` fail with `CHECKSUM_DOESNT_MATCH`.
`checksum_on_read=0` preserved `(count(), sum(id), sum(value))` at
`(2048, 2098176, 6294528)`. Wide MRK2 had four frames in the modified stream.
Compact MRK3 and MRK4 each had eight in `data.bin`. `CHECK TABLE` reported
success on every original part and a failed result row on every modified
part. Its exit status was zero even when its result reported a mismatch.
On the modified Wide part, the Crystal typed scan produced the original
aggregate. The Crystal Compact typed scan raised `CorruptPartError` with
`compressed frame checksum mismatch` on the same single-byte fault.

### Direct reader comparison contract

The direct comparison uses the same generated Wide MRK2 and Compact MRK3
parts, two ordinary `UInt64` columns, and an explicit ordered list of
complete positive marks. Both runners read the same contiguous slices of
that list with one or four workers and verify the compressed data frame
checksums during the scan.

Startup admits the immutable part and allocates the output buffers. Crystal
Wide retains its selected column readers and one mapping per selected
column across commands. Its one-time admission timer covers opening the
readers and validating the selected mark grid. The mapping timer covers
opening the data image before the first scan. The worker preparation timer
covers Wide's typed scratch allocation, decode workspace initialization, and
parallel worker readiness before `READY`. The decode workspace allocates
its byte storage on the first frame that needs it. ClickHouse retains the
storage context and builds fresh reader cursors for each scan. Crystal
Compact prepares a fresh typed table, mark grid, frame index, and transport
budget for each scan. Per-scan preparation
is timed separately. The scan timer covers dispatch and waiting for workers,
checksum verification, decompression, typed batches, and one copy of each
batch into the ordered output buffers. For scan-owned workers it includes
their startup and joins.
It includes stream opens and closes performed within that interval.
ClickHouse calls `IMergeTreeReader::readRows` once per selected mark and
continues the reader across consecutive marks. It uses synchronous `pread`
with asynchronous mark loads and reader caches disabled. Crystal Wide
workers borrow the same read-only data views through each scan. Crystal
Compact uses one mapping per part and a decode workspace per worker, then
yields batches of at most 4,096 rows. Each runner validates the complete
output against the column-major fixture oracle after stopping the timer.
Parent-side checks require the same observed marks per worker and unchanged
part files. Warmups populate the OS page cache. Two-runner comparisons
alternate order. Comparisons that include a second Crystal binary cycle
through the six runner orders.

Before timing, both runners must admit a part whose first compressed frame
differs by one checksum byte, then report a checksum error on `scan`. The
original parts must produce exact values. This gate qualifies data-frame
checksum coverage for the measured paths and fixture. The HTTP comparison
above uses its own Wide checksum policy.

Use a disposable ClickHouse source checkout at
`d9bcb5ab007f0f6299f7f973f2642245bab3d028` with its build dependencies.
Include the benchmark target at the end of the checkout's root
`CMakeLists.txt`, then build `clickhouse-read-rows` with the native
ClickHouse toolchain in Release mode. Use build and source paths without
spaces or shell metacharacters for the upstream build scripts. Run these
commands from the CrystalClick repository root. `bench_work` is a disposable
scratch directory, `bench_fixture` is the native fixture directory created
by `native-start` and `prepare` below, and `ch_src` is the source checkout.
Set `ch_clang` and `ch_clangxx` to the ClickHouse toolchain's compiler paths.
Stop the fixture servers before timing to exclude their background work.

```sh
printf '\ninclude("%s/CMakeLists.txt")\n' \
  "$PWD/benchmarks/clickhouse_read_rows" >> "$ch_src/CMakeLists.txt"
cmake -S "$ch_src" -B "$bench_work/ch-build" -G Ninja \
  -DCMAKE_C_COMPILER="$ch_clang" -DCMAKE_CXX_COMPILER="$ch_clangxx" \
  -DCMAKE_BUILD_TYPE=Release -DENABLE_TESTS=OFF \
  -DENABLE_BENCHMARKS=ON -DENABLE_LIBRARIES=OFF
cmake --build "$bench_work/ch-build" --target clickhouse-read-rows

mkdir -p "$bench_work/read-rows-tmp" "$bench_work/read-rows-cache"
TMPDIR="$bench_work/read-rows-tmp" CRYSTAL_CACHE_DIR="$bench_work/read-rows-cache" \
  crystal build --release benchmarks/read_rows_scan.cr -o "$bench_work/read-rows-crystal"

python3 -B scripts/parallel_scan_benchmark.py native-stop --root "$bench_fixture"
python3 -B scripts/read_rows_benchmark.py \
  --manifest "$bench_fixture/fixture-manifest.json" --scratch "$bench_work" \
  --crystal-bin "$bench_work/read-rows-crystal" \
  --cpp-bin "$bench_work/ch-build/clickhouse-read-rows" \
  --warmups 6 --repeats 32 --output "$bench_work/read-rows.json"
```

The report includes binary and part hashes, selected marks, p50 and p95 for
per-scan preparation, scan time, and their per-sample sum. It records Wide
reader admission and data mapping once per retained Crystal process. In
retained-worker mode it also records the worker preparation and the elapsed
time to `READY`.
ClickHouse storage context startup precedes the measured intervals. To test
gaps in the mark sequence, use
`--marks 0,2,4,7,8,10,13,15` on the 16-mark fixture.

Clang 23.1.5 on macOS required warning demotions scoped to three source files
with the pinned ClickHouse checkout. Add these CMake lines after the `dbms`
target is declared if that compiler treats the same diagnostics as errors.

```cmake
set_source_files_properties("${CMAKE_SOURCE_DIR}/src/Interpreters/executeQuery.cpp"
    TARGET_DIRECTORY dbms PROPERTIES COMPILE_OPTIONS "-Wno-error=unused-function")
set_source_files_properties("${CMAKE_SOURCE_DIR}/src/Interpreters/FileCache/FileCache.cpp"
    TARGET_DIRECTORY dbms PROPERTIES COMPILE_OPTIONS "-Wno-error=unreachable-code")
set_source_files_properties("${CMAKE_SOURCE_DIR}/src/Storages/MergeTree/MergeTreeData.cpp"
    TARGET_DIRECTORY dbms PROPERTIES COMPILE_OPTIONS "-Wno-error=unused-variable;-Wno-error=unused-parameter")
```

### Direct reader measurements

The initial run used CrystalClick at
`dfa0072cbbf8722d5a28c3a6d25705f59efd2ec5`, where the Wide benchmark opened
a pair of column readers per worker. It used an Apple M2 Max, macOS 26.6.2
arm64, and the external APFS fixture with a warm page cache. The ClickHouse
C++ runner linked the pinned source in Release mode with Clang 23.1.5 and
`ENABLE_LIBRARIES=OFF` (jemalloc disabled).
The Crystal runner used Crystal 1.22.3 `--release`, LLVM 23.1.5, and Boehm
8.2.12. Both read 131,072 rows of two `UInt64` columns in 16 marks of
8,192 rows, with identical files and mark assignments for each layout and
worker count. The decoded output per scan was 2 MiB.

Each track used six warmup pairs and 32 alternating measured pairs. The
scan p50 is the median and p95 is the 31st value in each sorted set of 32
samples. The total p50 is the median of each sample's preparation plus scan.
Times are in milliseconds.

| Part | Workers | Crystal scan p50 / p95 | ClickHouse scan p50 / p95 | Crystal total p50 | ClickHouse total p50 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Wide | 1 | 1.7855 / 2.1300 | 1.0075 / 1.0993 | 2.0868 | 1.0188 |
| Wide | 4 | 0.8595 / 1.0152 | 0.4717 / 0.5825 | 1.9173 | 0.4931 |
| Compact | 1 | 1.5450 / 2.2028 | 1.1464 / 1.2195 | 2.0440 | 1.1527 |
| Compact | 4 | 0.6805 / 0.8197 | 0.4296 / 0.4878 | 1.1514 | 0.4420 |

| Part | Crystal 1-to-4 scan speedup | ClickHouse 1-to-4 scan speedup | Crystal 1-to-4 total speedup | ClickHouse 1-to-4 total speedup |
| --- | ---: | ---: | ---: | ---: |
| Wide | 2.08× | 2.14× | 1.09× | 2.07× |
| Compact | 2.27× | 2.67× | 1.78× | 2.61× |

Every sample matched the ordered oracle. All first-frame checksum controls
passed. A second control flipped a checksum in mark 13. Both runners read
the exact selected rows when the mark was excluded and failed when it was
assigned to the fourth worker. A wrong output oracle also rejected clean
scans. A separate run on eight nonconsecutive marks passed for both layouts
and worker counts. Both part manifests matched before and after timing.

| Evidence | SHA-256 |
| --- | --- |
| ClickHouse readRows runner | `d1ce604c7f0a5a29d6d579103f908d68d7050ec07eac0208fe595e8b2d97183c` |
| Crystal direct reader runner | `0cd29d622a8c614638556200032d56a9aa7cbbda96366d36d39d246905c1e8d9` |
| Full-mark column-major oracle | `24c35659e776fe4a17d8686e55e5365348b0987f172fd657990216cef48b8b89` |
| Wide part file manifest | `2e55e9cbe502047752b136e25b707f68d72f183e365f0d7052a6278ce0bafc45` |
| Compact part file manifest | `80f5aaa885eae58e7e5d6888b28977888706d7100e91c5adcc7cb9309929c62a` |

### Wide shared admission comparison

Build a baseline from `dfa0072cbbf8722d5a28c3a6d25705f59efd2ec5` with the
same Crystal release flags as the current runner. Use the same fixture and
ClickHouse target as above.

```sh
git worktree add --detach "$bench_work/crystal-baseline" \
  dfa0072cbbf8722d5a28c3a6d25705f59efd2ec5
(
  cd "$bench_work/crystal-baseline" &&
  TMPDIR="$bench_work/read-rows-tmp" CRYSTAL_CACHE_DIR="$bench_work/read-rows-cache" \
    crystal build --release benchmarks/read_rows_scan.cr -o "$bench_work/read-rows-baseline"
)
python3 -B scripts/read_rows_benchmark.py \
  --manifest "$bench_fixture/fixture-manifest.json" --scratch "$bench_work" \
  --crystal-bin "$bench_work/read-rows-crystal" \
  --crystal-baseline-bin "$bench_work/read-rows-baseline" \
  --cpp-bin "$bench_work/ch-build/clickhouse-read-rows" \
  --layout wide --workers 1 --workers 4 --warmups 6 --repeats 36 \
  --output "$bench_work/wide-shared.json"
git worktree remove "$bench_work/crystal-baseline"
```

The comparison used the same Wide part and ClickHouse binary hashes as the
initial run. All three Release runners scanned marks 0 through 15, with
8,192 rows per mark and 131,072 rows of two `UInt64` columns. The fixture was
on the external APFS SSD with a warm OS page cache. Each worker track used
six warmup rounds and 36 recorded rounds. Each of the six runner orders
occurred six times in the recorded rounds.

Both Crystal versions prepare their selected readers inside the preparation
timer. ClickHouse retains the loaded storage part context and constructs
fresh readers inside that timer. Each total sample is its own preparation
plus scan. Times are in milliseconds.

| Runner | Workers | Prepare p50 | Scan p50 / p95 | Total p50 / p95 |
| --- | ---: | ---: | ---: | ---: |
| Crystal baseline | 1 | 0.2896 | 1.8000 / 2.1306 | 2.0907 / 2.4755 |
| Crystal shared | 1 | 0.2551 | 1.7926 / 2.1035 | 2.0626 / 2.3945 |
| ClickHouse readRows | 1 | 0.0086 | 1.0121 / 1.0931 | 1.0246 / 1.1268 |
| Crystal baseline | 4 | 1.0222 | 0.7396 / 0.9557 | 1.7635 / 2.0054 |
| Crystal shared | 4 | 0.2458 | 0.7302 / 0.9465 | 0.9909 / 1.2204 |
| ClickHouse readRows | 4 | 0.0195 | 0.4744 / 0.5077 | 0.4917 / 0.5280 |

| Runner | 1-to-4 scan p50 speedup | 1-to-4 total p50 speedup |
| --- | ---: | ---: |
| Crystal baseline | 2.43× | 1.19× |
| Crystal shared | 2.46× | 2.08× |
| ClickHouse readRows | 2.13× | 2.08× |

With four workers, shared admission improved preparation p50 by 4.16× and
total p50 by 1.78×. The observed scan p50 moved by 1.3%. Each of the three
runner positions gave preparation p50 between 0.996 and 1.031 ms for the
baseline and between 0.245 and 0.259 ms for the shared reader. The shared
Crystal scan took 1.54× the ClickHouse scan p50 with four workers, or 2.02×
including the per-scan preparation in both runners.

All 216 recorded scans matched the complete ordered oracle. Part-file hashes
were unchanged and all first-frame corruption controls passed. A separate
four-worker control flipped a checksum in mark 13. All three runners read
the exact rows when the mark was skipped and rejected the scan when the
fourth worker was assigned that mark. All three also rejected a wrong oracle.
The Release suite passed 48 examples. The `-Dwithout_mt` suite passed 12.
The admission spec checks single parsing of both selected
mark files and metadata for each of two distinct parts, exact values and batch
coordinates, a mixed numeric selection, and malformed metadata rejection.

| Evidence | SHA-256 |
| --- | --- |
| Crystal baseline runner | `7349305c0b818ec907b2384cd180d44be628996a030d23551add13f7428b6866` |
| Crystal shared runner | `3b4652c094d92fbd0670b9f33b569034765c6ec6de328a7fa64326a9010b3626` |
| Wide shared benchmark report | `306c9ede439fce802063bada0ab2bdc7b01fc7207f57b6e0e63d3e4589b92b95` |

### Wide stage profile

The profile uses the same direct storage read and ordered oracle as the
Wide shared admission comparison. Use one Release control and one
instrumented Release binary per engine. The driver interleaves all four
arms and retains preparation, scan, and per-worker stage samples. It
independently walks the LZ4 frame headers between each selected pair of
MRK2 boundaries and checks both the checksum and decode counts per worker.
It also checks typed and ordered output byte counts, exact output, and
checksum failure on the single-byte corruption control.

| Stage | Crystal Wide scan | ClickHouse Wide readRows |
| --- | --- | --- |
| Transport syscall | `mmap` and `munmap` | `pread` |
| File lifecycle | Data file size, open, descriptor stat, and close | Cached-path descriptor open and close, and observed descriptor stats |
| Checksum | `CityHashV1.hash128` | `CityHash_v1_0_2::CityHash128` |
| LZ4 | Token decode loop | Native LZ4 decoder call |
| Materialization copy | Decoded byte slices into the typed scratch | Copies from the decompressed buffer into the typed column |
| Ordered output copy | Typed scratch into the benchmark output | Typed column into the benchmark output |

The two transport clocks cover different system calls. Crystal counts mapped
lengths, and ClickHouse counts bytes returned by `pread`. A file-backed
mapping can fault on first access in a later stage. The copy counters
cover the two explicit boundaries above. Direct decode into the destination
is already in LZ4 and has a separate byte counter on the native arm.
The [native probe reference](../benchmarks/clickhouse_read_rows/PROFILE.md)
gives the exact source scopes. The additional Crystal dispatch timer covers
five type checks in each frame loop, a subset of reader control flow.

Each worker interval spans entry into its scan body through its exit,
including the reader cleanup in that body. The report retains stage sums
across all workers and stages along the last-finishing worker. For each
sample, scan wall time is time outside the worker envelope plus the delay
until the last-finishing worker starts, followed by that worker's body.
The worker body includes measured stages and a remainder. The caller's
launch and join clocks overlap worker activity. Join includes waiting for
workers, and the remainder includes uninstrumented work, scheduling delays,
and parts of the measurement overhead. Medians of individual stages can
come from different samples.

For retained Crystal workers, the profile's `launch_ns` measures dispatch
and `join_ns` measures the completion barrier. It records worker setup
separately and joins the retained contexts when the session ends.

Wide mapping work inside a scan appears in `shared_mmap`. Its open and
close intervals fall outside the workers' envelope. For scan-owned images
the validator checks one map and unmap per stream and the physical byte
lengths. For retained images it checks the startup counts and byte lengths
in `retained_mmap` and zero mapping work inside the scan. Both cases require
zero worker-side mmap calls. The stage results below used per-worker maps.

For Crystal, build a second runner with `-Dread_rows_profile`. On the
ClickHouse side, save the uninstrumented executable first, apply the
benchmark probes to the disposable pinned checkout, and enable the profile
option for the incremental build. Keep the same Release flags for each pair.
Set `ch_runner` to the executable produced by the configured CMake target.

```sh
cp "$ch_runner" "$bench_work/read-rows-clickhouse-control"
python3 -B benchmarks/clickhouse_read_rows/apply_profile_patch.py "$ch_src"
cmake -S "$ch_src" -B "$bench_work/ch-build" -DCLICKHOUSE_READ_ROWS_PROFILE=ON
cmake --build "$bench_work/ch-build" --target clickhouse-read-rows

TMPDIR="$bench_work/read-rows-tmp" CRYSTAL_CACHE_DIR="$bench_work/read-rows-cache" \
  crystal build --release -Dread_rows_profile benchmarks/read_rows_scan.cr \
  -o "$bench_work/read-rows-crystal-profile"

python3 -B scripts/read_rows_benchmark.py \
  --manifest "$bench_fixture/fixture-manifest.json" --scratch "$bench_work" \
  --crystal-bin "$bench_work/read-rows-crystal" \
  --crystal-profile-bin "$bench_work/read-rows-crystal-profile" \
  --cpp-bin "$bench_work/read-rows-clickhouse-control" --cpp-profile-bin "$ch_runner" \
  --layout wide --workers 1 --workers 4 --warmups 8 --repeats 48 \
  --output "$bench_work/read-rows-wide-profile.json"
```

#### Measurements

The campaign used the byte-identical Wide part from the shared admission
comparison on the same Apple M2 Max host with a warm OS page cache. Both
runners scanned marks 0–15, with 8,192 rows per mark and two `UInt64`
columns. Each run had eight warmup rounds and 48 measured rounds per
worker count, with each of the 24 runner orders appearing twice. A second
campaign reversed the worker-count order.

Crystal reopened the shared metadata and mark indexes in its preparation
timer. The native harness retained its loaded part context across requests
and constructed fresh readers in the same timer. The native reader used
`pread` with its usual descriptor cache and with prefetch disabled.

Control binaries, in milliseconds. The total is calculated per sample before
taking its quantiles.

| Runner | Workers | Prepare p50 | Scan p50 / p95 | Total p50 / p95 |
| --- | ---: | ---: | ---: | ---: |
| Crystal | 1 | 0.269 | 1.792 / 2.061 | 2.074 / 2.307 |
| ClickHouse `readRows` | 1 | 0.016 | 1.023 / 1.139 | 1.038 / 1.156 |
| Crystal | 4 | 0.246 | 0.742 / 0.974 | 0.993 / 1.228 |
| ClickHouse `readRows` | 4 | 0.020 | 0.481 / 0.542 | 0.501 / 0.566 |

The 1-to-4 scan p50 speedup was 2.42× in Crystal and 2.12× in ClickHouse.
Including preparation, the speedup was 2.09× and 2.07×, respectively.
Reversing the worker-count order gave scan p50s of 1.791 ms and 0.788 ms
in Crystal, and 1.047 ms and 0.474 ms in ClickHouse. The matching speedups
were 2.27× and 2.21×.

Instrumented stage p50, in microseconds on the last-finishing worker in each
sample. This is the sole worker in the one-worker track.

| Worker stage | Crystal 1 | ClickHouse 1 | Crystal 4 | ClickHouse 4 |
| --- | ---: | ---: | ---: | ---: |
| Transport syscall | 16.3 | 67.8 | 13.0 | 48.7 |
| File lifecycle | 34.0 | 59.9 | 59.6 | 2.9 |
| CityHash128 | 277.2 | 77.9 | 79.4 | 20.6 |
| LZ4 | 1,210.9 | 678.6 | 316.2 | 177.5 |
| Materialization copy | 40.9 | 2.4 | 11.3 | 0.6 |
| Ordered output copy | 30.9 | 41.1 | 8.1 | 11.1 |
| Five Crystal type checks per frame | 31.0 | — | 9.6 | — |
| Other worker time | 165.3 | 124.6 | 64.1 | 167.6 |
| Worker body | 1,841.8 | 1,063.8 | 600.6 | 441.3 |

| Four-worker orchestration, p50 µs | Crystal | ClickHouse |
| --- | ---: | ---: |
| Outside the worker envelope | 21.8 | 35.8 |
| Last finisher's start delay relative to first start | 13.3 | 11.4 |
| Caller launch | 28.2 | 29.4 |
| Caller join, including waiting | 614.6 | 461.4 |

The two copy paths have different byte volumes. The native `readBig` loop
decoded 480 of the 512 frames directly into the typed columns, totaling
1,966,080 bytes. The remaining 131,072 bytes were copied from decoded buffers.
Crystal copied the full 2,097,152 decoded bytes into typed scratch. Both
harnesses copied the same 2,097,152 bytes into their ordered outputs.

Crystal mapped both column files per worker. The total mapped length was
1,386,725 bytes with one worker and 5,546,900 bytes with four. ClickHouse
returned 1,387,541 and 1,922,841 bytes from its `pread` calls, respectively.
The four-worker sum of lifecycle timers had a median of 288.1 µs in Crystal
and 80.5 µs in ClickHouse. Descriptor ownership can pass between ClickHouse
workers, so opens and closes balance across the scan even when individual
worker counts differ. The native probe observed four opens and four closes
in every one-worker sample and four to six of each with four workers. The
native descriptor stat hooks were idle on this fixture.

The reversed order reproduced the LZ4 and checksum gaps. At one worker the
paired profile-to-control scan ratios were 1.024–1.027 for Crystal and
1.031–1.037 for ClickHouse. With four workers the Crystal profile scan p50
was 0.673–0.682 ms and the control was 0.742–0.788 ms. The four-worker paired
ratios were 0.958–0.984 in Crystal and 1.009–1.032 in ClickHouse. Use the
instrumented results for stage attribution and the control results for total
latency and scaling.

All 768 recorded scans across the two campaigns matched the ordered oracle.
Both profile arms checked and decoded exactly 512 physical frames per scan,
with 128 per worker in the four-worker track. All first-frame checksum
controls passed. In a separate gapped scan, each runner gave the exact
selected rows when corrupt mark 13 was excluded, then rejected its checksum
when the mark was assigned to worker four. All four rejected a wrong output
oracle. The default Release parallel-scan specs passed 11 examples. The
Release LZ4 and mmap specs built with the profile flag passed 23 examples.

| Evidence | SHA-256 |
| --- | --- |
| Wide part file manifest | `2e55e9cbe502047752b136e25b707f68d72f183e365f0d7052a6278ce0bafc45` |
| Full-mark column-major oracle | `24c35659e776fe4a17d8686e55e5365348b0987f172fd657990216cef48b8b89` |
| Crystal control | `42254b66d7bdf7c9dc905203acced4586982746378f8c65d47b3d76de99e6950` |
| Crystal profile | `2a1d865f444fab47197d16aa1a4a6c3ac5dd1a026d140f29086e10289c2cbb5c` |
| ClickHouse control | `b0afd28ac3d810f1e7c5a43e070f85e47403f8da48de645d41951c33a97497bd` |
| ClickHouse profile | `e703fea5dc1de7dacebf90f717ec0cc47ad1903fa9f6b4c631fabc47e9eb1026` |
| Stage profile report | `d49c5642f41bf3b5801317fe5ff0af45ed42e81792decba6411c5d0f1588b66a` |
| Reversed-order report | `64082fbc3e32073aafdfe23dc87cf4a3e633b774a35d65058219d5953794d9fe` |

### Wide LZ4 padded copies

Checked reads of ordinary Wide `UInt64` streams use eight-byte copies for
short LZ4 literals and matches. Each stream's reusable decode workspace
reserves seven bytes past the logical frame end. A literal load requires
eight bytes inside the exact compressed frame. A match load requires a
distance of at least eight, so its source is initialized and disjoint from
the store. Long runs and short-distance matches use the bounded copy helpers.
Wide verifies CityHash128 before decoding and exposes the declared number of
decoded bytes to the mark reader.

An instrumented Crystal A/B used the same 512 physical LZ4 frames in every
sample, with 128 frames per worker in the four-worker track. Each track used
six warmup rounds and 24 alternating measured rounds. Median LZ4 time
summed across workers fell from 1.164 to 0.954 ms with one worker and from
1.263 to 1.029 ms with four. These sums measure decoder work across the group.

The uninstrumented comparison uses the same Wide MRK2 part as the stage
profile above. It reads two `UInt64` columns over 16 marks of 8,192 rows with
warm file pages. The Release runners are Crystal baseline `35849f1`, Crystal
with padded copies, and ClickHouse `readRows` at
`d9bcb5ab007f0f6299f7f973f2642245bab3d028`. Per worker count, each of the six
runner orders occurs once during the six warmup rounds and eight times during
the 48 measured rounds. The second run reverses the order of the worker-count
tracks. All runs used an Apple M2 Max and the external APFS SSD. Crystal
1.22.3 and the native compiler both used LLVM 23.1.5. The native runner
retains the storage context and uses synchronous `pread` with jemalloc
disabled. Total time adds each sample's preparation and scan intervals.
Times are in milliseconds.

| Worker order | Workers | Runner | Prepare p50 | Scan p50 / p95 | Total p50 / p95 |
| --- | ---: | --- | ---: | ---: | ---: |
| 1 → 4 | 1 | Crystal baseline | 0.2398 | 1.7409 / 2.1593 | 1.9832 / 2.4512 |
| 1 → 4 | 1 | Crystal padded | 0.2438 | 1.4912 / 1.8001 | 1.7547 / 2.0818 |
| 1 → 4 | 1 | ClickHouse `readRows` | 0.0094 | 0.9957 / 1.1332 | 1.0039 / 1.1451 |
| 1 → 4 | 4 | Crystal baseline | 0.2343 | 0.7727 / 0.9091 | 0.9854 / 1.1565 |
| 1 → 4 | 4 | Crystal padded | 0.2323 | 0.5822 / 0.8418 | 0.9486 / 1.0884 |
| 1 → 4 | 4 | ClickHouse `readRows` | 0.0173 | 0.4643 / 0.5277 | 0.4837 / 0.5499 |
| 4 → 1 | 4 | Crystal baseline | 0.2439 | 0.7448 / 0.9408 | 1.0000 / 1.2083 |
| 4 → 1 | 4 | Crystal padded | 0.2431 | 0.7452 / 0.8817 | 0.9645 / 1.1611 |
| 4 → 1 | 4 | ClickHouse `readRows` | 0.0177 | 0.4621 / 0.5398 | 0.4818 / 0.5611 |
| 4 → 1 | 1 | Crystal baseline | 0.2203 | 1.6889 / 1.9524 | 1.9162 / 2.2265 |
| 4 → 1 | 1 | Crystal padded | 0.2277 | 1.4509 / 1.7746 | 1.6765 / 2.0033 |
| 4 → 1 | 1 | ClickHouse `readRows` | 0.0091 | 0.9521 / 1.0675 | 0.9634 / 1.0783 |

The one-worker scan p50 fell by 14.1–14.3% across the two runs. The
four-worker scan p50 fell by 24.7% in the first run and was nearly equal in
the reversed run. Its p95 fell by 6.3–7.4% and its preparation-plus-scan
p50 fell by 3.6–3.7% across both runs. The median of paired baseline-to-padded
scan ratios was 1.17× in both one-worker tracks and 1.09–1.14× in the
four-worker tracks.

From one to four workers, padded Crystal scan p50 improved 2.56× in the
first run and 1.95× in the reversed run. ClickHouse improved 2.14× and
2.06×. Padded Crystal took 1.50–1.52× the ClickHouse scan p50 at one worker
and 1.25–1.61× at four. With preparation included, the ratios were
1.74–1.75× and 1.96–2.00×.

All 576 timed scans matched the exact ordered oracle, with identical mark
assignments and unchanged part files. The first-frame corruption controls
passed. All three runners returned the expected gapped scan with corrupt
mark 13 excluded, rejected the scan with that mark on worker four, and
rejected an incorrect output oracle. A malformed LZ4 match was rejected
before decompression with a stale checksum and during decompression after
the checksum was recomputed. The focused Release specs passed 83 examples.
The padded decoder also matched `liblz4` on 4,096 independently compressed
blocks with guard pages bounding the exact input and the padded output.

| Evidence | SHA-256 |
| --- | --- |
| Wide part file manifest | `2e55e9cbe502047752b136e25b707f68d72f183e365f0d7052a6278ce0bafc45` |
| Full-mark column-major oracle | `24c35659e776fe4a17d8686e55e5365348b0987f172fd657990216cef48b8b89` |
| Crystal baseline | `6c680afb67c431504703cd0461f3a94d3bf6641e6a69a39b56afa789d6d61d74` |
| Crystal padded | `ba43ef869ea23b9790b6b28f7d113181b493fc32e33b66aaa93abd72b0602a00` |
| ClickHouse `readRows` | `bdb72a790a8c196569f8c968d4309d9b68b97ce4e003ec7cb740be0097c522ac` |
| 1 → 4 report | `2861c4a226168b81c3cdec330443cf598445ccf98adb5ed59288ee4ecd8acdf2` |
| 4 → 1 report | `d7dcb559166dfae5e408285d4ce4fd294f0b5f5bd75bf9d295f844c38885c2bc` |
| Crystal LZ4 profile report | `7fb239626af96e1e64b43b26820c28f499a317d3a14a3a7d187beb445204e0c9` |

### Wide shared data mappings

The direct Wide `UInt64` runner opens both column files once per scan.
Each worker borrows the same read-only views and checks its selected
compressed frames with private decode storage. The scan interval includes
both opening the mappings and closing them after workers finish.

The comparison uses the same pinned ClickHouse `readRows` build
configuration, Wide MRK2 fixture, and 16 positive marks as the padded-copy
comparison. The Crystal baseline is `2a12eb1`, which already includes
the padded LZ4 decoder. The three uninstrumented Release runners each
read 131,072 rows from the same two `UInt64` streams, with the same
ordered output and checksum checks. The driver uses six warmup and 48
measured rounds per worker count. It balances all six runner orders and
reverses the order of the worker counts in a second run. To reproduce,
pass the baseline binary with `--crystal-baseline-bin` and select
`--layout wide --warmups 6 --repeats 48`.

The runs used warm file pages on an Apple M2 Max and external APFS SSD.
Crystal 1.22.3 and the native Release build used LLVM 23.1.5. ClickHouse
retains the storage context constructed before the timing loop and reads
with synchronous `pread`. Crystal preparation includes opening the
selected readers and parsing their marks. Total time adds each sample's
preparation and scan intervals. Times are in milliseconds.

| Worker order | Workers | Runner | Prepare p50 | Scan p50 / p95 | Total p50 / p95 |
| --- | ---: | --- | ---: | ---: | ---: |
| 1 → 4 | 1 | Crystal baseline | 0.2186 | 1.3989 / 1.6842 | 1.6311 / 1.9077 |
| 1 → 4 | 1 | Crystal shared mmap | 0.2229 | 1.3615 / 1.6007 | 1.6059 / 1.9042 |
| 1 → 4 | 1 | ClickHouse `readRows` | 0.0064 | 0.9165 / 1.0528 | 0.9226 / 1.0676 |
| 1 → 4 | 4 | Crystal baseline | 0.2261 | 0.7048 / 0.8323 | 0.9367 / 1.0748 |
| 1 → 4 | 4 | Crystal shared mmap | 0.2301 | 0.6381 / 0.7873 | 0.8548 / 1.0330 |
| 1 → 4 | 4 | ClickHouse `readRows` | 0.0159 | 0.4379 / 0.4814 | 0.4554 / 0.4988 |
| 4 → 1 | 4 | Crystal baseline | 0.2200 | 0.7065 / 0.8209 | 0.9265 / 1.0423 |
| 4 → 1 | 4 | Crystal shared mmap | 0.2189 | 0.6743 / 0.7781 | 0.8916 / 1.0000 |
| 4 → 1 | 4 | ClickHouse `readRows` | 0.0160 | 0.4357 / 0.5069 | 0.4526 / 0.5266 |
| 4 → 1 | 1 | Crystal baseline | 0.2187 | 1.4220 / 1.7533 | 1.6515 / 1.9955 |
| 4 → 1 | 1 | Crystal shared mmap | 0.2217 | 1.4407 / 1.7295 | 1.6687 / 1.9531 |
| 4 → 1 | 1 | ClickHouse `readRows` | 0.0083 | 0.9409 / 1.0985 | 0.9502 / 1.1050 |

With four workers, scan p50 fell by 4.6–9.5%, scan p95 by 5.2–5.4%,
and total p50 by 3.8–8.8%. Median paired baseline-to-candidate ratios
were 1.056× and 1.080×. With one worker the paired ratios were 0.998×
and 1.004×. The one-to-four worker scan speedup was 2.13–2.14× with shared
mmap and 2.09–2.16× with `readRows`. Crystal scan p50 was 1.49–1.53× the
native time with one worker and 1.46–1.55× with four workers. Including
preparation, those ratios were 1.74–1.76× and 1.88–1.97×.

The separate profiles counted pairs of mappings and unmaps below. Each
candidate scan mapped 1,386,725 bytes in total. All recorded checksum and
LZ4 counts agreed with the independently counted physical frame geometry.

| Selected marks | Workers | Baseline mmap pairs | Shared mmap pairs | Checksum and LZ4 calls each |
| --- | ---: | ---: | ---: | ---: |
| 16 consecutive marks | 1 | 2 | 2 | 512 |
| 16 consecutive marks | 4 | 8 | 2 | 512 |
| 8 gapped marks | 1 | 14 | 2 | 256 |
| 8 gapped marks | 4 | 16 | 2 | 256 |

All 576 timed scans matched the exact ordered oracle. Part manifests
matched before and after both campaigns, and every first-frame corruption
control failed with a data checksum error. In a separate gapped scan,
each runner returned the selected rows while excluding corrupt mark 13,
then reported a checksum error when that mark was assigned to worker four.
All three rejected a one-byte change to the output oracle.

The focused Wide, Compact, mmap, and LZ4 specs passed 81 examples. They
cover scan-owned lifetimes, callback cancellation and exceptions, and
partial mapping setup failure. The parallel mapping specs passed
13 examples with `-Dwithout_mt`. The Wide metadata admission specs
passed five examples, including a mixed primitive numeric selection.

| Evidence | SHA-256 |
| --- | --- |
| Wide part file manifest | `2e55e9cbe502047752b136e25b707f68d72f183e365f0d7052a6278ce0bafc45` |
| Full-mark column-major oracle | `24c35659e776fe4a17d8686e55e5365348b0987f172fd657990216cef48b8b89` |
| Crystal baseline | `101b223562679b6f517b8840373e99f219cc61c563a2abe21807e34fa19ffd95` |
| Crystal shared mmap | `e147d61348ecd90784a12c2aa828984a504994d2275205eba4bdff19d33ea3e2` |
| ClickHouse `readRows` | `e225dcf04ef451b064bff9f6b24eafa050eb28021bc6f7748f6f26d6c3b30ab9` |
| Crystal baseline profile | `8e000ca3b699c61658d3614df3fac58fe4e6b30f1d917756ed8aeb990452c9a4` |
| Crystal shared mmap profile | `fa0024f97e5c553a96db957613cd2f7d9bc173e6ac0014ced0b4f02800b4ec9b` |
| 1 → 4 report | `00888a9eae3bbe6d44c4b339c61e13599628c9cba7f81a0fdd126c4ca0a898ee` |
| 4 → 1 report | `2e0f9671c354b2310132cf4f6b0bac8eba2e533235da646a341d40dc3d7579cb` |

### Retaining Wide metadata across scans

Crystal `8d67d01` keeps the same validated Wide column readers for all
`scan` commands in one process. Reader admission parses part metadata and
the two selected `.mrk2` indexes and validates their row grid before
`READY`. Each scan maps the two data files, checks the compressed frames,
and materializes the selected rows with its own worker state.

Compare a Release build from `8d67d01` with `d2ff8c4`, which already shares
data mappings within one scan and admits the columns again for each scan
after its startup validation. Pass `d2ff8c4` with
`--crystal-baseline-bin` and use `--layout wide --require-admission --warmups 6
--repeats 48`. Set `--workers 4 --workers 1` for the reversed worker order.
The driver verifies consistent one-time
admission and zero per-scan reader preparation for the retained runner.
The ClickHouse runner loads the storage context before `READY`, prepares
fresh worker cursors for each scan, and uses synchronous `pread` with
the reader mark cache disabled. Each scan time includes checksum checks
and materialization in order, with bytewise oracle validation after the
timer stops.

The comparison on an Apple M2 Max used the same Wide MRK2 part file
manifest and oracle as the shared-mapping comparison. It read marks 0–15
and 131,072 rows of `pk` and `value`, both `UInt64`, on warm OS file pages.
The uninstrumented Release binaries used Crystal 1.22.3 and ClickHouse
`d9bcb5ab` with LLVM 23.1.5. Each worker order used six warmups and 48
measured rounds per worker count, balanced across all six runner orders.
The table pools the two worker orders, giving 96 samples per runner and
worker count. Times are in milliseconds. Each total adds that sample's
preparation and scan intervals.

| Workers | Runner | Prepare p50 / p95 | Scan p50 / p95 | Prepare + scan p50 / p95 |
| ---: | --- | ---: | ---: | ---: |
| 1 | Crystal `d2ff8c4` | 0.2291 / 0.2843 | 1.4948 / 1.7849 | 1.7409 / 2.0383 |
| 1 | Crystal retained | 0.0000 / 0.0000 | 1.4982 / 1.7398 | 1.4982 / 1.7398 |
| 1 | ClickHouse `readRows` | 0.0070 / 0.0139 | 0.9736 / 1.0478 | 0.9821 / 1.0590 |
| 4 | Crystal `d2ff8c4` | 0.2416 / 0.2843 | 0.6731 / 0.7988 | 0.9010 / 1.0678 |
| 4 | Crystal retained | 0.0000 / 0.0000 | 0.6620 / 0.7897 | 0.6620 / 0.7897 |
| 4 | ClickHouse `readRows` | 0.0172 / 0.0238 | 0.4316 / 0.4970 | 0.4491 / 0.5176 |

One-time Crystal admission took 0.3763–0.4084 ms across four fresh
processes. The driver verified the same reported duration in all 54
responses from each process. The pooled repeated preparation-plus-scan
p50 fell by 13.9% with one worker and 26.5% with four. Scan-only p50
varied between worker orders and remained within 2% of the pooled
Crystal baseline at both worker counts. Crystal scan p50 was 1.54× and
1.53× native for one and four workers, respectively. Increasing the
worker count cut scan p50 by a factor of 2.26 in both runners.

All 576 timed scans matched the oracle and observed the assigned mark
ranges. The part file manifest was unchanged after each campaign. All
first-frame checksum controls failed as expected. On disposable copies,
removing the `.mrk2` files after a successful scan left later retained
scans bytewise correct. The baseline failed to reopen the indexes. The
retained runner rejected a truncated index during admission. All three
runners detected a checksum change at mark 13 between scans when reading
that mark with one and four workers. Scans excluding the corrupted mark
still matched their oracle, and all three runners rejected a modified oracle.

The retained `TypedPartTable` regression checks W1/W4/W1 sequential scans
against the expected row batch coordinates and values. The Wide admission
spec passed five examples in Release mode and five with `-Dwithout_mt`.
In separate instrumented runs, two successive scans each with one and four
workers opened and closed two mappings per scan and checked 512 frame
checksums. The Compact direct runner returned exact results on two calls
and reported per-scan preparation on both.

| Evidence | SHA-256 |
| --- | --- |
| Wide part file manifest | `2e55e9cbe502047752b136e25b707f68d72f183e365f0d7052a6278ce0bafc45` |
| Full-mark column-major oracle | `24c35659e776fe4a17d8686e55e5365348b0987f172fd657990216cef48b8b89` |
| Crystal baseline | `efe909d10f27df5ed323b39f973590eff23884b63b00ab48188c43e033b91a0c` |
| Crystal retained | `8e01826fa848d24bafc9809fffd50d89a8c08226d9f21cd659cdbd8b872ba59e` |
| ClickHouse `readRows` | `7b418b6b770f72ba9b5ab593a33855de2b2f2ebd46058245b0d96bab7424eac8` |
| Benchmark driver | `1f34446b669d2d9134e2861fbcd69d1e8386e4d2b58d2146ec538fe6f2b8d3b7` |
| 1 → 4 report | `921870e4c994cb38d899f1c832251f2d0e9ef4e769b1cee14e23ecce134ce776` |
| 4 → 1 report | `8972d936197931a9c744508f7411dbd38a9e661498014c268968b7e9b57a242f` |

### Retaining Wide data mappings across scans

Baseline `8d67d01` already retains the admitted Wide metadata and marks.
A retained data image belongs to one runner session over the same immutable
part, with one mapping per selected file. Workers borrow its bytes during
each scan and keep their decode state private. The image closes after the
last worker joins on shutdown or error. The existing table facade scopes
ordinary parallel scans to their own mappings.

The retained image uses `PROT_READ | MAP_SHARED`. In the macOS APFS test,
a resident `MAP_PRIVATE` view continued to return the original checksum
byte after a same-inode write and `fsync`. The read-only shared view returned
the updated byte. The session assumes the part files keep their lengths
and identities. The corruption probe writes a single checksum byte to
the same inode and preserves the file length.

Time metadata admission and image opening separately from scan latency.
Compare uninstrumented Release binaries against the pinned native
`readRows` runner on the unchanged 16-mark Wide part. A secondary control
opens and closes `MAP_SHARED` views on every scan to isolate the effect of
lifetime from the mapping flags. Both worker orders must preserve exact
mark coverage, bytewise output, and checksum errors. Repeated scans must
avoid new mappings and recheck all selected frames. Reverting the runner
change restores scan-owned mappings.

Run the direct benchmark command above with the `8d67d01` Release baseline
and the retained-mapping Release candidate. Add `--crystal-baseline-bin`,
`--layout wide --require-retained-mmap --warmups 6 --repeats 48`, and run
both `--workers 1 --workers 4` and `--workers 4 --workers 1`. For the
same-flag control, rebuild `8d67d01` with `MAP_SHARED` in the offset-zero
`mmap` call in `MMapDataSource.open_mapped_file`. That build still maps and
unmaps both streams per scan.

The Apple M2 Max comparison used Crystal 1.22.3 and uninstrumented
ClickHouse `d9bcb5ab` built with LLVM 23.1.5. Each arm read the same
warm-cache Wide MRK2 part, marks 0–15 with 8,192 rows per mark, and both
`UInt64` columns. All six runner orders were balanced in each track. Each
row of the table pools 96 timings across the two worker orders. Times are
milliseconds. Total is computed by adding preparation and scan per sample.

| Workers | Runner | Prepare p50 / p95 | Scan p50 / p95 | Total p50 / p95 |
| ---: | --- | ---: | ---: | ---: |
| 1 | Crystal `8d67d01` | 0.0000 / 0.0000 | 1.5733 / 1.8039 | 1.5733 / 1.8039 |
| 1 | Crystal retained mmap | 0.0000 / 0.0000 | 1.4267 / 1.6538 | 1.4267 / 1.6538 |
| 1 | ClickHouse `readRows` | 0.0086 / 0.0166 | 1.0154 / 1.1098 | 1.0238 / 1.1251 |
| 4 | Crystal `8d67d01` | 0.0000 / 0.0000 | 0.6891 / 0.8733 | 0.6891 / 0.8733 |
| 4 | Crystal retained mmap | 0.0000 / 0.0000 | 0.5130 / 0.7419 | 0.5130 / 0.7419 |
| 4 | ClickHouse `readRows` | 0.0174 / 0.0241 | 0.4589 / 0.5092 | 0.4763 / 0.5300 |

One-time metadata admission took 0.360–0.453 ms and opening both mappings
took 0.032–0.055 ms across the candidate's four primary processes. Opening
the mappings leaves page faults to the first reads. The baseline maps and
unmaps inside the scan timer. Candidate unmapping happens after the scan
sequence. The native storage context is loaded before `READY`. Its per-scan
preparation measures cursor creation. The scan includes releasing the
reader cursors before the oracle check.

Retaining mappings lowered scan p50 by 9.3% at one worker and 25.6% at
four. The same-flag control lowered p50 by 7.6% and 14.7%, respectively.
Across the four campaigns, the candidate-to-native scan p50 ratio ranged
from 1.40× to 1.43× at one worker and from 1.09× to 1.21× at four. In the
primary pooled comparison, going from one to four workers sped up the
median scan by 2.28× for the baseline, 2.78× for the candidate, and
2.21× for `readRows`.

All 1,152 timed scans passed the exact row oracle and mark partition checks.
Every first-frame corruption control reported a checksum error. Both
Crystal arms and `readRows` detected an in-place checksum change at mark
13 between gapped scans at one and four workers. Each returned exact rows
when the selected marks excluded the damaged frame and rejected a modified
output oracle. The retained Crystal runner could read its admitted files
after both data paths were renamed on a disposable copy. `8d67d01` failed
when it tried to open those paths again. The original part manifest
remained unchanged throughout.

A diagnostic runner observed both mappings close on quit, EOF, invalid
command, startup failure, and checksum failure. An injected cleanup failure
left both the checksum and cleanup diagnostics available.

Separate profile runs used six warmup pairs and 12 measured pairs per
worker count. The median of the per-scan open and close interval sums was
90.8 µs at one worker and 74.3 µs at four for `8d67d01`. The candidate
opened two mappings covering 1,386,725 bytes at startup. Every measured
scan had zero mapping work and checked and decompressed all 512 selected
frames. The focused Wide and Compact mapping specs passed 10 examples in
Release mode and eight with `-Dwithout_mt`.

| Evidence | SHA-256 |
| --- | --- |
| Wide part file manifest | `2e55e9cbe502047752b136e25b707f68d72f183e365f0d7052a6278ce0bafc45` |
| Full-mark column-major oracle | `24c35659e776fe4a17d8686e55e5365348b0987f172fd657990216cef48b8b89` |
| Crystal `8d67d01` | `044c357c010fb26eff0bdc06b5c20acd9b0007fb1049ed7ae7e3b76b929d1cfb` |
| Crystal retained mmap | `9292f5d0434a8e1b7d28b133d84b21bdf9af877e90ea76a00c648b1e16d3210b` |
| Crystal scan-owned MAP_SHARED control | `3d67a4c76fa6e05ab5345cd15605cd9ea5613a02a5ef28156c77d17feb173503` |
| ClickHouse `readRows` | `0a8fa83318635e32c92178517fd4114ac0ac7887e9ecd279dc19fd5040415114` |
| Crystal `8d67d01` profile binary | `f161a958204821aed2686b04e5b84e545009779c64f17aa3ca043d261ef4956d` |
| Crystal retained mmap profile binary | `e62f18457178bb718b672a63555eab41359b17de52528e65489fb1e0da363790` |
| Benchmark driver | `47893c52529197be3afd002620dd76f0ca24313bc1d15f7e22d6e7642ac08959` |
| Primary 1 → 4 report | `9038082844e6452e9bbd07a890210a59c67ecc294e07414451fcd8370af35340` |
| Primary 4 → 1 report | `2c81a7cd5d32c2b2535ac1d22e49821e96c055b4dad0ea697489d60e78a966d2` |
| Same-flag 1 → 4 report | `ba5948fc90d3d6615b3dc3fa336f162df3cb1d42c00c7ade782ac9512e30f2e4` |
| Same-flag 4 → 1 report | `c685936e0830bf38a656733f5e2ba8274d5b748a227f5cb073c9590c85564c94` |

### Retaining Wide workers and scan buffers

The direct Wide runner admits one immutable part, fixed mark partitions,
and one output range per worker for the session. The one-worker path keeps
its scratch in the caller. The parallel path starts its workers before
`READY`. Each worker keeps its own typed scratch and decompression storage
across requests. It derives frame and mark positions again on every scan.
The caller verifies the complete ordered output after all workers finish.
Every scan checks the selected frame checksums again.

The runner accepts one scan at a time. A startup, scan, or protocol failure
ends the session. All started workers must stop and join before the runner
closes its data image. A failed scan must drain the dispatched work before
shutdown so that workers can finish reading their mappings. Reverting the
runner change restores fresh workers and scratch per scan.

Use the direct benchmark command above with the `7d339bd` Release baseline
and the retained-worker Release runner. Add `--crystal-baseline-bin`,
`--layout wide --require-retained-workers --warmups 6 --repeats 48`, and run
both `--workers 1 --workers 4` and `--workers 4 --workers 1`. Compare the
uninstrumented runs for p50 and p95. For a separate diagnostic run, use
`--warmups 1 --repeats 1` and replace the baseline option with
`--crystal-profile-bin` pointing to the retained runner built with
`-Dread_rows_profile`. The diagnostic checks direct scratch and decode
buffer addresses and capacities, worker counts, mapping counts, and
selected frame coverage on each repeated scan.

Measure worker setup before `READY`, alongside metadata admission and
mapping setup. Each of these three durations is measured once per process.
The scan timer includes dispatch and completion waiting for retained
Crystal workers. The native runner measures cursor creation separately on
every request. Its scan includes W4 thread launch and joins and reader resets.
Both runners verify the ordered output after their scan timer stops.

The Apple M2 Max run used Crystal 1.22.3 and ClickHouse `d9bcb5ab` with
LLVM 23.1.5. Each runner scanned the same warm-cache Wide MRK2 part at
marks 0–15. Each mark has 8,192 rows and two `UInt64` columns. Each
worker order used six warmups and 48 measured scans per runner and worker
count, balanced across the six possible runner orders. Each table row
pools 96 measurements. Times are in milliseconds. Total adds the
preparation and scan times within each sample before computing percentiles.

| Workers | Runner | Prepare p50 / p95 | Scan p50 / p95 | Total p50 / p95 |
| ---: | --- | ---: | ---: | ---: |
| 1 | Crystal `7d339bd` | 0.0000 / 0.0000 | 1.3994 / 1.6595 | 1.3994 / 1.6595 |
| 1 | Crystal retained workers | 0.0000 / 0.0000 | 1.3927 / 1.5800 | 1.3927 / 1.5800 |
| 1 | ClickHouse `readRows` | 0.0077 / 0.0127 | 0.9887 / 1.0755 | 0.9984 / 1.0848 |
| 4 | Crystal `7d339bd` | 0.0000 / 0.0000 | 0.5894 / 0.7673 | 0.5894 / 0.7673 |
| 4 | Crystal retained workers | 0.0000 / 0.0000 | 0.3949 / 0.6853 | 0.3949 / 0.6853 |
| 4 | ClickHouse `readRows` | 0.0172 / 0.0224 | 0.4572 / 0.5261 | 0.4741 / 0.5452 |

Retaining workers and scratch reduced Crystal's four-worker scan p50 by
33.0% and p95 by 10.7% relative to `7d339bd`. At four workers the candidate
scan p50 was 13.6% lower than the native runner's and p95 was 30.3% higher.
Both worker orders gave those directions. At one worker, retaining
scratch changed Crystal's scan p50 by less than 1%. Its scan p50 was
40.9% higher than the native runner's. Going from one to four workers sped
up the median scan by 3.53× for retained Crystal workers, 2.37× for the
Crystal baseline, and 2.16× for `readRows`.

The retained runner's one-time metadata admission took 0.369–0.437 ms and
mapping setup took 0.034–0.046 ms across all four candidate processes.
Preparing the inline worker took 4.7–5.3 µs. Starting the four workers
and allocating their typed scratch took 134.3–162.4 µs. Each worker range
has two process observations. The decoder backing buffer grows during the
first scan, which the latency campaign counts as a warmup.

| Workers | Crystal `7d339bd` start to `READY` | Crystal retained workers start to `READY` | ClickHouse `readRows` start to `READY` |
| ---: | ---: | ---: | ---: |
| 1 | 5.237–5.486 ms | 5.932–5.978 ms | 10.627–11.460 ms |
| 4 | 5.087–5.728 ms | 5.321–6.357 ms | 10.077–11.887 ms |

All 576 timed scans matched the ordered oracle and assigned marks. The
part manifest was unchanged and all first-frame checksum controls failed
as expected. The separate candidate profile verified 512 frame checksums
and 512 LZ4 decodes on each repeated scan, including 128 per worker in
the four-worker track. It observed two retained mappings and zero mapping
operations during the scans. Each worker kept a distinct scratch buffer of
8,192 `UInt64` values and a decode buffer of 4,103 bytes with the same
addresses across requests. The four contexts started once and remained
active throughout the profile session.

At both worker counts, all three runners rejected a same-inode checksum
mutation between two scans that selected mark 13. Gapped scans that omitted
mark 13 returned the exact selected rows before and after the same mutation.
All three runners rejected an oracle with one altered byte. The candidate's
Compact smoke scans at both worker counts returned all 131,072 rows and
reported per-scan preparation.

The focused worker spec checked thread and backing storage reuse and
blocked one worker while another failed to verify that the scan drains
every completion before raising. A separate diagnostic runner observed
all started contexts stop before closing the mappings on quit, EOF,
invalid commands, partial worker startup failure, and an in-session
checksum failure. An injected mmap cleanup failure preserved both error
diagnostics. The Release mapping, streaming, LZ4, and compressed block
specs passed 50 examples.

| Evidence | SHA-256 |
| --- | --- |
| Wide part file manifest | `2e55e9cbe502047752b136e25b707f68d72f183e365f0d7052a6278ce0bafc45` |
| Full-mark column-major oracle | `24c35659e776fe4a17d8686e55e5365348b0987f172fd657990216cef48b8b89` |
| Crystal `7d339bd` | `ed6b2aa0cdf5e06a0b80dcfeb178abcb687700e1f54d7c0664b8690cb0560d85` |
| Crystal retained workers | `f98a5246b5c2946e788cc170cc5799ae6ebd84193a1610a843170c0fcf34f617` |
| Crystal retained workers profile | `b2bf1a5ad14c1a9731d25740b4749af61b7639a93c987ec0b3ae80ab88f34f74` |
| ClickHouse `readRows` | `86f1823a7d2e051e9cce9608e9058dc60c7c366b0e5d629fcf045736680a47fa` |
| Benchmark driver | `e3ab11714f4327d22c39aecb1d5fdd08db56e49a41a283f84f0f1d72829d1b47` |
| 1 → 4 report | `9af0eff907bac129969663102eebbd2e6fae833065d6f8310f7e9f334a5798c9` |
| 4 → 1 report | `9ec61138281cf3eee81b8f058d151203598d6088f9ab95f32d73fe37aef9b25d` |
| Candidate profile report | `c39cbcda4d25c6d072b33ace15a55269db684376ca9d1492917b3509632add33` |
| Wide integrity probes and Compact smoke report | `8390ed783282e1f15f373de028dc17fff99e1de64e38be8fd55a8160375bc4c5` |

### Four-worker Wide scan tail

The retained-worker `8c79d1b` and ClickHouse `d9bcb5ab` Release runners
read the same warm-cache Wide MRK2 part described above. The 16 marks
were partitioned into four consecutive ranges of four marks. Each scan
verified 512 compressed LZ4 frames and materialized 131,072 rows of two
`UInt64` columns. The benchmark checked the complete ordered output after
the timer. Both runners rejected a modified frame checksum on a separate
copy, and the measured part manifest stayed unchanged.

Run the direct benchmark command with `--layout wide --workers 4
--require-retained-workers --warmups 12 --repeats 240` and the two plain
binaries. Two blocks alternated runner order and started with opposite
runners. The second block enumerated the benchmark driver's runner
permutations in reverse. Times below are in microseconds. The p95 is the
228th sorted sample in each block. Fresh native cursor preparation was
separate from the scan, with a median of 14.1–15.6 µs. Crystal retained
its metadata, mappings, and worker state for the entire session.

| First runner | Crystal scan p50 / p95 | ClickHouse scan p50 / p95 | Crystal p95 excess |
| --- | ---: | ---: | ---: |
| Crystal | 406.6 / 718.0 | 499.0 / 540.5 | 177.5 |
| ClickHouse | 396.8 / 659.0 | 461.1 / 497.8 | 161.2 |

Two additional blocks ran the same plain Crystal binary with normal
Boehm behavior and with `GC_DONT_GC=1` set at process startup. The
setting suppresses collection in Boehm 8.2.12. Each mode had a fresh
process with 12 warmups and 240 measured scans. The blocks reversed the
mode order. They used back-to-back requests to one reader at a time.
[Boehm startup setting](https://github.com/bdwgc/bdwgc/blob/v8.2.12/misc.c#L1048-L1054)

| First mode | Default scan p50 / p95 | Collection suppressed p50 / p95 | p95 drop |
| --- | ---: | ---: | ---: |
| Default | 382.5 / 645.2 | 396.4 / 423.2 | 222.0 |
| Suppressed | 383.4 / 671.7 | 394.0 / 424.6 | 247.0 |

Suppressing collection reduced p95 by 34–37% in these two blocks. Every
one of the 12 slowest default scans in each block had a zero-based request
index divisible by nine, counting warmups. This control changes the
process-wide heap lifecycle and ran at a different request cadence from
the two-engine comparison.

A three-arm control interleaved the same two Crystal modes and the plain
native runner. The suppressed arm set `GC_DONT_GC=1` in a wrapper before
executing the byte-identical Crystal binary. The six runner orders each
occurred 40 times after 12 warmups. Scan p50/p95 were 385.2/678.8 µs for
default Crystal, 398.6/427.4 µs for suppressed Crystal, and 434.0/477.0 µs
for native `readRows`. The intervention reduced Crystal p95 by 251.4 µs
in that block and put it 49.6 µs below the native p95. Collection suppression
was a bounded diagnostic run.

Two separate LZ4 profile blocks interleaved the Release and instrumented
binaries from both engines. Each of the 24 orders occurred five times in
the 120 measured rounds, after 24 warmups. Each profiled worker verified
and decoded exactly 128 frames. Stage values below are medians on the
last-finishing worker in each sample. The middle 10% and slowest 5% are
selected by outer scan time within each engine's profile. Each range gives
the two block medians in microseconds.

| Profiled stage | Middle 10% | Slowest 5% |
| --- | ---: | ---: |
| Crystal LZ4 | 260.6–261.6 | 263.7–265.8 |
| ClickHouse LZ4 | 176.5–177.5 | 177.8–178.6 |
| Crystal last worker body | 397.1–398.4 | 834.5–857.0 |

The median Crystal LZ4 stage was about 1.47× the native stage, with a
small rise in the slowest scans. Most of the increase in those scans
was in the remainder of the last worker's body. In the same slow-scan
bands, the median time from scan start to last-finishing worker start
was 9.4–10.6 µs in Crystal and 22.3–31.2 µs in ClickHouse. From that
worker's finish to the timer stop, it was 3.2–4.3 µs in Crystal and
19.6–20.2 µs in ClickHouse. The Crystal profile emitted a JSON trace
after each scan and added work between timed requests. The plain
Release timings above provide the comparison for latency percentiles.

A separate Crystal Release trace stored Boehm events and worker timestamps
in fixed native buffers outside the GC root set. It exported the buffers
after the session, and every recorded scan interval matched the regular
runner timer. A forced collection inside the scan produced a pause in
the trace. The control with collection disabled produced zero events. The
pause interval runs from `GC_EVENT_POST_STOP_WORLD` to
`GC_EVENT_PRE_START_WORLD`. The enclosing interval from
`GC_EVENT_PRE_STOP_WORLD` to `GC_EVENT_POST_START_WORLD` includes stopping
and resuming threads. [Boehm event boundaries](https://github.com/bdwgc/bdwgc/blob/v8.2.12/alloc.c)

Two trace blocks used 12 warmups and 240 measured scans per mode and
reversed mode order. In each block, 26 default scans overlapped a pause,
including all 12 slowest scans. Default p95 was 647.9 and 652.4 µs. With
collection disabled during each scan, p95 was 424.0 and 418.0 µs and no
scan overlapped a pause. The table gives the two block medians for the
last-finishing worker under default GC behavior, in microseconds.

| Trace interval | Middle 10% | Slowest 5% |
| --- | ---: | ---: |
| Scan start to worker start | 7.5–7.6 | 7.8–8.1 |
| Dispatch to worker start | 6.2–6.3 | 6.2–6.3 |
| Worker body, elapsed | 369.9–370.3 | 649.4–650.0 |
| Worker body, thread CPU | 368.1–369.4 | 388.6–395.9 |
| Worker finish to scan timer stop | 4.0–6.3 | 3.8 |
| Worker body overlapping a fully stopped world | 0 | 192.9–207.9 |

The enclosing stop/resume interval overlapped 226–237 µs of the last
worker's body in the slowest scans. It includes the fully stopped
interval above. Dispatch and completion delays stayed small at the tail.
LZ4 was slower throughout the Crystal profile, and the matched GC
intervention and worker trace identify collection as the main source of
the observed p95 gap. The measurements cover this warm-cache fixture on
one M2 Max under varying background load, with Crystal 1.22.3, Boehm
8.2.12, and a ClickHouse Release build with jemalloc disabled. Re-run the
paired controls after changes to runtime, worker count, part geometry, or
request cadence.

Two preliminary comparison blocks used the instrumented native binary
after a rebuild replaced the default output path. The first table uses
only the corrected blocks with the saved plain binary.

| Evidence | SHA-256 |
| --- | --- |
| Plain Crystal runner | `f2bf2d17975980776192e385ef2a035f03b84086686ea64b3754d1abc55d4454` |
| Plain native runner | `cee70910c484dc8aa0ae64879b04f3da28ba887c6ac3bbb96481bc16c45e6f8b` |
| Plain comparison, Crystal first | `2526fd3ad9a8dbd0cf9f2718467d5e950cd5e939f4c26e3f7dedbdf57761c34d` |
| Plain comparison, ClickHouse first | `6212c1aaa92cbb7d33c754fd78374357bd51426848b792e538319568132de6b3` |
| Plain Crystal GC control report | `f65e20b29c42b87e1db50fc5fedac1c00a2253894a79d104329b54123d9e9c89` |
| Interleaved three-arm report | `da770cc10c78f49ac15e74ea41ce813771b9d84104f305dd27f772d140df8b34` |
| LZ4 stage analysis | `8508744aedb35c6bc194691f5ce5f4d9d2ca3e565820bdd1f87289f4db7fb288` |
| Quiet trace runner | `686310ac93695bb581980351ac5fedfef95c5187a48297f2c3815df8675428a8` |
| Default quiet trace, first block | `0cdfd85482096cda39de035aad187db83592996b4ed20f27105cf7fd828c02e8` |
| Default quiet trace, second block | `0d5a3b761fec8b3e28155f06ae98b776d68a13f3ceafbd6ec43e0ea02bd243ea` |

### Wide frame-policy allocations

The direct Wide `UInt64` reader skips composite type classification when
checking empty-payload and frame codec policy. The shared decoder classifies
other column types once per range and applies their policy to every frame.
The frame loop uses the existing checksum policy and enforces codec,
alignment, and mark boundaries.

A standalone Release probe on `3e0be10` measured process allocation
counters after warmup across 20,000 calls per case using an existing
`UInt64` type string. The `Array(Map)` probe allocated about 368 bytes
per call, including temporary prefixes and a parsed type expression.
The `AggregateFunction(count)` probe allocated about 48 bytes per call
constructing codec limits. The checks ran on every frame of the direct
scalar scan, where both returned false. Together they account for about
208 KiB of allocations for 512 frames. The no-op control allocated zero
bytes over the same iteration count.

The comparison used the same Wide MRK2 part, all 16 data marks, four
workers assigned four consecutive marks each, and checksum verification
for all 512 LZ4 frames. Each scan returned 131,072 rows of two `UInt64`
columns. The driver compared all 2 MiB of ordered output with the
independent oracle after each scan. Both Crystal runners retained
metadata, mappings, worker threads, and scratch buffers for the session.
Native `readRows` was rebuilt from ClickHouse `d9bcb5ab` in Release mode
with jemalloc disabled. Its per-request preparation median was 17.2–19.3 µs
and stayed outside the scan timer. The native scan timer included launching
and joining its workers. The test ran with warm filesystem caches on the
same M2 Max and SSD, using Crystal 1.22.3 and Boehm 8.2.12.

Each block compared the plain Release binaries for Crystal `3e0be10`,
the change above, and native `readRows`. Boehm collection was enabled
for both Crystal runners. The driver used `--layout wide --workers 4
--require-retained-workers --warmups 12 --repeats 240`. A scratch copy
applied the retained-worker check to both Crystal arms and reversed
the permutation order for the reverse blocks. Each of the six runner
orders occurred 40 times. Two confirmation blocks followed the initial
pair because several slow rounds were shared across runners. All four
blocks are shown in chronological order. Times are in microseconds and
p95 is the 228th sorted sample in each block.

| Block | Crystal before p50 / p95 | Crystal after p50 / p95 | ClickHouse p50 / p95 |
| --- | ---: | ---: | ---: |
| Forward | 421.417 / 757.208 | 358.353 / 546.791 | 503.938 / 889.709 |
| Reverse | 409.438 / 674.875 | 351.708 / 386.042 | 489.313 / 582.375 |
| Confirmation, reverse | 417.271 / 705.833 | 355.459 / 474.375 | 503.229 / 694.500 |
| Confirmation, forward | 414.583 / 747.167 | 353.354 / 390.250 | 495.959 / 550.042 |

Paired p95 fell 28–48% from the Crystal baseline and was 29–39% below
native `readRows` on this part. The four blocks show the variation in
warm-cache tail latency on the shared host.

Separate Boehm traces reversed the Crystal runner order across two
blocks, again using 12 warmups and 240 measured scans per runner. The
mean allocation per scan divides the sum of process-wide
`GC.stats.total_bytes` deltas within measured scan intervals by 240.
Boehm synchronizes the underlying heap usage snapshot.
[Boehm heap usage counters](https://github.com/bdwgc/bdwgc/blob/v8.2.12/include/gc.h#L654-L702)

| First runner | Mean allocated bytes per scan, before / after | Scans overlapping a stopped-world interval, before / after |
| --- | ---: | ---: |
| Before | 218,827 / 1,386 | 26 / 0 |
| After | 218,876 / 1,383 | 26 / 0 |

The baseline pauses covered all 12 slowest scans in each trace. The
median overlap among paused scans was about 0.2 ms. The updated
runner recorded a startup collection and zero collections during the
measured requests in each trace. Collection stayed enabled throughout.
A separate forced-collection process verified that the trace captures
the interval from `GC_EVENT_POST_STOP_WORLD` to
`GC_EVENT_PRE_START_WORLD`. [Boehm event boundaries](https://github.com/bdwgc/bdwgc/blob/v8.2.12/alloc.c)
An isolated probe measured about 960 bytes across the eight stream-name
escapes made by each scan.

A separate profile confirmed 128 checksum verifications and decodes per
worker and stable mappings and scratch buffers across repeated scans.
All three plain runners rejected a mutated checksum when mark 13 was
selected and returned the exact rows when it was skipped. This included
an adjacent selected mark whose end offset is the corrupt frame's
header. The wrong-oracle control failed in each runner and the
measured part manifest stayed unchanged. The focused Release suites
passed 55 scan and transport, 31 reader and type, and 70 Wide type
and codec examples in three runs.

| Evidence | SHA-256 |
| --- | --- |
| Wide part file manifest | `2e55e9cbe502047752b136e25b707f68d72f183e365f0d7052a6278ce0bafc45` |
| Full-mark column-major oracle | `24c35659e776fe4a17d8686e55e5365348b0987f172fd657990216cef48b8b89` |
| Crystal `3e0be10` Release runner | `e469a22259bdf60245383ab6de4b5cc674821cc3d63f6c62bf51f519d3d2cbf5` |
| Updated Crystal Release runner | `fc91809cc128d06aac90ceef44b11edaddff6eca6987ced47c2035fedf1d365f` |
| Rebuilt native `readRows` Release runner | `fd433bd1882cdfe4b294d6031b8b361985e486886eed48f084bd76c3bee10962` |
| Benchmark driver | `4632292bc12e55523be591e2109cc540ba0aa3fe595a4fdd0f79179f81493bfc` |
| Forward report | `47ba86738bb568f49c6c24f13b5d563e77589d6e98207f3a85c80a593762d734` |
| Reverse report | `bc7003e4e5eff3eb35bfc8e67effcbe5535259bebe82ae6d285eacba3e08a6b2` |
| Confirmation reverse report | `36ac4aa2321552c4c082b3e7b2b1a163c02cb910acb70fc0e1064985149cf377` |
| Confirmation forward report | `f967f49f193270ea8e0ea51fd288b2e3ba81f302a3938d876b557585759cac09` |
| GC trace, baseline first block | `a9a6bef9298d84b06c01954136eb64f16ff23bcb0057773e09b17e8a6bbfc0ad` |
| GC trace, updated first block | `2ad66e3b9ca715408744819d48b3e04af912c8719e1af11ba239002aa3312baf` |
| GC trace, baseline second block | `1062e4ef4c2de8016e75066e22f237746b1ec786e8169e7769dc318d2e57b818` |
| GC trace, updated second block | `3c237d9ac276767d26c5f5351cf5c299b67ae33763a16ff63098ee512e1c8dd4` |
| GC trace, forced positive control | `1a8b11ad59973207c66c6a86458bf71e4a7c3ea170ee1b929bf8b2a07e0dbc57` |

### Wide steady-state scan allocations

The preceding 240-scan traces reported 1,383–1,386 Boehm-accounted
bytes per scan. On the `0a1fc08` baseline, the longer traces below
sampled Boehm's synchronized process counters at the scan boundaries
and interposed `GC_malloc`, `GC_malloc_atomic`, and `GC_realloc` to
attribute requested sizes to callers. The two counters measure allocator
accounting and requested payload sizes, respectively.
[Boehm profiling counters](https://github.com/bdwgc/bdwgc/blob/v8.2.12/include/gc.h#L779-L831)

| Scan allocation source | Requested bytes per scan | Change |
| --- | ---: | --- |
| Eight physical stream-name escapes | 772 | Use the stream name already resolved and validated at Wide reader admission. |
| Wide worker job closure | 104 | Construct the job once during worker preparation. |
| Four worker waits | About 96 | Use a one-job command slot and a stack record for the blocking wait. |

The final allocation comparison used two blocks of 24 warmups and 1,200
measured scans per arm, reversing the initial arm order in the second
block. The accepted diagnostic companion used `crystal build --release
--threads 1` and its DWARF reported `DW_AT_APPLE_optimized(true)`. An initial
companion built with `--debug` had disabled optimization and its trace
was discarded. The allocator probe and per-scan synchronized counters
were separate from the plain timing campaign.

| Block | Requested bytes per scan, baseline / updated | Boehm-accounted bytes per scan, baseline / updated | In-scan collections, baseline / updated |
| --- | ---: | ---: | ---: |
| Baseline first | 972.487 / 1.133 | 1,211.533 / 1.000 | 0 / 0 |
| Updated first | 972.847 / 1.167 | 1,205.573 / 2.200 | 0 / 0 |

The updated runner recorded zero `GC_malloc` and `GC_realloc` calls in
all 2,400 measured scan intervals. It recorded 34 and 35 atomic allocations
of 40 bytes, all symbolized to `Fiber::ExecutionContext::Monitor#run_loop`.
There were zero allocations in 1,166 and 1,165 of the 1,200 scan intervals,
respectively. Boehm's counters account for thread allocation buffers in
batches, so their per-interval deltas differ from the requested sizes.
GC was enabled at entry, READY, every scan boundary, and exit. The probe's
positive control requested 5,632 bytes and independently observed 6,032
Boehm-accounted bytes.

The command slot is used by the direct benchmark's isolated workers on
Darwin with Boehm and Crystal 1.22 or newer. The pool holds each worker's
scratch and decoder through join and retains the running job until every
dispatched completion is drained. The native wait passes only condition,
mutex, and status through the callback. A forced collection caught a
buffer address change in the initial native-wait variant with stack-local
worker state. The regression spec collects between jobs and verifies that
both buffer addresses survive.
[Boehm blocking callback contract](https://github.com/bdwgc/bdwgc/blob/v8.2.12/include/gc.h#L1485-L1501)

Release checks passed 69 reader and codec examples and three worker-pool
examples in both plain and profiled builds. A separate worker stress check
ran 800 jobs per pass with forced collections while workers waited and
while a job was active. It checked buffer identity and contents, error
drain, and reuse after failure.

The reader and worker-pool verification commands were

```sh
crystal spec --release --threads 1 \
  spec/wide_part_spec.cr spec/multicolumn_wide_part_spec.cr \
  spec/wide_part_schema_binding_w257_spec.cr \
  spec/wide_parallel_metadata_admission_spec.cr \
  spec/wide_parallel_scan_mapping_spec.cr \
  spec/wide_part_numeric_map_owner_spec.cr spec/compressed_block_spec.cr
crystal spec --release --threads 1 spec/read_rows_scan_worker_pool_spec.cr
crystal spec --release --threads 1 -Dread_rows_profile spec/read_rows_scan_worker_pool_spec.cr
```

All runners read the same regenerated Wide MRK2 part. The archived
source RowBinary and full-mark oracle hashes reproduced exactly. The
new physical file-set hash differs from the preceding campaign's hash.
ClickHouse 26.10.1.1201 generated the fixture and passed `CHECK TABLE`.
Each scan covered all 16 marks of 8,192 rows with four workers and
verified the checksums of 512 LZ4 frames. The runner compared 2 MiB
of ordered output byte for byte with the oracle after each scan.
All three runners rejected a corrupted frame checksum in selected mark
13, returned the exact rows when that mark was omitted, and rejected an
altered oracle.

Timing used plain Release builds on an Apple M2 Max with warm filesystem
caches. Both Crystal runners used Crystal 1.22.3 and Boehm 8.2.12 with
collection enabled. They retained admission metadata, mmap regions, and
worker contexts. Native ClickHouse `readRows` was built from `d9bcb5ab`
using Clang 23.1.5 with jemalloc disabled. It used `pread` and timed
starting and joining its four workers. Its per-request reader preparation
was measured separately from the scan. Crystal's one-time preparation
was reported before the measured scans.

The initial plain comparison used four fresh-process blocks in chronological
forward, reverse, forward, and reverse order. Each arm completed 24 warmups
and 1,200 measured scans per block. Each of the six runner permutations
occurred 200 times. A scratch driver required stable positive
`worker_prepare_ns` on both Crystal arms and reversed the permutation
schedule in alternating blocks. Times below are microseconds. Each p95 is
the 1,140th sorted sample within its block.

| Block | Crystal `0a1fc08` p50 / p95 | Updated Crystal p50 / p95 | ClickHouse p50 / p95 |
| --- | ---: | ---: | ---: |
| Forward | 361.438 / 1,161.417 | 361.125 / 1,191.333 | 496.729 / 1,358.541 |
| Reverse | 356.291 / 398.875 | 356.209 / 404.375 | 479.853 / 553.750 |
| Forward | 356.812 / 424.875 | 355.521 / 417.083 | 477.938 / 594.292 |
| Reverse | 360.584 / 615.333 | 359.021 / 623.083 | 494.416 / 887.792 |

The updated p95 varied from 1.83% lower to 2.58% higher than the Crystal
baseline and was 12.31–29.82% lower than native `readRows` in these blocks.
The measurements leave the p95 effect of removing the residual
allocations unresolved. The first block's p95 was elevated for all three
arms. Native per-request preparation p50 ranged from 15.25 to 16.29 µs.
Crystal's one-time reader, mapping, and worker preparation ranged from
0.597 to 0.768 ms in the updated runner.

The initial plain driver inherited its launch environment. A final
four-block confirmation started each driver with `env -u GC_DONT_GC`
and saved the explicit command. It used the same binaries, fixture,
scan boundaries, balanced runner orders, 24 warmups, and 1,200 measured
scans per arm. All checksum controls and per-scan oracles passed again.

| Confirmation block | Crystal `0a1fc08` p50 / p95 | Updated Crystal p50 / p95 | ClickHouse p50 / p95 |
| --- | ---: | ---: | ---: |
| Forward | 359.500 / 670.292 | 356.979 / 662.792 | 498.646 / 881.458 |
| Reverse | 358.833 / 683.333 | 358.812 / 687.333 | 491.042 / 887.959 |
| Forward | 358.250 / 536.584 | 355.166 / 544.292 | 490.250 / 769.458 |
| Reverse | 357.709 / 547.708 | 356.042 / 552.750 | 490.063 / 760.958 |

In this confirmation, updated p95 varied from 1.12% lower to 1.44% higher
than the Crystal baseline and was 22.59–29.26% lower than native
`readRows`. Native preparation p50 ranged from 15.58 to 16.29 µs.
Crystal's one-time preparation ranged from 0.561 to 0.667 ms.
Pooling the four confirmation blocks gives 4,800 measured scans per arm.
Pooled p50 / p95 were 358.500 / 603.208 µs for the Crystal baseline,
356.833 / 601.167 µs for updated Crystal, and 492.563 / 838.083 µs for
native `readRows`. The pooled p95 is the 4,560th sorted sample.

| Evidence | SHA-256 |
| --- | --- |
| Wide part file manifest | `ec6d0eaad8680ced27b2c3a8178902a37f1143332e4dba1902d339d79764f1dc` |
| Source RowBinary | `5103eb0b689c92f3ebe4c23ae58816b4d120b12d5a543c2e274a58a547a075b5` |
| Full-mark column-major oracle | `24c35659e776fe4a17d8686e55e5365348b0987f172fd657990216cef48b8b89` |
| Frozen `0a1fc08` Release runner | `fe7c1a8b9b3da11ed159bb139451263695bc760e62f099a631b8b6cb1b0ec1ca` |
| Updated Crystal Release runner | `e0c5fcc09cdc0fbd467a4f3011729cbbbc3253c21e0a2dea7f69e160883f2f47` |
| Native `readRows` Release runner | `2e2680b959d52b435fb2a77c7af571297447effc38b767f62f1897eca9d58749` |
| Native compiled Gitlink input audit | `adc78e12c215475c33f9bb66c20c24e693fdf755f68f98cd556667056b220219` |
| Scratch benchmark driver | `9536788882971e1564b053b5c5bb106b2bd0b554bbdbe6c20be4bf141ba6b766` |
| Forward report, first block | `91190a45304c8f8052df85763eb8a79b561e75ac7aefbdd9b141d7f68aea1b01` |
| Reverse report, second block | `e73fd82fe209cec22f7cc8129ea0259afa804ef65c84fea40e022c8b981f5bd8` |
| Forward report, third block | `bd0a87d6649f36da694981564c28aba7d0be57fc8f64e0f5497785a8a057d1d1` |
| Reverse report, fourth block | `bb563e4e6a6460b6310e925d263c8f43cbbde2affa078c3340282fd3b0a15501` |
| Optimized allocation diagnostic runner | `1e822ed05829496f1bf9aecb5ed04650bca2f33faa6544c64e4dbfa7a4450b58` |
| Optimized allocation comparison, two blocks | `19086a79fcf6a325dd51c599e1c9ba94b6c45a215d65806962a1204bc9323f30` |
| Explicit-environment confirmation commands | `34ad05669dc74d3166d9dfa7dd8b5cde0168b78abbeefa9e08c6dc4872db31a1` |
| Confirmation forward report, first block | `57d0ec2fe18d79f97b49f6483814a36124f0c4335357f8e47cfed3d273b378c6` |
| Confirmation reverse report, second block | `9c2cc2fdd62ef4c1adff1e8f98af72230744fc288173826b8669ee43e67265b9` |
| Confirmation forward report, third block | `f09a75392c8ad215146ea3bf754aa4394e72aae71ca505bcefdb2070c8f727d9` |
| Confirmation reverse report, fourth block | `0310a16e64783da4dc2afc60b328976612c52035f2d486fe2ff2fdbb41408ec0` |

### Public Wide UInt64 scan measurements

Each Crystal `--release` process opened one `TypedPartTable` and reused
it across calls to `scan_typed_parallel`. The baseline was `eda882a`.
The restored ClickHouse 26.10.1.1201 Wide part has the same file manifest
as the Wide mmap comparison and passed `CHECK TABLE`. It contains `pk`
and `value` as `UInt64`, with 131,072 rows in 16 marks of 8,192 rows each.

The timer covered the scan, including preflight, mappings, workers, and
copying the 32 ordered 4,096-row batches into a preallocated destination.
The initial table open and the byte-for-byte comparison against ClickHouse
RowBinary values ran outside the timer. Both versions reported
`SizeChecked`, returned the exact bytes and coordinates, and rejected a
size-preserving corruption of the adjacent LZ4 frame header.

The Apple M2 Max run used macOS 26.6.2, Crystal 1.22.3, and Boehm 8.2.12
with `GC_DONT_GC` unset. Each worker count and version had 24 warmups and
480 measured scans across four blocks with alternating pair order.
Latency uses nearest-rank percentiles from the plain builds. A separate
Release run measured `GC.stats.total_bytes` deltas after a known 1 MiB
allocation verified the counter in each process.

| Workers | Baseline p50 / p95 (ms) | Updated p50 / p95 (ms) | Baseline allocation p50 / p95 (bytes) | Updated allocation p50 / p95 (bytes) |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 3.441 / 3.744 | 1.684 / 1.934 | 10,574,272 / 10,583,808 | 267,760 / 274,704 |
| 4 | 2.073 / 2.618 | 0.930 / 1.236 | 10,587,024 / 10,602,592 | 684,640 / 696,640 |

Updated p95 was lower in all four blocks for each worker count. It fell
48.35% with one worker and 52.80% with four on this part. Median bytes
allocated per scan fell 97.47% and 93.53%, respectively.

`crystal spec spec/typed_part_table_parallel_scan_spec.cr` passed ten
examples. The `-Dwithout_mt` run passed nine. The checks cover writable
callback-scoped slices, nested scans and forced GC inside a callback,
callback failures followed by successful retries, and invalid adjacent
and final Wide frame headers. The Wide mapping and metadata-admission
specs passed twelve examples covering shared mappings, stable multi-part
coordinates, and mapping release after a stopped callback.
An `OfflineTable` probe matched serial values and coordinates for 17,001
rows with `workers: 1` and observed zero callbacks for an empty table.

| Evidence | SHA-256 |
| --- | --- |
| Wide part file manifest | `2e55e9cbe502047752b136e25b707f68d72f183e365f0d7052a6278ce0bafc45` |
| Full-mark column-major oracle | `24c35659e776fe4a17d8686e55e5365348b0987f172fd657990216cef48b8b89` |
| Shared public scan driver source | `915ba91130ca50614221743461e2ae1beba35282a1214b2fd0c20111f4dff480` |
| Plain run samples | `9c06270c3389511f6440fb2189dc3a220f236fd42df420cf5c2a673eea86ebfb` |
| Allocation run samples | `f4627aa2083d2deec87f565840ac0e436c8537ac878efaba0f14dac22c1843db` |

### Allocations in repeated public Wide UInt64 scans

The comparison starts at `9d0c47e` and uses the same ordinary Wide
`.mrk2` part as the preceding measurement. Two exact `UInt64` columns
cover 131,072 rows, 16 marks, and 512 LZ4 frames. The baseline allocated
about 3,809 bytes per generic numeric batch in an isolated construction
probe. Its generic batch maps and per-batch slice vectors were rebuilt
32 times per scan. Constructing 1,000 direct callback windows registered
zero Boehm bytes in the same isolation. A separate probe measured about
135,491 bytes per fresh worker workspace, including its typed lanes and
frame buffer.

The direct path now constructs a callback window over the current mark
and borrows an exclusive workspace. The idle pool holds at most four
512 KiB payloads. This fixture needs 135,184 payload bytes per slot, or
540,736 bytes after warming four workers. A nested or concurrent scan
uses fresh storage when it finds a busy slot. The limit applies to idle
buffer payload, with object headers and allocator rounding accounted for
separately.

The matched comparison used the same public API, batch size, SSD part,
and ClickHouse 26.10.1.1201 oracle. `CHECK TABLE` returned `1` before
timing. Each measured scan included preflight, mappings, worker startup,
and ordered copies into preallocated arrays. Every scan checked its 32
batch coordinates and compared all returned values with the native
RowBinary export. Table open and the value comparison ran outside the
timer. Both versions reported `SizeChecked` and rejected corruption of a
selected mark offset on a disposable copy.

The Apple M2 Max run used macOS 26.6.2, Crystal 1.22.3, and Boehm 8.2.12
with `GC_DONT_GC` unset. Each series used 24 interleaved warmups and
480 measured scans per arm, in four blocks of 120 with alternating
pair order. Nearest-rank latency percentiles come from plain Release
builds. Four-worker latency pools both series for 960 scans per arm with
opposite starting orders. A separate Release diagnostic series measured
`GC.stats.total_bytes` deltas after verifying the counter with a 1 MiB
positive control in each process.

| Workers | Baseline p50 / p95 (ms) | Updated p50 / p95 (ms) | Baseline allocation p50 / p95 (bytes) | Updated allocation p50 / p95 (bytes) |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 1.646 / 1.924 | 1.608 / 1.719 | 267,760 / 275,552 | 2,608 / 8,608 |
| 4 | 1.063 / 1.671 | 0.840 / 1.425 | 684,576 / 695,952 | 13,104 / 23,280 |

Median allocated bytes fell 99.0% with one worker and 98.1% with four.
The first scan in each diagnostic process paid for the workspace buffers.
Its allocations went from 268,192 to 138,096 bytes with one worker and
from 695,824 to 559,888 bytes with four. In that comparison, each parallel
call still created its worker contexts and channels.
Isolated probes measured approximately 11 KiB of Boehm allocation for
four context and channel pairs together.

On the host with background activity, p95 fell 10.7% with one worker,
with lower p95 in all four blocks. It fell 14.7% in the pooled
four-worker samples, with lower p95 in six of eight blocks. The other two
blocks had approximately 23% higher p95 after the change.

`crystal spec spec/typed_part_table_parallel_scan_spec.cr spec/wide_parallel_scan_mapping_spec.cr spec/wide_parallel_metadata_admission_spec.cr`
passed 24 examples. The same command with `-Dwithout_mt` passed 22.
These cover callback-scoped writable slices, same-worker-count nested
scans with forced GC, callback failure and `break`, the retained payload
limit, legacy batch construction, and failure before publishing a mark
with a malformed adjacent or final frame.

| Evidence | SHA-256 |
| --- | --- |
| Candidate changed-source manifest | `e7a2d78f261082e8413ee2794af6d9aa9fac9d230cac11cf6da868d5f3242c77` |
| Shared public scan driver source | `0e95d62d2a40f61dfa2936fa0c07d57f9aad607d6926ae3f4b6fff79a62d2283` |
| Paired runner source | `c50cb5a8b2d6d1fc93d25c18246025b6c8a92b5e9d3e2789b122327a45a642e2` |
| Plain run, one worker | `3e2aa1c1399370cf9e778c41deddada452071003f84281c219245091c5fb7254` |
| Plain run, four workers, first series | `a53a5447d843953c5d6438950021778e21cf711f2918e05d2de14aa7c8a1f754` |
| Plain run, four workers, second series | `dfa25bd312cded64c8b2011b960186c58d66c494f7151437cde97f7476664075` |
| Allocation run, one worker | `b7d6ed121f56f63de05d2b4f5b62187183e5b734b2e84be2568c3f31378e1325` |
| Allocation run, four workers | `62ad9774076238de26e399ed9a86adaca4478222ff7100ea56b28140a06f763c` |

### Worker reuse in repeated public Wide UInt64 scans

The baseline is `9b08b1e`. Both Release builds scan the same Wide
`.mrk2` part as above, with two `UInt64` columns, 131,072 rows, 16
marks, and 512 LZ4 frames. ClickHouse 26.10.1.1201 returned `1` from
`CHECK TABLE`. Both builds admitted the part as `SizeChecked` and
rejected the same size-preserving frame-header corruption after 14
successful batches at both worker counts.

The timer covers `scan_typed_parallel`, including per-scan admission,
mapping, worker setup or dispatch, and copying all 32 ordered
4,096-row batches into preallocated arrays. The runner opens the table
outside the timer and compares both columns against the complete
ClickHouse RowBinary oracle after every scan. The oracle comparison
rejects an intentionally changed value.

The Apple M2 Max host ran macOS 26.6.2, Crystal 1.22.3, LLVM 23.1.5,
and Boehm 8.2.12 with `GC_DONT_GC` unset. Each series has 24 interleaved
warmups and four 120-scan blocks per arm. Block order alternates. At
four workers, each metric pools both series with opposite starting
orders for 960 scans per arm. The one-worker control has 480 scans
per arm per metric. Latencies are nearest-rank percentiles from plain
Release builds. Separate Release builds measure `GC.stats.total_bytes`
deltas and verify the counter with a 1 MiB positive control in each
process.

| Workers | Baseline p50 / p95 (ms) | Updated p50 / p95 (ms) | Baseline allocation p50 / p95 (bytes) | Updated allocation p50 / p95 (bytes) |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 1.565 / 1.696 | 1.571 / 1.693 | 2,160 / 9,776 | 2,080 / 9,793 |
| 4 | 0.797 / 1.277 | 0.758 / 1.131 | 13,136 / 21,712 | 5,808 / 13,440 |

Four-worker median allocation fell 55.8% and p95 allocation fell 38.1%.
The pooled median latency fell 5.0% and p95 fell 11.4%. The two W4
latency series saw p95 move from 1.185 to 1.211 ms and from 1.287 to
1.059 ms, respectively, with an unrelated VM active on the host.
First-call latency rose from 0.909 to 1.148 ms in one series and from
1.151 to 1.298 ms in the other. Those first calls include lazy pool
startup and are separate from the warm samples.

`crystal spec spec/typed_part_table_parallel_scan_spec.cr spec/wide_parallel_scan_mapping_spec.cr spec/compact_parallel_scan_mapping_spec.cr spec/wide_parallel_metadata_admission_spec.cr`
passed 28 examples. The same suite with `-Dwithout_mt` passed 24.
The checks witness actual worker and channel identities across calls,
ordered batch coordinates, nested and concurrent scans, and recovery
after callback exit and decoder failure. An independent stress probe
completed 150 stop-and-retry cycles with worker counts one through five
and forced GC in 15 nested and concurrent cases. Injecting a stale job
tag during the final drain retired that slot and left the other
workers available for the next successful scan.

| Evidence | SHA-256 |
| --- | --- |
| Wide part file manifest | `2e55e9cbe502047752b136e25b707f68d72f183e365f0d7052a6278ce0bafc45` |
| Full-mark column-major oracle | `24c35659e776fe4a17d8686e55e5365348b0987f172fd657990216cef48b8b89` |
| Candidate source tree manifest | `b475266922ec6795007933d9275c463a382f09b800de1601a5ac24b3692e61de` |
| Shared public scan driver source | `620517a6bbff293e98e43aa8db06f257a874f72664d51b6d01932f53a5e8db57` |
| Paired runner source | `1fe46525e38951f2f39418789ae8c0f3fb036cb0c0e2f2d7db616e303df446a7` |
| Latency, one worker | `8a46b698919f319e19fc96f979acffb41d8d0e4058ea0cc174fea98ef51577c7` |
| Latency, four workers, first series | `230cc4ecc5eba5239feb94b089629429a9a47e1168619ce30852d4c5a3a1eb5c` |
| Latency, four workers, second series | `d77cc4475abec0d7239a1b5514acbff80e914cae69664f5ae3bcb83692af471d` |
| Allocation, one worker | `b0375677cb817e7c7dee3b82c291dab66ab8327016b29d97e1e8d7fa0933b91a` |
| Allocation, four workers, first series | `769c3890d052de26e90aecdcf81d803bf1b138eae9d90338c123e4bc7893961c` |
| Allocation, four workers, second series | `907c9571c23c54a4187553858dd6f8bbe3cf572e29c0e9f8a6f0c1a5a3ea9055` |

### Compact pilot budget cutoff

The first 524,288-row fixture had 64 data marks of 8,192 rows. On Compact
MRK3, a fresh serial reader stopped at row 196,608 with
`compressed stream file-byte limit exceeded`. Three fresh baseline exports
and three candidate one-worker exports each returned the exact first
3,145,728 bytes of the input sequence before the cutoff. The baseline's
reduction endpoint reported the underlying exception before sending a response.

The Compact `data.bin` was 5,303,170 bytes. In that campaign, each selected
column's mark read charged that entire file size against the cumulative
256 MiB transport budget. A 16-mark fixture of the same size reached
`Compact typed carriers exceed aggregate materialization limit` at 32,768
rows per mark. The four-worker reader with a shared budget also rejected the
64-mark pilot with `compressed stream file-byte limit exceeded`. The paired
campaign uses 131,072 rows in 16 marks of 8,192 rows with a fresh Crystal
reader for each request.

## Measured reads

The campaign ran on an Apple M2 Max with 8 performance cores, 4 efficiency
cores, and 64 GB RAM, using macOS 26.6.2 arm64 and Crystal 1.22.3 with
LLVM 23.1.5. Both Crystal workers were built with `--release`. The parts
were on the same external APFS SSD. The run shared the host with desktop
and background processes.

Each engine scanned the same physical part for a layout. The native server
wrote both parts from the same 131,072-row sequence of two `UInt64` columns
(2 MiB decoded). Each layout has 16 equal 8,192-row marks and a zero-row
terminal mark. The fixture set `max_compress_block_size=4096` and used LZ4.
Wide used MRK2 and 1,386,725 bytes of compressed column files. Compact used
MRK3 and a 1,325,955-byte `data.bin` with one 64 KiB decoded frame per column
and data mark.

Times are median and median absolute deviation in milliseconds. Each row
contains two warmup pairs and 15 timed pairs. The ratio divides the Crystal
median by the ClickHouse median from the same series.

| Part | Crystal source | Workers | Crystal, ms | ClickHouse, ms | Ratio |
| --- | --- | ---: | ---: | ---: | ---: |
| Wide | Reference `main` | 1 | 7.530 ± 0.152 | 2.039 ± 0.150 | 3.69× |
| Wide | Parallel scan build | 1 | 7.836 ± 0.228 | 2.109 ± 0.046 | 3.72× |
| Wide | Parallel scan build | 4 | 4.159 ± 0.255 | 1.575 ± 0.101 | 2.64× |
| Compact | Reference `main` | 1 | 61.674 ± 0.744 | 2.726 ± 0.190 | 22.62× |
| Compact | Parallel scan build | 1 | 63.410 ± 2.148 | 2.627 ± 0.268 | 24.14× |
| Compact | Parallel scan build | 4 | 66.223 ± 2.910 | 2.025 ± 0.177 | 32.70× |

Within the new Crystal build, the four-worker Wide median was 1.88× faster
than the one-worker median. The Compact four-worker median was 4.4% higher,
with overlapping sample ranges. The result covers warm-cache full reads of
this fixture, including aggregation and loopback HTTP.

`EXPLAIN PIPELINE` showed four `ReadPool` streams for each four-thread
ClickHouse query. Two trials per layout and worker count reported respectively
one and four distinct thread IDs with positive `read_rows` in
`system.query_thread_log`. The rows summed to 131,072 in every trial. The
query logged 2,097,152 logical read bytes. `merge_tree_min_read_task_size=4`
was common to all timed queries. In the untimed four-worker Crystal witness,
the caller observed four isolated worker contexts and all 16 marks in order.

`CHECK TABLE` returned a successful result row for each layout. The file
manifest hashes stayed identical across every pair series. Both engines'
complete ordered RowBinary exports matched the fixture byte for byte before
timing, and every measured response matched the independent six-value
oracle. The measured aggregate values were
`(131072, 8589869056, 282726979812208, 282726959309866, 18944, 4294945879)`.

| Evidence | SHA-256 |
| --- | --- |
| Fixture RowBinary | `5103eb0b689c92f3ebe4c23ae58816b4d120b12d5a543c2e274a58a547a075b5` |
| 48-byte reduction | `2f4e9f8b0da83ff03781c162a511f160dd0441c250c2f2c71d38e6950e96bc15` |
| Wide part file manifest | `2e55e9cbe502047752b136e25b707f68d72f183e365f0d7052a6278ce0bafc45` |
| Compact part file manifest | `80f5aaa885eae58e7e5d6888b28977888706d7100e91c5adcc7cb9309929c62a` |
| Crystal reference worker binary | `fe2d083bce098fe5753178970cb21aac8dcd17c28f61fbda3aa6977cf3a03309` |
| Crystal candidate worker binary | `de5bc91780259384bc26c871b29937fee360cc3c4ac143232263ddc9f25f1d8c` |

### Compact scan profile

The November 15, 2026 run profiled `4fcf1e1` on an Apple M2 Max with Crystal
1.22.3 `--release` (LLVM 23.1.5, Boehm 8.2.12) and the same official ClickHouse
26.10.1.1201 binary (Clang 22.1.8, jemalloc). The regenerated part matched
the complete Compact file manifest above. Its `data.bin` contains 32 LZ4
frames of 64 KiB decoded each, one frame per selected column and data mark.

The uninstrumented comparison used four warmup pairs and 21 timed pairs per
worker count with the same preconnected HTTP boundary and checksums enabled
in both engines. Both complete RowBinary exports and all aggregate responses
matched the oracle. `CHECK TABLE` passed and the part manifest stayed fixed.

| Workers | Crystal median ± MAD, ms | ClickHouse median ± MAD, ms | Ratio |
| ---: | ---: | ---: | ---: |
| 1 | 56.355 ± 1.084 | 2.748 ± 0.234 | 20.51× |
| 4 | 61.601 ± 2.946 | 2.087 ± 0.221 | 29.52× |

The four-worker Crystal median was 9.3% higher, with overlapping observed
sample ranges. Separate logged queries read 1,325,955 compressed bytes in 32
blocks at both ClickHouse thread counts. At four threads, each reader logged
32,768 rows, totaling 131,072 rows. The Crystal witness observed four isolated
execution contexts with ordered delivery of all 16 data marks.

Separate eight-second macOS `sample` captures used the uninstrumented worker
at 1 ms intervals with repeated checked aggregate requests. Four-worker
stacks repeatedly parked at `__psynch_mutexwait` under `BinaryValue.new`,
`GC_malloc_kind`, and `GC_generic_malloc_many`. That Boehm refill path takes
the allocator lock and can trigger a collection. A parked stack can be
waiting for another thread's collection, and thread snapshots do not give
a wall-time percentage. [Boehm allocator source][boehm-refill].

The allocation controls used one scan per fresh Release process over the
same warm file pages. They ran 12 timed rounds with one request per setting
in rotating order, reversed every other round. The connection and part
preparation preceded timing, and every aggregate still matched the oracle.
The probe read `GC_get_heap_usage_safe` and collection event counters
around the request. The allocation totals include a small telemetry cost.
These are distinct from the steady worker medians above.

| Crystal runtime mode | 1 worker, ms | 4 workers, ms | Allocated per scan, 1 / 4 workers |
| --- | ---: | ---: | ---: |
| Boehm, collection enabled | 65.152 ± 2.136 | 75.129 ± 4.451 | 112.018 / 113.881 MiB |
| Same binary after `GC.disable` | 56.472 ± 0.751 | 60.539 ± 2.562 | 112.021 / 113.894 MiB |
| `-Dgc_none` (libc malloc) | 53.975 ± 0.947 | 27.282 ± 1.128 | — |

The times are median ± MAD. At one and four workers, Boehm recorded median
collection counts of 20 and 15 per scan. The median sums of the durations
from collection start to end were 15.038 and 12.017 ms. The disabled mode
recorded zero collections in every scan with a similar allocation volume.
Disabling collections improved the four-worker time in all 12 rounds.
Its four-worker median was still 7.2% above the one-worker median, slower
in 10 of 12 rounds. With libc, four workers reduced the median by 1.98× and
had lower latency in all 12 rounds. The build switches the allocator and
runtime thread registration as well as disabling reclamation. Each process
exited after one scan to bound unreclaimed memory. A separate two-second
capture across three checked four-worker scans with `GC.disable`
found the same `BinaryValue.new` allocator mutex stacks with zero collection
events. The controls expose both collection and contention in the Boehm
allocation path. GC mode also changes heap growth and reuse, so the wall-time
differences combine these effects.

On `4fcf1e1`, Crystal decoded 262,144 owned `BinaryValue` leaves for these two
columns, visited them for materialization accounting and typed-carrier checks,
and copied their values into packed `Array(UInt64)` buffers. The ClickHouse
build's `SerializationNumber` deserializes the fixed-width data through
`readBig` into a contiguous `ColumnVector` backing array. Those routes
present different amounts of work to LLVM before machine-code generation.
[Crystal fallback decode and accounting](../src/crystal-click/internal/compact_part_table.cr),
[Crystal typed conversion](../src/crystal-click/internal/binary_value_typed_batch_adapter.cr#L101),
[ClickHouse bulk numeric deserialization][ch-serialization-number].

The instrumented Release probe timed these regions over 20 checked
requests per worker count after a separate smoke request. The outer scan
and the reduction run on the caller. Timers inside parallel readers sum
elapsed time across workers, including contention. Their values can
overlap and exceed end-to-end latency. The instrumented HTTP medians were
54.368 and 73.400 ms. Nearby unpaired checks with the stock worker gave
56.056 and 70.746 ms (10 and 8 requests, respectively). Run-to-run variation
limits attribution of these differences to instrumentation.

| Timed region | 1 worker, median ms | 4 workers, median ms |
| --- | ---: | ---: |
| Outer scan including reduction | 54.150 | 73.098 |
| Compact read windows | 7.195 | 16.447 |
| Normalize Compact streams | 6.559 | 18.038 |
| Decode streams into `BinaryValue` | 24.988 | 200.430 |
| Estimate typed carrier materialization | 4.201 | 8.926 |
| Install typed batch carriers | 3.685 | 7.968 |
| Caller reduction | 0.075 | 0.123 |

Each request decoded exactly 32 frames and 2 MiB of values. The frame
decode timer within read windows was 4.123 and 4.621 ms summed,
respectively. The scan rebuilt the full 32-header frame index for each
column and mark. That produced 32 index builds at one worker and 40 at
four, including the additional reader admission work. At four workers,
reopening readers summed to 4.613 ms and acknowledgement waits summed to
4.226 ms. The ordered caller spent 72.840 ms receiving batches. The
decoder accumulated the largest increase in worker elapsed time, and
the caller's reduction was small on this fixture.
[Compact range transport](../src/crystal-click/internal/compressed_mark_reader.cr#L281),
[Parallel scan handoff](../src/crystal-click/internal/typed_part_table_parallel_scan.cr#L108).

[boehm-refill]: https://github.com/ivmai/bdwgc/blob/v8.2.12/mallocx.c#L284-L320
[ch-serialization-number]: https://github.com/ClickHouse/ClickHouse/blob/d9bcb5ab007f0f6299f7f973f2642245bab3d028/src/DataTypes/Serializations/SerializationNumber.cpp#L320-L335

### Direct UInt64 comparison

The direct reader and its `bd0ee29` baseline used Crystal 1.22.3
`--release -Dparallel_scan_bench` with Boehm enabled. Both read the same
Compact MRK3 file manifest as the earlier profile, on the same Apple M2 Max
and official ClickHouse 26.10.1.1201 binary. Each series used four warmup
pairs and 21 timed pairs under the comparison contract above. The ClickHouse
medians come from their corresponding Crystal series.

| Workers | Baseline Crystal, ms | Paired ClickHouse, ms | Direct Crystal, ms | Paired ClickHouse, ms |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 58.666 ± 3.571 | 2.603 ± 0.254 | 7.105 ± 0.119 | 1.886 ± 0.038 |
| 4 | 55.007 ± 1.183 | 1.848 ± 0.172 | 4.742 ± 0.138 | 1.398 ± 0.041 |

The direct reader reduced Crystal's median by 8.26× at one worker and 11.60×
at four. Within the direct build, four workers reduced the median by 1.50×.
The direct medians were 3.77× and 3.39× the paired ClickHouse medians.
These are warm aggregate request times for this one part on a shared
host. The full ordered exports, all timed aggregates, and the before/after
part manifests matched. The native thread-log probes saw one and four read
threads; the four-worker Crystal witness saw four isolated contexts.

| Evidence | SHA-256 |
| --- | --- |
| Baseline worker binary | `e3b3d57cab411da9266d6c5ddc592f66c3d01fa0b6e9ce790276d59a40c52773` |
| Direct worker binary | `a943e7cdc7603a2f31be96806184cba8c3f7da706604753512e29995d82ee710` |
| Direct source diff against `bd0ee29` | `ff5eb6bf5d12212ae88bf9cc3b719e0e1f41491e3c2370f51ec42587f9150257` |

In separate Release processes with Boehm enabled, the same probe read
`GC.stats.total_bytes` and `GC.prof_stats.gc_no` around one checked scan and
reduction. It excluded initial table open and response packing. Each cell
contains six fresh processes and reports the median. The allocation volume
includes the probe's own small runtime cost.

| Workers | Baseline allocated, MiB | Direct allocated, MiB | Baseline collections | Direct collections |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 111.96 | 4.20 | 22.5 (21–24) | 7 (6–7) |
| 4 | 113.85 | 6.05 | 16 (14–16) | 5.5 (5–7) |

The direct path removes both per-row allocation and the intermediate
materialization passes. The latency comparison combines their effects.

### Reusing Compact decode storage

The reusable slab was compared with the detached range buffers from
`d46b6781f11241350cbc635dfe465eeef65169cc`. Both Release builds used Crystal
1.22.3 and Boehm 8.2.12 on an Apple M2 Max with macOS 26.6.2. The native arm
used the same ClickHouse 26.10.1.1201 binary with `checksum_on_read=1`.
All three read the same MRK3 LZ4 part with two `UInt64` columns and 131,072
rows in sixteen 8,192-row marks. Its ten-file manifest has SHA-256
`80f5aaa885eae58e7e5d6888b28977888706d7100e91c5adcc7cb9309929c62a`.
The slab holds 128 KiB per worker for this fixture. Each selected range
coincides with a complete frame and needs no decode scratch.

The timing uses the request boundary above and rotates the three arms in
each worker-count track, with four warmup rounds and 21 timed rounds. A
fresh slab is allocated within each scan. The ordered exports and every
timed 48-byte response matched, and the part manifest matched before and
after the run. The four-worker probes observed four Crystal execution
contexts and four native read threads. Numbers are median ± MAD on a
shared host.

| Workers | Detached Crystal, ms | Slab Crystal, ms | ClickHouse, ms |
| ---: | ---: | ---: | ---: |
| 1 | 7.767 ± 0.208 | 6.460 ± 0.190 | 2.419 ± 0.219 |
| 4 | 5.301 ± 0.302 | 4.163 ± 0.224 | 1.807 ± 0.109 |

The slab build was faster in all 21 paired rounds at each worker count.
Median latency fell by 16.8% at one worker and 21.5% at four. At four
workers, the slab build took 2.30× the native median for this workload.

The allocation probe samples `GC.stats.total_bytes` and
`GC.prof_stats.gc_no` around one checked scan and reduction. It includes
slab and worker setup and excludes the initial table open and response
packing. The table shows medians from six fresh Release processes per
build and worker count, with the observed ranges for collections.

| Workers | Detached allocated, MiB | Slab allocated, MiB | Detached collections | Slab collections |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 4.21 | 0.31 | 7 (7–7) | 0 (0–0) |
| 4 | 6.04 | 2.53 | 6 (5–8) | 2 (2–2) |

The allocation volume fell by 92.5% and 58.2%, respectively. The latency
result combines storage reuse with the removal of the frame-to-result
copy. This part exercises the complete LZ4 frame path.

| Evidence | SHA-256 |
| --- | --- |
| Detached HTTP worker | `a5531cbfc6055e5b3ce129831a7c6a05425616e01f5802cfc3d1fcb4f6e9b14f` |
| Slab HTTP worker | `ebda159a1855692af28184a4d5d948a74137d62d3fb52919b6921d82b4569fb3` |
| Detached Boehm probe | `e0691b3cdc0edeffac2e6861005f405dbda325e15a1027301932183fe88a2d89` |
| Slab Boehm probe | `0f88fb070f0ebef69c55bdd9ca41ae764a531d4cbe4d2f05f7b9891e265bbff1` |
| Slab `src/` diff against `d46b678` | `1a9fc20532df5f2c815d673b793b6b481ab6da961aa590630ffb147ef999b1bf` |

### Sharing the Compact mapping and frame index

The reference is the slab build at `2467485e11374cff8f504300297a7add9056b974`.
Both builds use the same HTTP worker source, Crystal 1.22.3, and
`--release -Dparallel_scan_bench` with Boehm enabled. The run used the same
131,072-row Compact MRK3 LZ4 part and ClickHouse 26.10.1.1201 binary as the
slab comparison, on an Apple M2 Max with macOS 26.6.2.

The three arms rotate through four warmups and 21 timed rounds at each
worker count. Each timed request runs the scan and reduction on warm page
cache through a preconnected loopback HTTP socket. Crystal prepares a
fresh selected-part reader outside the timer. The scan mapping and worker
startup are included in the timer. Numbers are median ± MAD on a shared
host.

| Workers | Slab reference, ms | Shared mapping and index, ms | ClickHouse, ms |
| ---: | ---: | ---: | ---: |
| 1 | 6.463 ± 0.141 | 5.079 ± 0.093 | 2.639 ± 0.199 |
| 4 | 4.025 ± 0.257 | 2.629 ± 0.231 | 1.644 ± 0.109 |

The shared path was faster in all 21 paired rounds at each worker count.
Median latency fell by 21.4% and 34.7%, respectively. Both Crystal builds
used four execution contexts in their four-worker probes. The native arm
sets `max_threads` to the configured count. The final diagnostics observed
one and four positive-read threads in their respective tracks. An earlier
`max_threads=4` diagnostic observed two positive-read threads in one trial.

Every timed response matched the exact 48-byte reduction. All full ordered
exports matched the independent RowBinary fixture, block for block.
ClickHouse used `checksum_on_read=1`, and `CHECK TABLE` returned success
before and after timing. The ten-file part manifest stayed unchanged.

A separate acquisition test used two MRK3 parts with eight data marks and
two selected columns per part. The reference mapped and indexed each part
16 times during a one-worker scan and 24 times during a four-worker scan.
The shared path builds one index per part at admission and opens and
closes one scan mapping per accessed part at either worker count.

| Evidence | SHA-256 |
| --- | --- |
| Slab reference HTTP worker | `e84409748367bb1d62cc4b3bbc814b6b5f51d3c68b44975026f013f5110d33da` |
| Shared mapping HTTP worker | `7a3232850b01cbdd1bf6140fa9ae7d8f57fa5025810b639ccfa0e03d79c762fe` |
| Shared mapping `src/` file manifest | `35734103f7dbfebca1f643c4ea2b51327207e840b94989e82b37da0d3b1cf40c` |
| Full ordered RowBinary export | `5103eb0b689c92f3ebe4c23ae58816b4d120b12d5a543c2e274a58a547a075b5` |

### Profile of the shared Compact scan

This run used `c7d1cbd9f4e8189ebe0d22007481c1ebc536bdaa` and the same
131,072-row Compact MRK3 part, toolchain, and pinned ClickHouse binary as
above. The ten-file part manifest SHA-256 was
`80f5aaa885eae58e7e5d6888b28977888706d7100e91c5adcc7cb9309929c62a`.
Both Crystal builds used `--release -Dparallel_scan_bench` with Boehm
enabled. One served the ordinary worker. The other added monotonic clocks
and counters in a disposable source copy. Profile snapshots were fetched
after each timed round.

Each worker count had four warmups and 24 timed rounds per arm on
preconnected loopback sockets with warm file pages. All six possible
orders of the three arms occurred four times among the timed rounds.
The timer ran from POST to receipt of the full 48-byte reduction.
All 144 timed responses matched the expected bytes. Ordered exports
before and after timing matched the independent 2 MiB fixture at every
mark. ClickHouse used `checksum_on_read=1`, `CHECK TABLE` succeeded, and
the part files retained their hashes.

| Workers | Stock Crystal, ms | Profiled Crystal, ms | ClickHouse, ms | Stock / ClickHouse |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 4.915 ± 0.097 | 4.896 ± 0.157 | 2.228 ± 0.130 | 2.21× |
| 4 | 2.363 ± 0.143 | 2.440 ± 0.106 | 1.367 ± 0.045 | 1.73× |

Values are median ± MAD. The median paired profile-to-stock latency
ratio was 1.010 at one worker and 1.014 at four. At both counts the
paired shift was smaller than the MAD of the paired differences.

The profile below reports medians in milliseconds. A worker sum adds
elapsed intervals of all workers within one request. A maximum takes the
largest worker total within that request. Worker intervals can overlap
both other workers and the caller. Each profile verified 32 CityHash
checksums and decoded 32 complete LZ4 frames into 2,097,152 bytes. The
caller processed 32 batches of 4,096 rows. Every request mapped `data.bin`
once and checked its geometry against the admitted frame index.

| Profiled Crystal stage | 1 worker, ms | 4 workers, ms |
| --- | ---: | ---: |
| Scan and reduction | 4.766 | 2.303 |
| CityHash, worker sum | 0.809 | 0.902 |
| LZ4 decode, worker sum | 3.776 | 3.952 |
| CityHash and LZ4 together, maximum worker | 4.585 | 1.233 |
| Shared mmap and geometry check | 0.040 | 0.043 |
| Six reductions in the caller's batch loop | 0.071 | 0.289 |
| Worker reader admission, maximum worker | — | 0.692 |
| Caller launch, acknowledgement sends, and joins | — | 0.072 |
| Caller waiting for the next ordered batch | — | 1.914 |
| Worker waiting for batch acknowledgements, maximum worker | — | 0.283 |

The CityHash clock covers hashing the frame header and payload. Reading
and comparing the stored checksum stays outside that clock. The LZ4
clock covers `LZ4.decode_into`, including its validation and match copies.
Together they account for 96% of the one-worker scan and reduction.
The LZ4 decoder alone takes more elapsed time than the whole native
one-thread request. Disassembly of the stock ARM64 build shows byte
loads in `CityHashV1.fetch64` and a byte-copy loop for LZ4 matches.
The pinned ClickHouse build uses word loads in CityHash and its native
LZ4 decoder implements block match copies.

Four Crystal contexts each decoded eight frames. Context launch took
0.021 ms on the caller. The 0.692 ms reader admission includes opening
each worker's private reader with the shared part context and transport
budget. The caller received its first batch after 1.085 ms, versus 0.339
ms with one worker. Its receive waits overlap the worker opens and
decoding. Those waits and the worker acknowledgement waits measure
backpressure and data readiness along with channel delivery.

The reduction loop uses eight-row NEON iterations in both Crystal
binaries. At four workers the same loop took 0.289 ms across the 32
batches. The cause of the elapsed-time increase from 0.071 ms remains
unresolved. Thread CPU clocks at the scan boundaries measured a median
4.766 ms on the serial caller and 6.900 ms across the four workers plus
0.504 ms on the parallel caller. Boehm was enabled for all arms of the
Crystal comparison. The profile leaves collector time unattributed.

The native diagnostics ran separately with `log_query_threads=1`,
`log_processors_profiles=1`, and a 1 ms CPU sampling period set by the
HTTP request before SQL parsing. There were 16 profiled queries and
six processor-log on/off control queries at each count. The 44 results
matched the same 48 bytes. Each query read all 131,072 rows and 32
compressed blocks with checksum verification enabled. All diagnostic
queries with `max_threads=4` had four threads with positive row and
compressed-byte counts in `system.query_thread_log`.

| Native processor elapsed time | 1 thread, ms | 4 threads, ms |
| --- | ---: | ---: |
| `MergeTreeSelect`, sum | 1.140 | 1.445 |
| `MergeTreeSelect`, maximum | 1.140 | 0.389 |
| `AggregatingTransform`, sum | 0.091 | 0.119 |
| `AggregatingTransform`, maximum | 0.091 | 0.036 |

These medians use the per-query sum or maximum from
`system.processors_profile_log`. `MergeTreeSelect` covers the native read
including checksum and decompression. The four native partial aggregations
run on their own streams. The Crystal loop performs all reductions in the
calling fiber. Native processor waits and expression work are separate
from the table values. LZ4 appeared in 11 of 36 CPU stacks at one thread
and eight of 37 at four. No sampled stack named CityHash. The short
trace series locates decoder work but leaves native checksum and decode
wall times unresolved.

| Evidence | SHA-256 |
| --- | --- |
| Stock Crystal HTTP worker | `8af824701cb5d739f9e665e779cd7a496c695dda3c50e5b2a722acef4830e24a` |
| Profiled Crystal HTTP worker | `e17fbadfe1cd0ab1de2205d185cb770cac52e016070f04ebaeed92458a389450` |
| Compact `data.bin` | `dca9d56af3a75be50c7c3608e2549dc87a66466db98ebc8ed6bb74c88d33c334` |
| Expected 48-byte RowBinary reduction | `2f4e9f8b0da83ff03781c162a511f160dd0441c250c2f2c71d38e6950e96bc15` |

### Bounded LZ4 match copies

The decoder copies a disjoint match in one block. For an overlapping
match, it copies one period from the earlier output and expands the
initialized prefix in growing blocks. Each copy uses disjoint source and
destination ranges inside the validated output. Exact-size destination
slices need no padding.

The reference was `b20028de7662b38ef617e48b760c7ac3fd26497b`. The candidate
changed only `src/crystal_click/lz4.cr` in the benchmark source tree. Both
workers used Crystal 1.22.3, LLVM 23.1.5, and Boehm with
`--release -Dparallel_scan_bench` on the same M2 Max. The Compact MRK3 part
and official ClickHouse 26.10.1.1201 binary had the same hashes as in the
shared-scan profile. The part contains 32 LZ4 frames and 2 MiB of decoded
`UInt64` data. Of its 262,033 LZ4 matches, 241,016 have length five or
seven bytes. Only 37 overlap, all at distance one.

Each track used four warmups and 24 timed rounds per arm, with each of the
six arm orders occurring four times. A monotonic timer measured POST to
receipt of the complete response over preconnected loopback HTTP sockets.
Both Crystal readers were prepared outside the timed requests. ClickHouse
used the same reduction with `checksum_on_read=1` and `max_threads` set to
the track's worker count. Query result, query condition, uncompressed,
and deserialization-prefix caches were disabled.
All 216 timed responses matched the independent 48-byte reduction.
Ordered 2 MiB exports from all three arms matched before and after every
track. `CHECK TABLE` returned success and all ten part files kept their
hashes. Both Crystal arms rejected an altered reduction and reported four
isolated contexts in each four-worker track. Separate native diagnostics
at each count observed the requested number of reading threads and all
32 compressed blocks.

| Workers | Series | Scalar Crystal, ms | Block-copy Crystal, ms | ClickHouse, ms | Block copy / ClickHouse |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 1 | Initial | 4.953 ± 0.100 | 4.517 ± 0.066 | 2.121 ± 0.123 | 2.13× |
| 4 | Initial | 3.103 ± 0.238 | 2.916 ± 0.270 | 1.886 ± 0.170 | 1.55× |
| 4 | Repeat | 2.374 ± 0.122 | 2.410 ± 0.170 | 1.365 ± 0.038 | 1.76× |

Values are median ± MAD. At one worker the median fell by 8.8%, with a
median paired reduction of 0.450 ms and 24 wins in 24 pairs. At four
workers, the effect remained within pair-to-pair variation. The initial
series gave a median paired reduction of 0.017 ± 0.268 ms and the repeat
gave 0.096 ± 0.271 ms. Each had 13 wins in 24 pairs. The host snapshots
before these series showed 51.75% and 92.68% CPU idle, respectively. Both
Crystal arms had large latency outliers in the initial series.

The nine focused LZ4 examples passed for the scalar reference and the
candidate. Replacing the match loop with one whole-region copy failed
five of those examples. The 57 related compressed-block, Compact, and
typed-scan examples passed. A separate Release check compared 1,309
liblz4-generated blocks and three large-offset cases against expected
bytes, then compared both decoders on 20,000 arbitrary inputs, including
errors and writes to the destination and guard bytes.

| Evidence | SHA-256 |
| --- | --- |
| Scalar Crystal HTTP worker | `e34bedd282005fe2af7d0d9a9f25f9fc7c011b65218c63e432290fc4ae3d9f90` |
| Block-copy Crystal HTTP worker | `72fb08bcbea3a31a86d2c6f62cd4b241b6fcb3db9f60091922049b6c4d11c285` |

### Short disjoint LZ4 matches

After checking the output interval and match distance, the decoder handles
disjoint matches of four through seven bytes with two exact four-byte
copies. The payload ranges start at offsets zero and `match_length - 4`.
Their union covers the match, and the validated distance places the whole
source before the destination. Individual copies stay inside each range
and accept unaligned addresses. The ARM64 Release build lowers this branch
to two 32-bit loads and two stores.

The focused specs cover all four widths, adjacent and separated matches,
one-byte overlap, and exact output slices with canaries. A separate
Release check put exact slices next to inaccessible memory pages at
either end. Both decoders passed 160 valid cases and rejected another
160 cases whose output slices were one byte too short, with no writes
past the preceding literals.

The comparison used `70cba7b493715d9231c5588f1ce76d72d881941a` as the
block-copy reference and changed only the decoder in the candidate
build. The Compact part retained the ten-file manifest hash above. An
independent liblz4 decode matched all 32 frames against the fixture.
The short disjoint path covers 261,980 of the part's 262,033 matches (99.98%).

Both Crystal 1.22.3 builds used `--release -Dparallel_scan_bench` with
Boehm on the M2 Max. The pinned ClickHouse 26.10.1.1201 build ran with
`checksum_on_read=1`. Each worker count used the same preparation and
timer boundaries as the bounded-copy comparison, with four warmups per
arm and 24 rounds balanced across the six arm orders.

| Workers | Block-copy Crystal, ms | Short-copy Crystal, ms | ClickHouse, ms | Short copy / ClickHouse |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 4.622 ± 0.071 | 3.711 ± 0.088 | 2.531 ± 0.153 | 1.47× |
| 4 | 2.460 ± 0.101 | 2.238 ± 0.064 | 1.831 ± 0.051 | 1.22× |

Values are median ± MAD. At one worker the median paired reduction was
0.906 ms (19.4% median paired change), with 24 wins in 24 pairs. At four
workers it was 0.271 ms (10.7%), with 22 wins in 24 pairs. Each of the
six order groups favored the short-copy build at both worker counts.
These results are for this part's match distribution and warm requests.

All 144 timed responses matched the independent 48-byte reduction.
Every ordered 2 MiB export matched before and after timing, `CHECK TABLE`
passed, and the part file hashes remained identical. Separate ClickHouse
diagnostics read all 32 frames at both counts and observed one and four
threads with positive row and compressed-byte counts, respectively.
The LZ4, checksum, and typed-scan regression run passed 69 examples.

| Evidence | SHA-256 |
| --- | --- |
| Block-copy Crystal HTTP worker | `552b54d1700a33b7ef45e806799cb647183cdac66b6785fba535c36634723ea0` |
| Short-copy Crystal HTTP worker | `03ec849329b2d075dc1876a6ff87a5ab1ed9ba03e8c3f5e267a385cf8fc64397` |

### Fixed-width frame copies and prepared readers

CityHash v1 reads little-endian 32- and 64-bit words from checked spans.
Fixed-width copies accept unaligned input and compile to native loads on
ARM64. LZ4 inlines length decoding and copies literals of one to four bytes
at their exact widths after checking both ranges. Three bytes use a two-byte
copy and a one-byte copy. The Release disassembly confirms the width of
those loads and stores. The frame checksum still runs before decoding into
the slab.

The mapping spec counted four `columns.txt` reads after admission for one
part scanned by four workers at `233783e`. With prepared reader reuse it
counts zero, one `data.bin` mapping, and zero additional frame-index builds.
The codec suites passed 21 examples in Debug and Release. The mapping and
parallel scan suites passed 11 examples in Debug and Release, and nine
with `-Dwithout_mt`. The affected codec, transport, Compact, Wide, and
catalog regression run passed 269 examples.

The three Crystal builds used `233783ec27b3930be7d01678a40eee6d4a93494e`
as the reference, adding the codec changes in `e0f72f9` for the second arm
and reader reuse for the third. All used Crystal 1.22.3, LLVM 23.1.5, and
Boehm with `--release -Dparallel_scan_bench` on the M2 Max. The pinned
ClickHouse 26.10.1.1201 binary read the same Compact MRK3 fixture with 131,072 rows,
16 marks, and 32 LZ4 frames across two `UInt64` columns. The fixture and
oracle hashes match the shared-scan profile above.

Each worker count used four warmups per arm and 48 timed rounds, with
each of the 24 arm orders appearing twice. The request timer and cache
and checksum settings followed the comparison contract. All 384 timed
responses matched the independent 48-byte oracle. The ordered 2 MiB
exports and ten part file hashes matched before and after both tracks.
`CHECK TABLE` passed and the native diagnostic observed one and four
threads reading rows at the respective settings.

| Workers | Reference, ms | Codec changes, ms | Codec changes and reader reuse, ms | ClickHouse, ms |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 3.704 ± 0.088 | 1.667 ± 0.070 | 1.672 ± 0.062 | 2.249 ± 0.142 |
| 4 | 2.197 ± 0.132 | 1.717 ± 0.151 | 1.017 ± 0.157 | 1.715 ± 0.113 |

Values are median ± MAD. The combined build took 45% and 46% of the
reference median at one and four workers, respectively. At four workers,
reader reuse saved a paired median of 0.819 ± 0.160 ms over the codec
build and won 46 of 48 pairs. At one worker, which uses the serial path,
the paired median difference was under 0.001 ms (24 wins in 48 pairs).
The combined build won all pairs against ClickHouse at both counts. These
results apply to warm reads of this part and this reduction.

| Evidence | SHA-256 |
| --- | --- |
| Reference Crystal HTTP worker | `971ca414b728e811b4c39ade95fd9e792ae9ff0c6bc273f9986b706e9e53382a` |
| Codec-only Crystal HTTP worker | `e33a1925fdde3f019c3b55f987cf1dc5cc74ff6f14769cf8d6afc920dcc60afc` |
| Combined Crystal HTTP worker | `918b23ab82bee8b41a98c84b6eec2dc7ce1533e65a121d18ad6a9701ae95367e` |

### Compact JSON row assembly reuse

The Compact Advanced root Object decoder reuses a staging hash across marks
and parts in a scan. The first eligible row allocates its 16 GC-traced entry
slots. The hash clears its references after each row, including on failure.
Larger rows use the existing allocation path. Each returned document owns
its paths and lookup table, so it can outlive the staging storage.

The test compared `e65c721` with row assembly reuse on an M2 Max using Crystal
1.22.3 Release and Boehm 8.2.12. Four isolated workers each opened and scanned
two of eight native MRK4 parts with 65,536 rows total, 2,048 rows per mark,
LZ4, and Advanced shared JSON. The workload selected `id`, `doc`, `events`
and `attrs`. The timer includes open, scan and ordered RowBinary assembly.
Every timed and diagnostic run then matched a native ClickHouse 26.10.1.1201
export byte for byte. The 11,577,181-byte export has SHA-256
`e53ffef4dc31068aa61384c1980ccfae15cd1de0ce8bb708b76a14aef5db905b`.

| Measure | Baseline | Reuse |
| --- | ---: | ---: |
| Scan p50, ms | 1,970.1 | 1,935.1 |
| Scan p95, ms | 2,203.2 | 2,146.7 |
| Boehm allocated MiB per scan, median | 1,749.60 | 1,725.62 |
| Allocator mutex acquisition calls across workers, median | 843,502 | 757,441 |
| Allocator mutex acquisition seconds across workers, median | 5.34 | 4.96 |
| Mark mutex acquisition seconds across workers, median | 0.721 | 0.705 |

The scan timing used 24 balanced pairs in fresh processes with a warm file
cache. Reuse was faster in 14 pairs, with a paired median difference of
−31.9 ms on a shared host. The allocation counters and mutex hook ran in
separate eight-pair tracks. Allocated bytes and allocator mutex calls fell
in all eight pairs in their respective tracks. Mutex time sums elapsed
acquisition time from the four worker threads, including scheduler delay.

Sampled allocator refill stacks frequently included `BinaryValue`, value
arrays, and String construction. Staging hash growth was a smaller source
of contention. The timings apply to this mixed-column workload with
part-sharded `scan_typed` calls. Refresh the comparison after changing row
ownership, the allocation runtime, the fixture, or the timer boundary.

The [Compact JSON scan benchmark](COMPACT_JSON_SCAN_BENCHMARK.md) compares
the `id, doc` subset directly with native `readRows`. It reports separate
read and RowBinary serialization times, whole-grid validation counts, and
physical substream selection results.

### Compact LowCardinality(String) dictionary reuse

An eligible Compact typed scan prepares the root `LowCardinality(String)`
schedule once per part. The shared decoder validates each granule's dictionary
and packed row indices against the complete mark grid before the first batch.
Each selected granule gathers string references directly from its own dictionary.
The plan is local to the scan. It supports a single selected root
`LowCardinality(String)` column with optional ordinary `UInt64` companions.
Selections outside this profile or above the workspace preflight use the
regular reader. The source guard checks the data file identity, size and
modification time before batch delivery.

The comparison uses the same native LZ4 Compact MRK4 part in both engines.
The part has 14 columns, 32,768 rows and 16 positive marks of 2,048 rows each.
The selection reads `id UInt64` and `lc LowCardinality(String)` in key order.
The `lc` values cycle through 64 strings from `group-00` to `group-63`.
The live and detached copies match for all 11 part files. The sorted,
compact JSON manifest of paths, sizes and hashes has SHA-256
`691d7149766b1d2701c9d5bcdc6c2b621bf93d75e9194a0420120a6d89494d17`.
The 557,056-byte RowBinary oracle has SHA-256
`7f9800e3de1827e6b05965b9c70222cf0cf6b81c5b84160d63cf68b2563cbd30`.

The Crystal probe opens a fresh `TypedPartTable` with `open_selected_typed`
and serializes `scan_typed_parallel(1)` into a reusable memory buffer. Its
admission and scan-plus-serialization timers run separately. The ClickHouse
26.11.1.2919 probe runs `SELECT id, lc ... ORDER BY id FORMAT RowBinary` with
`max_threads=1` and uses server elapsed time from the buffered HTTP response.
The query runs with checksum verification enabled and query, uncompressed,
filesystem, and deserialization-prefix caches disabled. `EXPLAIN PIPELINE`
shows reading in primary-key order. This timing includes the native SQL pipeline.
Both probes compare the ordered bytes to the oracle after their timers end.

The warm-cache run used ten warmup rounds and 100 randomized rounds on an
M2 Max. The Crystal baseline is `8bfd60bb` and both Crystal builds use
1.22.3 Release with Boehm 8.2.12. Percentiles use the nearest rank.

| Operation | Baseline p50 / p95, ms | Reuse p50 / p95, ms | ClickHouse p50 / p95, ms |
| --- | ---: | ---: | ---: |
| Crystal part admission | 0.874 / 1.043 | 1.217 / 1.412 | |
| Crystal scan and RowBinary | 21.616 / 22.314 | 3.354 / 3.645 | |
| Crystal admission plus scan and RowBinary | 22.504 / 23.267 | 4.587 / 4.926 | |
| ClickHouse server elapsed time | | | 2.004 / 2.245 |

Crystal reduced scan and RowBinary time by 6.44× at p50 and 6.12× at p95.
With admission included, Crystal took 2.29× and 2.19× the native query
time at those percentiles. The scoped comparison is one worker on this part.

| Crystal scan and RowBinary memory | Baseline p50 / p95 | Reuse p50 / p95 |
| --- | ---: | ---: |
| Boehm allocated MiB | 28.074 / 28.085 | 1.709 / 1.721 |
| Boehm collections | 12 / 13 | 2 / 3 |

In five separate ClickHouse queries with `memory_profiler_sample_probability=1`
and the same 4 MiB response buffer, positive `MemorySample` events had a
median sum of 5.946 MiB and a median count of 3,349. ClickHouse measures
query-tracked memory events. Crystal reports process Boehm allocation bytes
for the measured interval.

The [focused spec](../spec/compact_static_low_cardinality_scan_cache_spec.cr)
counted one full-grid read and one dictionary capture per granule per scan
on MRK3 and MRK4. A native-part probe flipped a checksum byte in the last
LowCardinality frame and requested only the first row. The scan raised a
checksum error before its first callback. The full warmup and timing matrix
matched the RowBinary oracle in all 330 runs. `CHECK TABLE` passed after the
run and all 11 files still matched the original manifest. Refresh the
comparison after changing dictionary or index ownership, frame verification,
the fixture, the allocator, or the timer boundaries.

### Compact LowCardinality(String) worker scaling

The follow-up uses the same native MRK4 part and ordered `id, lc` RowBinary
oracle on the M2 Max. Stock Crystal at `0a315f4` accepts this selection with
one worker. A four-worker request raises `UnsupportedFormatError` before
the first callback. The four-worker measurement uses a scratch implementation
for this exact two-column profile. It publishes one checked plan with the
dictionaries and packed indices before dispatch. Each of the four workers
owns a UInt64 decode workspace and gathers strings for its marks. The caller
checks the source and consumes the batches in mark order. Each worker waits
for the callback to return before reusing its storage.

Crystal 1.22.3 used `--release -Dpreview_mt -Dexecution_context` with Boehm
8.2.12 enabled. The timed scratch implementation had diagnostic hooks
disabled. The two worker counts ran the same executable in separate processes
with separate heaps and output buffers. The ClickHouse binary is the same
official arm64 `26.11.1.2919` build at `f18618f`.

Both the Crystal and ClickHouse timers include RowBinary encoding. Crystal
measures part admission separately. ClickHouse uses server elapsed time from
the buffered HTTP query and includes SQL execution. ClickHouse reads in key
order and uses four read sources for `max_threads=4`. A separate query-thread
log probe confirmed that each read source processed 8,192 rows. The minimum
read-task size was set to one mark in both worker configurations.

The warm-cache series used a preflight sample, ten warmups and 100 measured
samples per configuration with randomized order in every round (seed `261122`).
All 555 outputs matched the 557,056-byte oracle. Percentiles use nearest rank.

| Configuration | Admission p50 / p95, ms | Scan and RowBinary p50 / p95, ms | Admission plus scan and RowBinary p50 / p95, ms | Server query p50 / p95, ms |
| --- | ---: | ---: | ---: | ---: |
| Stock Crystal, 1 worker | 0.929 / 1.068 | 3.386 / 3.590 | 4.290 / 4.679 | |
| Scratch Crystal, 1 worker | 0.922 / 1.202 | 3.377 / 3.650 | 4.317 / 4.691 | |
| Scratch Crystal, 4 workers | 0.967 / 1.331 | 3.089 / 3.467 | 4.070 / 4.466 | |
| ClickHouse, 1 worker | | | | 2.029 / 2.354 |
| ClickHouse, 4 workers | | | | 1.723 / 1.996 |

Four Crystal workers reduced scan and RowBinary time by 8.5% at p50 and
5.0% at p95. With admission included, the reductions were 5.7% and 4.8%.
Four ClickHouse workers reduced server time by 15.1% and 15.2%. Crystal
took 1.66× and 1.55× the ClickHouse time with one worker and 1.79× and
1.74× with four workers at those percentiles, with admission measured
separately. The initial control shared one Crystal process between the two
worker counts (seed `261121`). It measured scan p50/p95 of 3.046/3.273 ms with
one worker and 2.755/3.377 ms with four. The p95 ordering reversed in the
isolated run. The one-worker scratch path had one median collection in the
shared process and two in the isolated run.

The preparation timer wraps `prepare_low_cardinality_string_scan_plan` in a
separate instrumented build. It includes checksum verification, decompression
and normalization of the selected LowCardinality streams across the full mark
grid, dictionary and packed-index validation, and the final source stat.
ClickHouse builds its dictionaries inside
[LowCardinality bulk decoding](https://github.com/ClickHouse/ClickHouse/blob/f18618f778f11bee55b37e189a40e2f62cf29d7e/src/DataTypes/Serializations/SerializationLowCardinality.cpp#L588-L636).
The query metrics collected here expose no corresponding preparation timer.

Both instrumented Crystal modes prepared the plan exactly once per scan in
every sample, with 10 warmups and 100 measured samples each. Each four-worker
sample used four distinct execution threads and four nonempty assignments.

| Workers | Preparation p50 / p95, ms | Preparation allocations p50 / p95, MiB | Median share of scan time | Median share of scan allocation |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 0.770 / 0.870 | 0.977 / 0.992 | 23.5% | 57.4% |
| 4 | 0.777 / 0.877 | 0.982 / 0.991 | 27.9% | 64.8% |

Crystal records Boehm `GC.stats.total_bytes` deltas for the scan and RowBinary
interval. In 20 separate instrumented queries per worker count, ClickHouse
records the sum of positive query-scoped `MemorySample` events. The native
counter includes the SQL pipeline and output buffering. The allocation
columns have different accounting scopes.

| Configuration | Scan allocations p50 / p95, MiB | Crystal admission plus scan p50 / p95, MiB | Boehm collections p50 / p95 | ClickHouse sampled allocations p50 / p95, MiB |
| --- | ---: | ---: | ---: | ---: |
| Stock Crystal, 1 worker | 1.709 / 1.714 | 2.329 / 2.337 | 2 / 2 | |
| Scratch Crystal, 1 worker | 1.708 / 1.717 | 2.326 / 2.339 | 2 / 2 | |
| Scratch Crystal, 4 workers | 1.518 / 1.532 | 2.137 / 2.154 | 2 / 2 | |
| ClickHouse, 1 worker | | | | 6.459 / 6.460 |
| ClickHouse, 4 workers | | | | 9.104 / 9.105 |

Every timed ClickHouse query used `checksum_on_read=1`. On a disposable
copy, a one-bit checksum change in the late LowCardinality frame at offset
2,171,649 raised a checksum error before the first callback. In a second
copy, appending a byte during callback one raised a source-size error
before callback two. After the run, `CHECK TABLE` passed and all 11 files in
the live and detached parts still matched the fixture manifest. The scratch
implementation SHA-256 was
`c84af1ed3c40c4498819d562a3221807750952e4177594fc97e2d09746ccfc06`.
Refresh the measurement after changes to the fixture, worker lifecycle,
dictionary and index ownership, verification, runtime or timer boundaries.

### Lazy Compact LowCardinality key materialization

The scan plan owns the normalized index lane and borrows key slices from it
for read-only access. The complete mark grid still passes frame checksums,
dictionary state, byte-wise duplicate detection, and packed ID validation
before the first callback. Duplicate detection reuses one presized set
across marks. A selected mark borrows its packed ID span and creates one
owned String per referenced key in that mark. A dense mark-local cache
shares those String references across rows. Compact lane assembly appends
contiguous byte spans in bulk and takes one detached snapshot of each lane.
The exact String plan checks one-byte IDs directly on a bounded span. The
ordinary reader fallback is selected before transport when the retained
plan and the largest possible gather exceed the workspace preflight.

The focused spec counts plan preparation and String materialization on
both MRK3 and MRK4. A one-mark scan of four two-row marks captured all four
dictionaries and created only the two Strings it returned. An independent
codec probe exercised all four packed ID widths with empty strings, invalid
UTF-8, and embedded NULs. It rejected a duplicate key and out-of-range IDs
of widths one and eight in the second mark. A separate probe mutated input
bytes, mutated input offsets, and appended to the builder after a snapshot.
The detached payload and offsets remained valid through collection. The
reader rejected a one-mark scan before its first callback after a one-bit
change at `data.bin` offset 2,171,649 in a late LowCardinality frame. On
another disposable copy, it detected an append
during callback one and stopped before callback two. The related suites passed
147 examples with the normal runtime and 30 with `-Dwithout_mt`.

The comparison uses the same 32,768-row native MRK4 part and 557,056-byte
ordered RowBinary oracle as the worker-scaling experiment. The reference is
`2b3ba55`. Both Crystal revisions use Crystal 1.22.3 in release mode with
`-Dpreview_mt -Dexecution_context` and Boehm 8.2.12. Each Crystal
configuration has its own process and warmed heap. The one-worker scan uses
the production API. The four-worker builds share the scratch dispatch,
adapted to the current flat mark grid and the plan's per-worker gather
workspace bound.

Crystal times the typed scan and RowBinary output after table admission.
The ClickHouse 26.11.1.2919 server timer includes SQL execution and RowBinary
output. Buffering the response keeps network transfer outside that timer.
ClickHouse uses `checksum_on_read=1` and the same key order and minimum
one-mark read task as above. A thread-log control observed one or four
nonempty read sources. All output comparisons use the actual RowBinary
bytes, and the timing samples exclude the oracle comparison.

The full-scan series interleaves the six configurations in randomized order
with 20 warmup and 200 measured rounds (seed `1511506145`). All 1,320
outputs matched the oracle. Native `CHECK TABLE` passed after the run, and
the live and detached parts each matched all 11 fixture file hashes.
Percentiles use nearest rank. Stage recording was disabled in these builds.
Allocation deltas cover the Crystal scan and RowBinary interval and come from Boehm
`GC.stats.total_bytes`. The host's one-minute load average was 14.04 before
the series and 13.48 after it, on 12 logical CPUs.

| Configuration | Admission p50 / p95, ms | Scan and RowBinary p50 / p95, ms | Admission plus scan and RowBinary p50 / p95, ms | Scan allocations p50 / p95, MiB | Boehm collections p50 / p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Crystal reference, 1 worker | 0.939 / 1.408 | 3.414 / 3.898 | 4.343 / 5.306 | 1.707 / 1.717 | 2 / 2 |
| Crystal lazy, 1 worker | 1.093 / 1.592 | 2.899 / 3.579 | 4.051 / 5.010 | 1.387 / 1.398 | 1 / 2 |
| Crystal reference, 4 workers | 1.290 / 1.724 | 3.196 / 4.895 | 4.499 / 6.752 | 1.517 / 1.531 | 2 / 2 |
| Crystal lazy, 4 workers | 0.957 / 1.415 | 3.063 / 4.722 | 4.033 / 5.853 | 1.192 / 1.209 | 2 / 2 |

| Workers | ClickHouse server p50 / p95, ms | Crystal lazy scan time / ClickHouse time, p50 / p95 | ClickHouse positive MemorySample p50 / p95, MiB |
| ---: | ---: | ---: | ---: |
| 1 | 2.004 / 3.144 | 1.45× / 1.14× | 6.402 / 6.403 |
| 4 | 1.715 / 3.068 | 1.79× / 1.54× | 8.964 / 8.990 |

The native allocation figures come from five separately profiled queries
per worker count and include the SQL pipeline and output buffering.
Crystal scan p50/p95 fell 15.1%/8.2% with one worker and 4.1%/3.5% with
four. Median scan allocation fell 18.8% and 21.4%, respectively. The
four-worker Crystal experiment took 5.7% longer at p50 than the one-worker
production scan on this fixture.

The preparation phases were measured in separate instrumented one-worker
builds, with 10 warmups and 100 samples per build. Both builds also verified
the full RowBinary oracle. Whole preparation percentiles come from the
duration and allocation totals of each scan's preparation phase.

| Preparation stage | Reference p50 / p95, µs | Lazy p50 / p95, µs | Reference allocated p50 / p95, KiB | Lazy allocated p50 / p95, KiB |
| --- | ---: | ---: | ---: | ---: |
| Read Compact window | 139 / 360 | 156 / 479 | 206 / 210 | 206 / 213 |
| Normalize streams | 435 / 611 | 170 / 400 | 439 / 447 | 395 / 403 |
| Validate and capture dictionary and ID plan | 185 / 513 | 40 / 303 | 359 / 366 | 33 / 37 |
| Whole preparation | 790 / 1,136 | 511 / 722 | 1,006 / 1,016 | 634 / 646 |

A paired series ran `scan_typed_window(0, 2048)` with one worker to isolate
the first-mark workload, using 20 warmup and 200 measured rounds (seed
`236048551`). All 440 scans returned the 34,816-byte oracle prefix in one
callback. Scan p50/p95 fell from 0.962/1.264 to 0.642/0.758 ms and scan
allocations fell from 1.025/1.034 to 0.670/0.680 MiB. Including admission,
p50/p95 fell from 2.109/2.448 to 1.793/2.001 ms.

### Reusing the Compact UInt64 mapping beside LowCardinality(String)

For one root `LowCardinality(String)` with ordinary `UInt64` companions,
the little-endian reader shares the physical context at admission. A
nonempty scan that publishes a checked LowCardinality plan opens one
read-only `data.bin` mapping for its companion marks. The mapping uses
the admitted frame index and authenticates the touched frames as each
numeric mark is requested. The admitted LowCardinality plan still checks
the complete mark grid before delivery.

The scan binds the mapping's open file descriptor to the source of the
LowCardinality plan. It checks source identity, size and modification time
before reading a later mark and before yielding a batch. The scan owns
the mapping and closes it even if a callback raises. The
[focused spec](../spec/compact_low_cardinality_companion_scan_image_spec.cr)
exercises MRK3 and MRK4 with four marks and two `UInt64` companions. After
admission, the scan went from nine transient mappings and nine index
builds to one transient mapping for the LowCardinality plan and one retained
mapping for both companions. Only the transient mapping builds an index
during the scan.

On disposable copies of the native MRK4 fixture, a bad LowCardinality
checksum at byte `2171649` prevents the first callback even for a one-mark
window. A bad checksum at byte `2094652` in a frame used only by a late
`UInt64` mark permits the first-mark window and rejects the later mark when
selected. Replacing `data.bin` with a new inode of the same size and mtime
or truncating it during callback one prevents callback two.

The affected tests passed with `-Dpreview_mt -Dexecution_context` (154
examples) and `-Dwithout_mt` (35 examples). The mixed selection replaces the
formerly separate reader contexts with one context. If the preflight declines
the LowCardinality plan, the ordinary readers can still use that context
without opening a retained scan image. The mapping assumes a sealed part.

The one-worker comparison uses the same native 32,768-row MRK4 part and
ordered `id, lc` RowBinary oracle as above. Crystal reference `d925145` and
the candidate run the public `scan_typed_parallel(1)` API in separate
processes with Crystal 1.22.3 Release and Boehm 8.2.12. The Crystal total adds
part admission and scan plus RowBinary emission. ClickHouse 26.11.1.2919
measures server elapsed time, including SQL execution and RowBinary encoding.
The HTTP response is buffered and the oracle equality checks run outside the
timers. ClickHouse uses the same ordered scan and `checksum_on_read=1`.

Every output matched the oracle in 20 warmup and 200 measured interleaved
rounds (seed `1511506145`, 660 results). The host load average was 11.00
before and 11.16 after on 12 logical CPUs. All percentiles use nearest rank.

| One worker | Admission p50 / p95, ms | Scan and RowBinary p50 / p95, ms | Total p50 / p95, ms | Scan allocation p50 / p95, MiB |
| --- | ---: | ---: | ---: | ---: |
| Crystal reference | 1.023 / 1.438 | 2.909 / 3.459 | 4.045 / 4.600 | 1.390 / 1.401 |
| Crystal shared mapping | 0.671 / 0.812 | 1.735 / 1.955 | 2.405 / 2.701 | 1.237 / 1.245 |
| ClickHouse server | | | 1.936 / 2.623 | |

Crystal total p50/p95 fell 40.5%/41.3% and was lower in every measured
round. Median scan allocation fell 11.0%, measured by Boehm allocation-byte
deltas. Both builds had a median of two Boehm collections per invocation
including admission. Crystal took 1.24×/1.03× the ClickHouse server time at
p50/p95 with admission included.

A separate one-worker series selected the first mark with
`scan_typed_window(0, 2048)`. It used the same seed and 20 warmup and 200
measured rounds per build. All 440 runs returned one batch with the
34,816-byte oracle prefix (SHA-256
`bbe81073aeb589ed0db4e092cc4911de7901b60fe328e5186f79e69ef2962b08`).
Admission plus scan and RowBinary p50/p95 went from 1.565/1.821 to
1.332/1.832 ms. The scan and RowBinary interval alone went from
0.675/0.799 to 0.686/0.807 ms. The candidate spent about as much time in
the first-mark scan while median total allocation fell from 1.291 to
1.110 MiB. The first-mark series timed the two Crystal builds.

A separate interleave on the same part ran both Crystal builds with an
identical scratch four-worker adapter. It prepares one checked
LowCardinality plan, distributes the 16 marks across four isolated worker
contexts, and emits batches in mark order. Each worker owns a decode
workspace and waits for its batch callback before reusing it. Both builds
check the source before each numeric mark. The reference reads each mark
through its transient mapping and the candidate borrows one shared mapping.
Diagnostic runs confirmed four distinct worker threads with 8,192 rows each.
At `bfa5773` the public mixed-column Compact path used one worker.

ClickHouse ran the same query with `max_threads=4` and checksum verification.
The timed Crystal builds had diagnostic hooks disabled. The four-worker
interleave used the same timer boundaries and seed as the one-worker run,
with 20 warmups and 200 measured rounds per engine (660 exact results). Host
load average was 11.22 before and 11.92 after on 12 logical CPUs.

| Four workers | Admission p50 / p95, ms | Scan and RowBinary p50 / p95, ms | Total p50 / p95, ms | Scan allocation p50 / p95, MiB |
| --- | ---: | ---: | ---: | ---: |
| Crystal reference, scratch adapter | 1.003 / 1.456 | 3.177 / 6.142 | 4.254 / 7.534 | 1.196 / 1.210 |
| Crystal shared mapping, scratch adapter | 0.857 / 1.425 | 1.095 / 1.891 | 1.945 / 3.316 | 1.059 / 1.074 |
| ClickHouse server | | | 1.836 / 2.762 | |

Crystal total p50/p95 fell 54.3%/56.0%, with lower latency in 199 of 200
measured rounds. Median scan allocation fell 11.4%. Boehm collections per
invocation p50/p95 fell from 2/3 to 1/2. Crystal took 1.06×/1.20× the
ClickHouse server time at p50/p95 with admission included. The four-worker
adapter SHA-256 was
`6fa94235d0219278267ff51e9a62cfd4e6f443d140091912b46d18c17d8d7f20`.

A separate instrumented series used five warmups and 30 measured rounds
per Crystal build. All 70 runs matched the oracle and the four-worker
assignment. LowCardinality preparation p50/p95 went from 0.547/0.659 to
0.279/0.572 ms. Median preparation allocation stayed near 0.62 MiB.
Summed elapsed time across the 16 companion reads went from 6.506/7.654
to 0.179/0.210 ms, excluding the candidate's one image open at
0.097/0.124 ms. The sum across workers can exceed scan wall time.

`CHECK TABLE` passed after the comparisons. The live and detached parts
both still matched the original 11-file manifest.

Refresh these comparisons after changing context or mapping ownership,
mark selection, source checks, batch lifetime, the worker adapter, the
fixture, the allocator, or the timer boundaries.

### Public Compact LowCardinality(String) parallel scan

This profile extends `TypedPartTable#scan_typed_parallel` and its
`OfflineTable` delegate to ordinary Compact MRK3 and MRK4 parts on
little-endian builds with execution contexts. The selection has one exact
root `LowCardinality(String)` column and optional ordinary `UInt64`
columns. Every selected part must admit the same profile. The scheduler
applies the existing worker count and nonempty-mark caps, mark partitioning,
and ordered callbacks. The one-worker and one-nonempty-mark calls use the
serial entrypoint.

Before dispatch, the caller checks the complete LowCardinality grid once
per part, including its source identity, frame checksums, dictionary
payloads, and packed indices. The existing materialization allowance bounds
the retained plans and simultaneous worker workspaces. The caller rejects
work that exceeds that allowance before the first callback. Each worker
owns its decode workspace and borrows an immutable part plan. It
materializes String values on demand for its assigned marks. The scan
opens at most one source-bound read-only mapping per part with selected
numeric columns. Workers authenticate accessed numeric frames and
check source identity before reading. The caller checks source identity
again before delivery. Use a sealed part for the duration of the scan.

The caller acknowledges each delivered batch before a worker can reuse
its slices. On failure, it closes the channels, joins the contexts, and
closes the scan mappings. Revert the feature commit to restore the
preceding admission behavior.

The regression suite passed 141 examples with `-Dpreview_mt
-Dexecution_context`. The focused `spec/compact_low_cardinality_parallel_scan_spec.cr`
passed four release examples with the same flags and three with
`-Dwithout_mt`. It compares public output with serial rows and coordinates
across multiple parts, observes four distinct decoding threads, and checks
one plan build per part. Failure cases cover a late dictionary checksum
error, a selected numeric checksum error, source replacement after a
callback, and callback failure followed by a new scan. A nested scan leaves
the outer borrowed batch intact.

The comparison used the native LZ4 MRK4 fixture and sorted `id, lc`
RowBinary oracle from [the dictionary-reuse run](#compact-lowcardinalitystring-dictionary-reuse).
It has 32,768 rows in 16 positive marks of 2,048 rows and one terminal
mark. The sorted file manifest covers 11 files and has SHA-256
`691d7149766b1d2701c9d5bcdc6c2b621bf93d75e9194a0420120a6d89494d17`.
The independent oracle has 557,056 bytes and SHA-256
`7f9800e3de1827e6b05965b9c70222cf0cf6b81c5b84160d63cf68b2563cbd30`.

Each Crystal invocation opened a new reader and encoded the public scan
output into a reusable buffer with 2,048 rows per batch. Admission and
scan plus RowBinary were measured separately. Total time is the sum for
each invocation, before taking percentiles. ClickHouse server `elapsed_ns`
from the buffered HTTP response includes SQL execution and RowBinary
encoding. Transfer and byte equality checks were outside the timers.
The machine was an Apple M2 Max with 12 logical CPUs and macOS 26.6.2.
Crystal ran release builds of 1.22.3 with `-Dpreview_mt -Dexecution_context`
and Boehm 8.2.12. Both runs interleaved the five configurations in a random
order within each round. Each run used 20 warmup and 200 timed rounds per
configuration and nearest-rank percentiles. The one-minute host load
averages before and after each run were 9.48/9.48 and 6.75/6.85.

The ClickHouse query is `SELECT id, lc FROM benchv2.live_compact ORDER BY id
... FORMAT RowBinary`. Set `max_threads` to the requested worker count and
`checksum_on_read=1`. Enable `optimize_read_in_order` and
`query_plan_read_in_order`. Set `merge_tree_min_read_task_size=1` and both
`merge_tree_min_rows_for_concurrent_read` and
`merge_tree_min_bytes_for_concurrent_read` to zero. Disable the query,
query-condition, uncompressed, filesystem, and deserialization-prefix caches.
Separate query-thread log probes observed one reader of 32,768 rows or four
readers of 8,192 rows each, respectively, in ten queries at each worker
count. The public Crystal four-worker probe observed four running contexts
and 16 marks of 2,048 rows.

| Seed | Configuration | Admission p50 / p95, ms | Scan and RowBinary p50 / p95, ms | Total p50 / p95, ms |
| --- | --- | ---: | ---: | ---: |
| 2026112101 | Crystal `bfa5773`, 1 worker | 0.821 / 1.069 | 1.493 / 1.896 | 2.395 / 2.631 |
| 2026112101 | Crystal public, 1 worker | 0.684 / 1.065 | 1.482 / 1.849 | 2.338 / 2.575 |
| 2026112101 | Crystal public, 4 workers | 0.628 / 0.736 | 1.338 / 1.546 | 1.967 / 2.292 |
| 2026112101 | ClickHouse 26.11.1.2919, 1 worker | | | 1.712 / 1.915 |
| 2026112101 | ClickHouse 26.11.1.2919, 4 workers | | | 1.393 / 1.697 |
| 2026112102 | Crystal `bfa5773`, 1 worker | 0.699 / 1.095 | 1.582 / 1.948 | 2.473 / 2.668 |
| 2026112102 | Crystal public, 1 worker | 0.711 / 1.070 | 1.507 / 1.932 | 2.409 / 2.629 |
| 2026112102 | Crystal public, 4 workers | 0.644 / 0.733 | 1.365 / 1.552 | 2.016 / 2.243 |
| 2026112102 | ClickHouse 26.11.1.2919, 1 worker | | | 1.718 / 1.942 |
| 2026112102 | ClickHouse 26.11.1.2919, 4 workers | | | 1.432 / 1.657 |

At four workers Crystal's total p50 was 1.41× ClickHouse and p95 was
1.35× in both runs. Within Crystal, four workers shortened total p50
by 16% and p95 by 11–15%. Median Boehm allocation during scan and RowBinary
fell from 1.237–1.238 MiB to 1.062–1.063 MiB. Scan collection counts
were 1/2 at p50/p95 with one worker and 1/1 at four workers.
All 2,200 warmup and timed outputs matched the oracle byte for byte.
`CHECK TABLE` passed after the second run, and all 11 file hashes still
matched between the live and detached parts.

Refresh the comparison when the fixture, timer boundaries, allocator, source
checks, dictionary ownership, or worker and mapping lifecycle change.

#### Reusing an admitted Compact reader

Sequential calls to `TypedPartTable#scan_typed_parallel` can use one reader
for the same sealed parts and selected columns. Reader admission owns the
Compact column roster, mark grid, and compressed frame index. Each scan
maps the current source, checks its headers against the admitted index,
and authenticates the selected frames before decode. The decoded dictionary,
packed row IDs, and numeric workspaces belong to that scan. A part's
transport limits apply to the whole scan, including all its workers and
companions, with the admission charges included. Open a new reader when
the part or column selection changes. A serial scan whose dictionary plan
exceeds the workspace allowance uses the existing per-mark fallback and its
reader-scoped budget.

The [regression spec](../spec/compact_low_cardinality_parallel_scan_spec.cr)
repeats the one- and four-worker calls against the same reader, observes
zero frame-index rebuilds after admission, and compares batch coordinates
and values. The corruption control changes a same-size frame header or
checksum between calls and requires an error before the affected callback.
Revert the reuse commit to restore the preceding per-scan frame indexing
and transport accounting.

The comparison repeats the native MRK4 `id, lc` workload above with the
same 16 positive marks and final mark. Both Crystal builds use release mode
and Boehm GC. The baseline is `ed851bf`. For each worker count, the
fresh-reader control opens `TypedPartTable` per request, times admission
separately, then runs `scan_typed_parallel` and writes RowBinary. The
retained-reader control on the baseline reopens every 16 calls outside the
scan timer because one baseline reader exhausted its file-byte budget on
call 60. The candidate uses a single reader for all calls in each retained
series. Each seed starts a separate Crystal process and heap per lane.

The ClickHouse 26.11.1.2919 timer is the same buffered server `elapsed_ns`
used above, with `checksum_on_read=1`. It covers the SQL pipeline and
RowBinary output. The Crystal scan timer covers typed batch delivery and
RowBinary output. The test compares the returned bytes with the independent
oracle outside both timers, with Boehm allocation deltas recorded during
the Crystal scan interval.

The two interleaves used seeds `2026112101` and `2026112102`, each with 20
warmups and 200 timed samples per lane on the same Apple M2 Max and macOS
26.6.2. Crystal 1.22.3 ran with `--release -Dpreview_mt -Dexecution_context
--no-debug` and Boehm 8.2.12. The one-minute load averages were 5.28/5.02
and 5.71/5.65 before and after the two runs. The tables pool the 400 timed
samples per lane and use nearest-rank percentiles.

| Scan and RowBinary | 1 worker p50 / p95, ms | 4 workers p50 / p95, ms |
| --- | ---: | ---: |
| Crystal `ed851bf`, fresh reader | 1.393 / 1.587 | 1.294 / 1.455 |
| Crystal `ed851bf`, reopen every 16 scans outside the timer | 1.418 / 1.760 | 1.276 / 1.488 |
| Crystal reuse build, fresh reader | 1.393 / 1.524 | 1.300 / 1.433 |
| Crystal reuse build, retained reader | 1.402 / 1.675 | 1.303 / 1.478 |
| ClickHouse 26.11.1.2919, SQL and RowBinary | 1.768 / 2.160 | 1.473 / 1.835 |

| Fresh Crystal reader | 1 worker admission p50 / p95, ms | 1 worker total p50 / p95, ms | 4 workers admission p50 / p95, ms | 4 workers total p50 / p95, ms |
| --- | ---: | ---: | ---: | ---: |
| `ed851bf` | 0.586 / 0.782 | 1.992 / 2.297 | 0.581 / 0.792 | 1.883 / 2.135 |
| Reuse build | 0.582 / 0.921 | 1.975 / 2.352 | 0.589 / 0.749 | 1.887 / 2.093 |

The initial opens in the retained lanes took 0.79–0.97 ms. Reusing those
readers avoids about 0.59 ms of warmed admission at the median per request.
Relative to opening a fresh reader under the same build, the retained
reader's total was about 29–31% lower at p50 and 29% lower at p95.
Against the baseline with admission outside the timer, the four-worker
p50 rose 2.1% and p95 fell 0.7%. The one-worker change varied by seed,
including a p95 increase of 11.6% and a p95 decrease of 10.0%. Median
Boehm allocation fell by 6.6 KiB and 8.1 KiB per scan at one and four
workers, respectively. With the retained reader, four workers lowered p50
by 7.1% and p95 by 11.7% relative to one worker.

The retained Crystal scan took 0.79×/0.78× of ClickHouse server p50/p95 on
one worker and 0.88×/0.81× on four workers for this fixture and these timers.

The focused execution-context suite passed 40 examples and the
`-Dwithout_mt` profile passed five. MRK3 and MRK4 tests observed zero frame
index rebuilds after admission. Same-size header and checksum mutations
raised before the first affected callback. The release smoke test reused
one reader for 70 scans at each worker count and checked the oracle on
each scan. The measured interleaves checked all 4,400 outputs, including
warmups, byte for byte against the same RowBinary oracle. All 11 file
hashes in the live and detached parts still matched the fixture manifest
after timing, and ClickHouse `CHECK TABLE` passed.
Ten separate ClickHouse queries at each setting confirmed one reader of
32,768 rows or four readers of 8,192 rows in `system.query_thread_log`.

Refresh this comparison when the fixture, allocator, timer boundaries,
checksum or header validation, or reader and worker lifetimes change.

#### Retaining Compact LowCardinality data mappings

The mapping session is scoped to the reader's selected sealed parts. The
`TypedPartTable#with_retained_compact_mmaps` API admits the existing
little-endian Compact MRK3 and MRK4 root
`LowCardinality(String)` profile with optional ordinary `UInt64` companions.
It opens a read-only mapping per part on first use and retains it across
sequential calls to `session.scan_typed_parallel`. The session owns the
mappings and closes them at block exit after the scan workers have joined.
Typed callback slices remain valid until the callback returns. Use the
session on the fiber that opened the block, with one active scan at a time.
The workers borrow the mapping through the scan's checked read paths.

Before a scan touches a retained mapping, the part path must still name the
regular file pinned on first map with the admitted size and pinned
modification time. Open binds the descriptor to the path and checks the
path again after mapping. A shared read-only mapping lets checksum and
frame-header validation see writes to the mapped inode between scans.
Current geometry and selected frame checksums are verified for each scan.
The caller keeps part files immutable for the reader's lifetime. The
transport budget, decoded dictionary, and worker-local decode storage
still belong to each scan. A serial scan that falls back to per-mark
dictionary reads keeps its ordinary mapping lifetime.

On `cab56f0`, the mapping probe observed two opens and two closes of
`data.bin` per scan for a mixed `UInt64` and `LowCardinality(String)`
selection. It counted one mapping for LowCardinality normalization and
one for the indexed `UInt64` reader at both worker counts. The retained
session spec observed one shared map per part across sequential one-worker,
four-worker, and one-worker scans of MRK3 and MRK4 parts, followed by one
close per map. It compares ordered rows and offsets and checks path
replacement, same-inode frame corruption, callback failure, early break,
and scope exit. The focused LC parallel, dictionary-cache, and companion
image specs passed 17 examples with `-Dpreview_mt -Dexecution_context`
and 13 with `-Dwithout_mt`.
The existing `compressed_block_spec.cr` and `mmap_data_source_spec.cr`
passed 21 examples through the ordinary transport and mapping paths.

The benchmark used the same [native LZ4 MRK4 part and RowBinary oracle](#compact-lowcardinalitystring-dictionary-reuse).
Both Crystal lanes reuse one admitted reader. The baseline is `cab56f0`
and the candidate opens one mapping session before its first scan. Both
time the public typed scan and RowBinary encoding into a reusable buffer.
The ClickHouse 26.11.1.2919 comparator uses buffered server `elapsed_ns`
for `SELECT id, lc ... ORDER BY id FORMAT RowBinary`, with the worker,
checksum, and cache settings from the [public scan comparison](#public-compact-lowcardinalitystring-parallel-scan).
That time includes the SQL pipeline. Crystal reader admission, HTTP
transfer, and byte equality checks are outside the reported times.

Two randomized interleaves (`2026112101` and `2026112102`) each ran 20
warmups and 200 timed scans per lane. The table pools 400 samples per lane
with nearest-rank percentiles. Runs used an Apple M2 Max with macOS 26.6.2
and Crystal 1.22.3 release builds with `-Dpreview_mt -Dexecution_context`
and Boehm 8.2.12. The one-minute host load was 5.25 on the first run and
5.05 on the second. All 2,640 timed and warmup outputs matched the
557,056-byte RowBinary oracle. Every Crystal output contained 16 ordered
batches of 2,048 rows. `CHECK TABLE` passed after the run and all 11
files in both copies of the part still matched the original manifest.
In ten separate queries at each worker count, `system.query_thread_log`
showed one reader of 32,768 rows or four readers of 8,192 rows each.

| Configuration | 1 worker p50 / p95, ms | 4 workers p50 / p95, ms |
| --- | ---: | ---: |
| Crystal `cab56f0`, retained reader | 1.410 / 1.738 | 1.270 / 1.379 |
| Crystal retained mapping session | 1.138 / 1.444 | 0.985 / 1.082 |
| ClickHouse 26.11.1.2919, SQL and RowBinary | 1.308 / 1.479 | 1.049 / 1.197 |

The new session lowered Crystal p50/p95 by 19.3%/16.9% with one worker
and 22.4%/21.5% with four. Its times were 13.0%/2.4% below the ClickHouse
query with one worker and 6.1%/9.6% below with four. The direction held in
both interleaves. Four workers lowered the retained scan's own p50/p95 by
13.5%/25.0%.

The initial Crystal reader admissions ranged from 0.854 to 1.488 ms.
Opening the session took 0.459–0.708 µs. Its two first scans per worker
count included lazy mapping and took 1.373–1.485 ms with one worker and
0.950–0.990 ms with four. The baseline's two first scans took 1.449–1.612 ms
with one worker and 1.128–1.270 ms with four. Median Boehm allocation rose
from 1,286,560 to 1,288,992 bytes per scan with one worker and from 1,104,080
to 1,105,984 bytes with four. Boehm remained active throughout both runs.

Refresh these timings after changing the fixture, timer boundaries,
allocator, mapping or worker lifetime, or checksum and header validation.

#### Transferring Compact physical window buffers

The checked contiguous-window reader can transfer its fresh range buffers,
shard roster, and granule roster into one window owner. These allocations
have no caller aliases. Public constructors and snapshot accessors detach
mutable inputs and outputs. The reader accounts for transport work and checks
the current frame geometry and selected frame checksums before returning the
window. LowCardinality normalization validates the complete grid. The
ordinary normalizer reads shallow copies of the protected granule and
shard rosters. In this comparison the cursor took its own payload snapshot
and the normalized lanes owned their output bytes. The materialization
allowance continues to apply the conservative four-copy estimate.

On the native `id, lc` fixture, the prediction is lower Boehm allocation
during the retained scan at both worker counts. An MRK3 and MRK4 check must
detect construction-time shard clones and verify that changing a public
snapshot cannot change the retained window. The checksum and ordered
RowBinary probes from the retained mapping comparison also apply. Reverting
the change restores eager detachment during assembly and normalization.

The [window regression](../spec/compact_physical_context_w259_spec.cr)
counted two shard clones for the single-slot MRK3 test and four for the
two-slot MRK4 test on `2a230ca`. Both counts reached zero after the transfer.
The test changes a returned byte snapshot, clears a returned granule roster,
and clears a public constructor's input roster. The corresponding windows
still return the original bytes. The focused physical context, capture,
typed reader, LowCardinality scan, compressed block, and mmap suites passed
89 examples with execution contexts. With the final normalizer change, the
typed adversary, Dynamic, and recursive-capture suites passed another 23
examples. The physical-window and LowCardinality suites passed 17 examples
with `-Dwithout_mt`.

Both comparisons used the reconstructed pinned Compact MRK4 part for
the Crystal releases and ClickHouse 26.11.1.2919. All 11 file hashes
matched the original manifest. Each Crystal process opened one retained reader
and mapping session. The timer covered dictionary preparation, the typed
scan, and RowBinary encoding into a reusable buffer. The ClickHouse buffered
HTTP `elapsed_ns` covered server SQL execution and RowBinary encoding with
`checksum_on_read=1`.
Reader admission, transfer, and byte equality checks were outside the timers.

The first comparison isolated the transfer during window assembly. The two
interleaves used seeds `2026112901` and `2026112902`, 20 warmups,
and 200 timed scans per lane per seed. The table pools 400 timed samples
per lane with nearest-rank percentiles. Both Crystal release builds used
Crystal 1.22.3 with `-Dpreview_mt -Dexecution_context --no-debug` and Boehm
8.2.12. The Apple M2 Max ran macOS 26.7.3. The one-minute host load was
2.62 before the run and 2.57 after timing and the thread probes. All 2,648
timed, warmup, and Crystal first-scan outputs matched the 557,056-byte
RowBinary oracle. Each Crystal result delivered 16 ordered batches of
2,048 rows. Ten separate ClickHouse queries at each worker count observed
one or four threads with positive row counts and a sum of 32,768 rows.

| Configuration | 1 worker p50 / p95, ms | 4 workers p50 / p95, ms |
| --- | ---: | ---: |
| Crystal `2a230ca`, retained mapping session | 1.091 / 1.191 | 0.896 / 1.022 |
| Crystal window transfer only, retained mapping session | 1.134 / 1.429 | 0.813 / 0.994 |
| ClickHouse 26.11.1.2919, SQL and RowBinary | 2.209 / 2.494 | 1.837 / 2.057 |

Median Boehm allocation fell from 1,291,072 to 1,150,432 bytes per scan
with one worker and from 1,107,280 to 967,280 bytes with four. Four workers
lowered the candidate's p50/p95 by 28.3%/30.5% relative to one worker.
Relative to the baseline, one-worker p50/p95 rose 3.9%/19.9% and
four-worker p50/p95 fell 9.2%/2.7%. Both seeds showed these directions.
The candidate took 0.51×/0.57× of ClickHouse server p50/p95 with one
worker and 0.44×/0.48× with four under the stated timer boundaries.

In a separate one-worker diagnostic, both releases also read
`GC.prof_stats.gc_no` outside the timer. Two randomized interleaves used
fresh processes, opposite startup orders, 20 warmups, and 250 timed scans
per lane per seed. Each of the 1,080 outputs passed the ordered batch and
RowBinary checks. The candidate collected twice on 206 of 500 timed scans.
All 25 samples in its slowest 5% collected twice. The baseline collected
once on 493 scans and zero times on seven. With exactly one collection,
baseline and candidate p95 were 1.162 and 1.157 ms. The candidate's
two-collection group had a p95 of 1.437 ms. The probe associates the tail
with the changed collection cadence in this process layout.

The final build also used the shallow rosters in the normalizer. Each
lane reran both seeds with the same warmup, timing, and byte-check
procedure. The one-minute load was 2.31 before the run and 2.52 after.
All 2,648 outputs matched the oracle, and the 20 separate ClickHouse
thread probes again observed the requested reader counts and 32,768
total rows. `CHECK TABLE` passed and all 11 part hashes still matched.

| Configuration | 1 worker p50 / p95, ms | 4 workers p50 / p95, ms |
| --- | ---: | ---: |
| Crystal `2a230ca`, retained mapping session | 1.114 / 1.243 | 0.934 / 1.069 |
| Crystal window transfer and shallow rosters | 1.089 / 1.232 | 0.759 / 1.014 |
| ClickHouse 26.11.1.2919, SQL and RowBinary | 2.232 / 3.177 | 1.858 / 2.622 |

Median Boehm allocation fell from 1,290,848 to 1,053,952 bytes per scan
with one worker and from 1,108,128 to 870,544 bytes with four. Relative
to the concurrent baseline, one-worker p50 fell 2.3% and p95 stayed
within 1% when pooled. The two seeds changed one-worker p95 by -2.5%
and +0.1%. Four-worker p50 fell 18.7% pooled and 17.0% and 25.6% by seed.
Four-worker p95 fell 5.2% pooled and 4.4% and 4.5% by seed. The final
build's one-to-four-worker speedup was 1.43× at p50 and 1.22× at p95.

The Crystal p50 took 0.49× and 0.41× of the ClickHouse server p50 with
one and four workers, respectively. Server p95 varied across seeds from
2.521 to 3.914 ms with one worker and from 2.226 to 4.625 ms with four.
These comparisons cover the scan and the server SQL path under the
timer scopes above. Refresh after changing the fixture, timer
boundaries, collector, roster or cursor ownership, or source verification.

#### Borrowing Compact window payloads during normalization

The ordinary BinaryBulk normalizer can borrow complete decompressed MRK3
and MRK4 window payloads through read-only slices. The physical window owns
those bytes throughout normalization. Lane construction still copies into
owned output, and public cursors and sparse Dynamic capture keep their
existing isolation. Complete cursors require every payload and enforce the
same callback roster, grammar extents, and consumption checks. Budget
allowances and frame checksum verification stay in force.

The [copy regression](../spec/compact_typed_w260_spec.cr) counts one payload
snapshot for the MRK3 tape and three for the MRK4 callbacks on `9ce30ff`.
Both counts reach zero with the same normalized LowCardinality values. The
tests check read-only shared subslices, writable detached public reads, and
rejection of an unread MRK4 payload with zero extent. The physical window,
typed, LowCardinality, writer, sparse Dynamic, and transport suites passed
116 examples with `-Dpreview_mt -Dexecution_context`. The typed and
LowCardinality suites passed 39 examples with `-Dwithout_mt`. Reverting
restores cursor-owned snapshots in the ordinary normalizer.

The comparison used the same native Compact LZ4 MRK4 `id, lc` part, ordered
RowBinary oracle, and timer boundaries as the window-transfer run. Both
Crystal releases reuse an admitted reader and mapping session, then time
the typed scan with dictionary preparation and RowBinary encoding. The
ClickHouse 26.11.1.2919 time is buffered HTTP `elapsed_ns` for the server
SQL pipeline and RowBinary. Each query uses `checksum_on_read=1` and the
worker and cache settings from the public scan comparison. The 4 MiB HTTP
buffer holds the complete response. Response transfer and byte checks are
outside the reported timers.

Two interleaves with seeds `2026112901` and `2026112902` used 20 warmups and
200 timed samples per lane per seed, with fresh Crystal processes at each
seed. The 400 timed samples per lane are pooled with nearest-rank
percentiles. Both release builds used Crystal 1.22.3 with
`--no-debug -Dpreview_mt -Dexecution_context` and Boehm 8.2.12 on the M2 Max.
The one-minute load was 1.79 before the run and 2.05 after the thread
probes. All 2,648 timing, warmup, and first-scan outputs matched the
557,056-byte oracle. Each Crystal result delivered 16 ordered batches
of 2,048 rows. The 20 ClickHouse thread probes confirmed the requested
one or four threads with positive reads and 32,768 total rows. After
the run, `CHECK TABLE` passed and all 11 part hashes matched.

| Configuration | 1 worker p50 / p95, ms | 4 workers p50 / p95, ms |
| --- | ---: | ---: |
| Crystal `9ce30ff`, retained mapping session | 1.213 / 1.320 | 0.929 / 1.150 |
| Crystal with borrowed cursor payloads | 1.210 / 1.306 | 0.910 / 1.150 |
| ClickHouse 26.11.1.2919, SQL and RowBinary | 1.583 / 1.830 | 1.234 / 1.466 |

Median Boehm allocation dropped from 1,053,488 to 1,010,512 bytes per
scan with one worker and from 871,120 to 828,432 with four. This saved
42.0 KiB (4.1%) and 41.7 KiB (4.9%), respectively. Relative to `9ce30ff`,
pooled one-worker p50/p95 fell 0.2%/1.1%. Four-worker p50 fell 2.1% pooled
and 1.0% and 4.5% by seed. Four-worker p95 changed by +2.4% and -0.5% by
seed and stayed within 0.1% pooled. The new one-to-four-worker speedup was
1.33× at p50 and 1.14× at p95.

Under the stated timer boundaries, Crystal p50/p95 were 23.5%/28.6%
below ClickHouse with one worker and 26.3%/21.6% below with four. These
latency and allocation results cover this MRK4 selection. Refresh them
after changing the cursor or lane ownership, the collector, the checks,
the fixture, or the timer boundaries.

### Direct Compact Array(Nullable(UInt64)) marks

The ordinary MRK4 typed scanner builds `Array(Nullable(UInt64))` rows
directly from their normalized size, null, and UInt64 lanes. It borrows the
lanes for decoding and hands the existing typed batch accessor an owned
result. A retained batch keeps its mark's owned rows alive across later
marks. The decoder validates the full physical UInt64 lane, including
slots under NULLs.
The frame checks, recursive codec counters, and aggregate mark allowance
also apply to the direct path. MRK3, projection children, and custom
codec limits continue through the existing recursive reader.

The mixed-column audit compares the charge for each mark against the
recursive path with five selected columns in two column orders. It admits
the exact limit and rejects the affected mark with one byte less, before
delivering any of its rows. The focused spec checks retained rows, MRK3
fallback, the legacy owner and carrier charges, a late invalid null flag,
and a shortened physical UInt64 lane under NULL. The focused Release run
passed five examples with `-Dwithout_mt`. The neighboring reader and
writer suites and the independent budget audits passed 50 examples with
`-Dpreview_mt -Dexecution_context`.

The comparison selects `id, payload` on a single ClickHouse-generated
Compact LZ4 part with plain MRK4 substream marks. The fixture has four
2,048-row granules, 1,024 empty arrays, 14,336 NULL elements, and 25,088
present elements, including `0` and `UInt64::MAX`. Crystal reads a
byte-identical copy of the 11 part files. Both systems emit the same
313,856 ordered RowBinary bytes, also checked against an independent
generator.

Crystal times the public serial typed scan with `batch_rows: 2048` and
buffered RowBinary emission. It measures table admission separately.
ClickHouse 26.12.1.1020 at `450ffd28b5fce949f32b216bcecef6dfa63f4bd8`
reports `elapsed_ns` in `X-ClickHouse-Summary` with HTTP output buffering.
This covers its SQL pipeline and RowBinary emission. Network transfer
and output verification are outside both reported timers. The native
query uses `ORDER BY id`, read-in-order, and `checksum_on_read=1`, with
query, query condition, uncompressed, and deserialization prefix caches
disabled. Both Crystal executables link Boehm 8.2.12 and were built with
Crystal 1.22.3 and `--release --no-debug -Dpreview_mt -Dexecution_context`
on the Apple M2 Max.

Two randomized interleaves (seeds 2711 and 9217) each used 20 warmups
and 200 timed samples per arm. All 1,760 scans matched the oracle byte
for byte. The native logs show 8,192 rows read, four selected marks, and
one thread reading 8,192 rows or four threads reading 2,048 rows each.
`CHECK TABLE` passed before and after each seed and all 11 part file
hashes stayed fixed. The table pools 400 timed samples per arm and uses
nearest-rank latency quantiles.

| Reader | p50 (ms) | p95 (ms) | Median Boehm allocation (MiB) |
| --- | ---: | ---: | ---: |
| Crystal `9a4db7f`, one worker | 17.238 | 19.068 | 35.424 |
| Crystal direct, one worker | 2.295 | 2.676 | 3.087 |
| ClickHouse 26.12.1.1020, one reader | 0.987 | 1.313 | |
| ClickHouse 26.12.1.1020, four readers | 0.879 | 1.235 | |

The direct Crystal scan was 7.51× as fast at p50 and 7.12× at p95,
with 91.3% fewer allocated bytes at the median. Collection counters
inside the timer increased from 1,333 to 1,759 across 400 scans per arm.
Median table admission was 0.573 ms on the base and 0.889 ms on the
candidate. With admission included per trial, pooled Crystal p50/p95
were 17.824/19.811 ms on the base and 3.167/3.591 ms on the candidate.
The direct scan's p50/p95 were 2.32×/2.04× ClickHouse with one reader
and 2.61×/2.17× with four readers. These measurements use the serial
public Crystal path for this array type and one MRK4 fixture.
Refresh them after changes to mark geometry, lane ownership, or the
measurement boundaries.

| Input or output | SHA-256 |
| --- | --- |
| ClickHouse executable | `14c1e4b10131f320c5e6b7412172b204d884a65f871ef52baec587dbbae5dffd` |
| Fixture `data.bin` | `3548e5b8a71ac5d1ccf4ae8a60ea62f98139321d1946a2258a161c9a7229de29` |
| Fixture `data.mrk4` | `0776f031a761d2b140e26a1d5811d021662ebd29d396e8ae0f4e71da9ba96fa0` |
| Ordered RowBinary | `bc646630ec21398917b69a7e8fd3e68661dea924b6533c0b55fe2180c8b2a67c` |

#### Borrowed MRK4 nullable-array lanes

The direct nullable-array reader reuses the admitted frame index and
validates current headers against it. It checks the checksum of each
touched frame. Adjacent size, null, and UInt64 ranges share one decoded
buffer. The normalizer borrows read-only slices from that buffer and the
typed decoder still produces owned rows. The focused specs check borrowing
all three lanes without rebuilding the frame index and rejecting a
checksum change in a later granule. The combined Release suites passed
50 examples. An independent mixed-column audit matched the baseline's
transport charges after each mark in two column orders, including an
empty child lane. An allowance short by one record blocked the last mark
before it emitted a batch. A header change in an unselected frame after
admission was rejected before the first batch.

The rerun uses the same part and RowBinary digest above with ClickHouse
26.12.1.1024 at `af1ccf09d2500a739f3039c8a54aace320a508b0`. The executable
SHA-256 is `9a15d3e6945d995d5f48afc69f5f49dc3bc1967c80fed67ba3234b98a683b9e3`.
Both Crystal builds use the same Release flags and Boehm 8.2.12 on the
M2 Max. The same seeds, warmup counts, and nearest-rank timing quantiles
yield 400 timed samples per arm. Crystal opens a fresh table per trial to
start with a fresh transport budget. Its scan timer covers the public
serial scan and buffered RowBinary writes. ClickHouse reports buffered
server time including the SQL pipeline and RowBinary. Transfer and
result validation are outside both timers.

| Reader | p50 (ms) | p95 (ms) | Median Boehm allocation (MiB) |
| --- | ---: | ---: | ---: |
| Crystal `e4bc868`, one worker | 1.429 | 1.833 | 2.835 |
| Crystal with borrowed lanes, one worker | 0.973 | 1.490 | 1.615 |
| ClickHouse 26.12.1.1024, one reader | 0.877 | 0.967 | |
| ClickHouse 26.12.1.1024, four readers | 0.742 | 0.836 | |

Pooled Crystal p50/p95 fell 31.9%/18.7% and median allocated bytes fell
43.1%. The p50 reductions by seed were 15.7% and 30.8%, and the p95
reductions were 19.3% and 8.8%. Boehm's collection counter increased by
390 on the baseline and 165 on the candidate across the timed scans.
Table admission p50 was 0.528 ms on the baseline and 0.524 ms on the
candidate. Including admission, p50/p95 were 1.984/2.515 ms and
1.572/2.110 ms, respectively. Crystal's scan p50/p95 were 1.11×/1.54× the
single-reader ClickHouse times and 1.31×/1.78× the four-reader times.

All 1,760 outputs matched the oracle size and SHA-256. The diagnostic
queries confirmed one selected part, four selected marks, and
`checksum_on_read=1`, with one or four threads actually reading rows.
`CHECK TABLE` passed before and after each seed, and all 11 part file
hashes matched the original fixture. These results cover the serial
Crystal path for this type on this part. Repeat the comparison after
changes to frame validation, lane ownership, the collector, or the
measurement boundaries.

#### Retained flat nullable-array batches

The serial `scan_typed` batch exposes `array_nullable_uint64_view_for(column)`
for exact `Array(Nullable(UInt64))` columns on the ordinary Compact MRK4
direct path. The view yields read-only rows over the checked null and value
lanes. Each row exposes its size and iterates `UInt64?` elements in source
order. A UInt32 prefix index gives each row a bounded slice of the lanes
even when a mark spans several callback batches. A retained row or view
keeps its decoded storage alive after the scan returns.

Both legacy accessors, `array_nullable_uint64s_for` and
`array_nullable_numeric_values`, materialize the same mutable row storage on
the first request for a mark. The flat view yields the values decoded from
the part, including after a legacy mutation. The reader validates checksums,
lane extents, null flags, and legacy materialization limits before the mark's
first callback. The focused and adjacent Release suites passed 53 examples.
An independent two-column, two-part test kept a row readable after the part
files were removed and Boehm ran three collections.

ClickHouse 26.12.1.1029 at `9767a1951a1f296054fe705804d24c290b0efc80`
reproduced the same `data.bin`, `data.mrk4`, and ordered RowBinary digests
listed above. Its executable SHA-256 is
`ea3c38b53159b38d864022d53b475ebef4a7ca1b29aaa9218ac27dd4564d5070`.
The comparison uses the same buffered RowBinary timing boundaries as the
borrowed-lane run. Crystal 1.22.3 uses Release with
`-Dpreview_mt -Dexecution_context` and Boehm 8.2.12 on an M2 Max. Each
Crystal arm uses a separate process and opens a fresh table per trial.
The table pools 400 timed samples per arm using nearest-rank quantiles
from seeds 2711 and 9217, with 20 warmups per arm and seed. A build on the
host overlapped the initial run. The table uses the rerun after restarting
the Crystal workers, with no compiler found in 11 in-run samples.

| Reader | p50 (ms) | p95 (ms) | Median Boehm allocation (MiB) |
| --- | ---: | ---: | ---: |
| Crystal `80d7e9b`, legacy accessor, one worker | 1.085 | 1.583 | 1.614 |
| Crystal candidate, legacy accessor, one worker | 1.061 | 1.542 | 1.645 |
| Crystal candidate, flat view, one worker | 0.769 | 1.205 | 0.558 |
| ClickHouse 26.12.1.1029, one reader | 0.859 | 0.986 | |
| ClickHouse 26.12.1.1029, four readers | 0.757 | 0.931 | |

The flat view reduced scan p50/p95 by 29.2%/23.9% from the baseline and
median Boehm allocation by 65.4%. The p50 reductions were 41.3% and
28.7% across the two seeds, and the p95 reductions were 24.8% and 23.7%.
Boehm's collection counter rose by 161, 191, and 119 across 400 timed
scans for the baseline, candidate legacy accessor, and flat view,
respectively. Crystal table admission p50 was 0.464 ms on the baseline
and 0.476 ms on the flat arm. Including admission, pooled p50/p95 were
1.697/2.152 ms and 1.500/1.772 ms, respectively.

The flat scan took 0.90×/1.22× the single-reader ClickHouse p50/p95 and
1.02×/1.29× the four-reader times. ClickHouse time includes SQL and
RowBinary output. Diagnostics confirmed four selected marks and one or
four threads reading rows at `checksum_on_read=1`. All 2,200 outputs in
the rerun matched the 313,856-byte oracle. `CHECK TABLE` passed before and
after the rerun, and all 11 part file hashes matched in both locations.
These timings cover this serial Crystal scan on one Compact part. Refresh
the comparison when mark geometry, lane ownership, worker counts, or the
timing boundaries change.

#### Shared mapping for the Compact nullable-array pair

The ordinary serial MRK4 selection of one `UInt64` and one
`Array(Nullable(UInt64))` shares its admitted physical frame index and
one read-only `data.bin` mapping per scan. The first selected mark acquires
the mapping, and the scan closes it on exit. Each read validates the
mapped file's identity, size, modification time, and current frame
geometry, then checks the checksums of the frames it touches. The
decoded UInt64 values and retained nullable rows own their buffers.

On the four-mark spec part in either column order, physical admissions
fell from two to one, data mappings during the scan from eight to one,
and fresh frame index builds from four to zero. The reader validates
geometry eight times. An empty mark selection opens zero data mappings.
The focused Release spec passed 12 examples, and the adjacent suite
passed 64. The sparse scan rejects a changed checksum in a selected
frame, a changed header in an unselected frame, and a same-size,
same-mtime replacement before the affected callback. The focused
spec also covers callback failure cleanup and the MRK3 recursive
reader. An independent Release audit matched the baseline's values,
batch coordinates, and transport charges per emitted mark for full,
sparse, and windowed scans. A retained flat row survived source removal
and three Boehm collections.

The comparison uses the same 8,192-row native part, four 2,048-row
marks, and ClickHouse 26.12.1.1029 build and digests as the flat-view
run above. Both Crystal builds use the flat accessor and reuse a
buffered RowBinary destination. Crystal 1.22.3 Release runs with Boehm
8.2.12 on the M2 Max. Each trial opens a fresh Crystal table. The scan
timer includes RowBinary serialization. ClickHouse server time includes
the SQL pipeline and buffered RowBinary output. Both timers exclude
transfer and output verification.

Each seed, 2711 and 9217, interleaves 20 warmups and 200 timed trials per
reader in randomized order. The table pools 400 timed samples per reader
using nearest-rank quantiles. All 1,760 outputs matched the 313,856-byte
RowBinary oracle. `CHECK TABLE` passed and all 11 part file hashes agreed
in both locations before and after each seed. Diagnostic queries
confirmed one selected part, four marks, and one or four threads actually
reading rows with `checksum_on_read=1`.

| Reader | Scan p50 (ms) | Scan p95 (ms) | Median Boehm allocation (MiB) |
| --- | ---: | ---: | ---: |
| Crystal `f3386e5`, one worker | 0.875 | 1.339 | 0.559 |
| Crystal shared mapping, one worker | 0.757 | 1.148 | 0.555 |
| ClickHouse 26.12.1.1029, one reader | 0.914 | 1.273 | |
| ClickHouse 26.12.1.1029, four readers | 0.784 | 1.140 | |

Crystal scan p50/p95 fell by 13.5%/14.3%. The p50 reductions were
15.3% and 13.1%, and the p95 reductions were 16.1% and 14.1% across
the two seeds. Median scan allocation fell from 585,888 to 582,208
bytes. Boehm's collection counter rose by 122 and 107 across 400 timed
scans. Admission p50 fell from 0.540 to 0.406 ms. Including admission,
pooled p50/p95 fell from 1.620/1.968 ms to 1.323/1.642 ms.

Crystal scan p50/p95 were 0.83×/0.90× the one-reader ClickHouse
times and 0.97×/1.01× the four-reader times. The timings cover the
serial Crystal pair on one Compact part. Refresh them after a change
to the mark geometry, frame validation, mapping lifetime, or timing
boundaries.

#### Indexed traversal for Compact range reads

The range reader walks frame descriptors twice, once to charge decode
work and once to authenticate and decode. For a single nonempty interval,
it computes both frame bounds once from the index and uses those bounds
in both walks. An empty selection has no frames in either walk. Multiple
nonempty intervals use the existing ordered traversal.

Header validation still covers every frame in the current data image,
and every touched payload still passes its checksum before decoding.
Range results continue to own their bytes. An independent Release
comparison matched data bytes, errors, frame fingerprints, and transport
charges across 628 range cases. These included empty, partial, crossing,
overlapping, and duplicate ranges, exhausted budgets, corrupted headers
and payloads, and native ZSTD and Delta+ZSTD frames.

The focused transport and Compact regression run passed 139 Release
examples. On the native `UInt64` and `Array(Nullable(UInt64))` fixtures,
each selected mark has one key frame and one coalesced array frame.
From the frame and mark grids, the two range walks visit 16 descriptors
instead of 128 on the four-mark part, and 128 instead of 8,192 on the
32-mark part. These counts exclude the bounds searches and the full
header validation pass per range.

The warm comparison uses two native Compact MRK4 parts with the same
schema and 2,048 rows per mark. The first has 8,192 rows and reproduces
the four-mark data, mark, and RowBinary digests above. The second has
65,536 rows, `data.bin` SHA-256
`8845aa6e2fdff78b2be766578df068c6d10e4fd636ff3ea768d747a8cb1fb6df`,
`data.mrk4` SHA-256
`8d228a31c9791d5e7bb74a59baf8d06c836d2236aa79bb04fe19c8fc9a67d6c1`,
and a 2,510,848-byte RowBinary oracle with SHA-256
`b3d8ee1d5d560061f8b2c5b92dec1814b9225a3e9c7900adb6478688fbc3b619`.
The ClickHouse binary reports 26.12.1.1059 testing at
`dc122ff23688ebaaeda32ad351c85429612848bb`, arm64 executable SHA-256
`4c6b72bd4cb5c4592f1be4a815674fff42646d4240f26a843b6dfd439ba0fade`.
Diagnostics confirmed one part, each fixture's full mark range, and one
or four threads actually reading rows with `checksum_on_read=1`.

Both Crystal builds use serial `CompactPartTable#scan_typed` with the
flat nullable-array accessor, a reusable RowBinary buffer, and Crystal
1.22.3 `--release --no-debug -Dpreview_mt -Dexecution_context` with Boehm
8.2.12 on an M2 Max. Each trial admits a fresh table separately. Crystal
times scan plus RowBinary writes. ClickHouse `elapsed_ns` covers its SQL
pipeline and buffered RowBinary for `SELECT id, payload ORDER BY id`.
Transfer and byte verification are outside both timers.

Two randomized seeds (2711 and 9217) ran 20 warmups and 200 timed trials
per fixture and reader. The table pools 400 samples per row using
nearest-rank quantiles. All 3,520 outputs matched the independent
RowBinary bytes. `CHECK TABLE` and all 11 file hashes agreed in the live
and detached parts before and after each seed. Every in-run host
snapshot stayed within the load gate.

| Marks | Reader | p50 (ms) | p95 (ms) | Median Boehm allocation (MiB) |
| ---: | --- | ---: | ---: | ---: |
| 4 | Crystal `5496a27`, one worker | 0.915 | 1.008 | 0.554 |
| 4 | Crystal indexed traversal, one worker | 0.906 | 1.000 | 0.554 |
| 4 | ClickHouse 26.12.1.1059, one reader | 0.986 | 1.207 | |
| 4 | ClickHouse 26.12.1.1059, four readers | 0.906 | 1.169 | |
| 32 | Crystal `5496a27`, one worker | 5.980 | 6.260 | 4.434 |
| 32 | Crystal indexed traversal, one worker | 5.952 | 6.267 | 4.428 |
| 32 | ClickHouse 26.12.1.1059, one reader | 2.845 | 3.182 | |
| 32 | ClickHouse 26.12.1.1059, four readers | 1.860 | 2.232 | |

Pooled Crystal p50 fell by 1.0% on the four-mark part and 0.5% on the
32-mark part. Pooled p95 moved by −0.9% and +0.1%, with opposite
directions across seeds on both parts. Median admission changed from
0.680 to 0.675 ms and from 0.545 to 0.541 ms, respectively. Boehm's
collection counter inside the scan timer rose by 309 and 325 across 400
scans of the small part, and by 1,766 and 1,730 on the larger one.

Crystal p50/p95 were 0.92×/0.83× the single-reader ClickHouse times
and 1.00×/0.86× the four-reader times on the four-mark part. On the
32-mark part those ratios were 2.09×/1.97× and 3.20×/2.81×. The
descriptor bounds reduce range traversal work, with a small change
in total scan time and a substantial remaining gap on the larger part.
Refresh these timings when frame geometry, validation, worker counts,
or the measurement boundaries change.

#### Wordwise null-map validation for Compact nullable arrays

The typed `Array(Nullable(UInt64))` reader first sums the little-endian
row sizes. When the sum fits the supported domain and matches the null
lane length, it validates eight null flags per word and counts the set
bits. A scalar tail validates the remaining bytes. The original
interleaved checks handle overflowing counts and null lane length
mismatches to preserve malformed-input error precedence. The data lane
extent, budgets, frame checksums, and borrowed lane ownership are
preserved.

An independent Release differential check matched the baseline on 1,571
cases, including malformed flags, short and long lanes, count overflow,
budget charges, and owner callbacks. The focused Release regression
suite passed 96 examples.

The comparison with `f16938b` uses the same two native Compact MRK4
fixtures described above. Both `data.bin` and `data.mrk4` reproduce the
previous digests. ClickHouse reports 26.12.1.1072 testing at
`172bf355fe16099e7ed124ba87660bbdeab05b64`, arm64 executable SHA-256
`1f76783dd1e0d5fbd718fabfd2019bc424f9a9293571477dda45d5bff831f13a`.
The reader diagnostics confirmed one selected part, the full mark range,
one or four threads reading rows, and `checksum_on_read=1`.

Both Crystal builds use serial `CompactPartTable#scan_typed` with the
flat nullable-array accessor and a reusable RowBinary buffer. They use
Crystal 1.22.3 with `--release --no-debug -Dpreview_mt -Dexecution_context`
and Boehm 8.2.12 on an M2 Max. Crystal times the public scan and RowBinary
writes, with fresh table admission measured separately. ClickHouse
`elapsed_ns` covers its SQL pipeline and buffered RowBinary for
`SELECT id, payload ORDER BY id`. Transfer and byte verification happen
outside both timers.

Each randomized seed (2711 and 9217) ran 20 warmups and 200 timed trials
per fixture and reader. The four-mark run was repeated after a host
sample detected unrelated compiler activity. The retained sessions
passed the load gate and matched the independent RowBinary bytes on all
3,520 outputs. Both `CHECK TABLE` results and all 11 live and detached
part file hashes agreed before and after the campaign. The table pools
400 timed samples per row using nearest-rank quantiles.

| Marks | Reader | p50 (ms) | p95 (ms) | Median Boehm allocation (bytes) |
| ---: | --- | ---: | ---: | ---: |
| 4 | Crystal `f16938b`, one worker | 0.863 | 0.975 | 582,408 |
| 4 | Crystal wordwise validation, one worker | 0.815 | 0.933 | 580,848 |
| 4 | ClickHouse 26.12.1.1072, one reader | 0.855 | 1.040 | |
| 4 | ClickHouse 26.12.1.1072, four readers | 0.752 | 0.991 | |
| 32 | Crystal `f16938b`, one worker | 5.871 | 6.406 | 4,642,080 |
| 32 | Crystal wordwise validation, one worker | 5.542 | 5.980 | 4,642,176 |
| 32 | ClickHouse 26.12.1.1072, one reader | 3.148 | 3.638 | |
| 32 | ClickHouse 26.12.1.1072, four readers | 1.944 | 2.390 | |

Crystal p50/p95 fell by 5.6%/4.3% on four marks and 5.6%/6.6% on 32
marks. Both quantiles improved in each seed on both fixtures. Median
admission was 0.611/0.581 ms on four marks and 0.567/0.513 ms on 32 marks
for baseline and candidate, respectively. Across 400 timed scans,
Boehm's collection count inside the measured scan window went from
307 to 301 and from 1,756 to 1,780, respectively.

On four marks, Crystal p50/p95 are 0.95×/0.90× the one-reader ClickHouse
times and 1.08×/0.94× the four-reader times. On 32 marks the ratios are
1.76×/1.64× and 2.85×/2.50×. A separate baseline profile of five timed
32-mark samples had median times of 1.73 ms in the batch callbacks with
RowBinary writes and 3.94 ms in the rest of the scan. These measurements
cover the two Compact MRK4 fixtures and the stated timing boundaries.

#### LZ4 input reads after cursor validation

The LZ4 token read uses the loop bound and the nonnegative input cursor.
The two distance bytes and each length extension use their existing input
range checks. Each cursor advance stays within the compressed slice.
Frame checksums precede decode for both exact and padded destinations.

The focused Release suite passed 119 examples. A differential run against
`23cece2` matched decoded bytes, errors, partial writes, and output guard
bytes on 6,375 blocks in exact and padded mode. A protected page at the
input boundary verified all 72 native fixture frames, 720 truncated
prefixes, and 10 edge inputs in both modes.

The warm comparison uses the same native Compact MRK4 parts and RowBinary
oracles above, with one Crystal `scan_typed` worker. Crystal 1.22.3 uses the
same Release flags and Boehm 8.2.12. The timed scan writes RowBinary into a
reused buffer. Fresh reader admission is measured separately. ClickHouse
26.12.1.1076 testing at `897ca5d6079c8e5ff9c19b58f3d21d18ae6b1722`
reports server `elapsed_ns` for the SQL pipeline and buffered RowBinary.
Its arm64 binary SHA-256 is
`b0dff0093173cb8fcf22013a33a82bbc233585c036a94316a2a4fd046ad566c2`.
Diagnostics confirmed one selected part, all four or 32 marks, one or
four actual reader threads, and `checksum_on_read=1`.

Two randomized schedules used seeds 2711 and 9217, with 20 warmups and
200 timed trials per seed, fixture, and reader. The table pools 400 timed
samples per row. All 3,520 outputs matched the independent RowBinary
bytes outside the timers. `CHECK TABLE` and the 11 live and detached
file hashes matched before and after the campaign.

| Marks | Reader | p50 (ms) | p95 (ms) | Median Boehm allocation (bytes) |
| ---: | --- | ---: | ---: | ---: |
| 4 | Crystal `23cece2`, one worker | 0.628 | 0.747 | 586,808 |
| 4 | Crystal guarded LZ4 reads, one worker | 0.623 | 0.754 | 577,952 |
| 4 | ClickHouse 26.12.1.1076, one reader | 0.969 | 1.180 | |
| 4 | ClickHouse 26.12.1.1076, four readers | 0.780 | 0.987 | |
| 32 | Crystal `23cece2`, one worker | 5.656 | 5.892 | 4,638,360 |
| 32 | Crystal guarded LZ4 reads, one worker | 5.572 | 5.822 | 4,642,624 |
| 32 | ClickHouse 26.12.1.1076, one reader | 4.181 | 4.725 | |
| 32 | ClickHouse 26.12.1.1076, four readers | 2.048 | 3.452 | |

On 32 marks, Crystal p50 and p95 fell by 1.5% and 1.2%. Both improved
in each seed and the candidate was faster in 269 of 400 rounds. On four
marks, p50 fell by 0.9% and p95 rose by 0.9%. Crystal's 32-mark p50/p95
are 1.33×/1.23× ClickHouse with one reader and 2.72×/1.69× with four.
Median Crystal admission on 32 marks was 0.897 ms before and 0.873 ms
after. The median collection count within those scans was four for both
builds. These results cover the pinned fixtures and the stated timers.

The separate packed frame-size experiment left the 32-mark scan median
effectively flat and was reverted. The native 32-mark stream had 173
distance-one matches out of 263,034, so the distance-one specialization
was deferred. A short whole-worker sample put more samples in
LZ4 and compressed range allocation than in frame geometry validation.

#### Compact nullable normalization

The recursive normalizer checks eight nullable flags per word and checks
the remaining bytes individually. The check runs on the bounded event
slice before it is appended, with the same error precedence and wire
charges. The normalizer also reuses the sorted role list from physical
plan validation for the rest of that operation.

The focused Release suite passed 112 examples. The nullable regression
checks invalid flags in a word and in the tail before a truncated nested
lane in MRK3 and MRK4. A separate 6,742-case Release comparison matched
`917f926` on lane bytes, offset grids, errors, budget charges, and
workspace observations for copied MRK3 and MRK4 events and authenticated
borrowed MRK4 events.

The two native Compact MRK4 parts reproduce the `data.bin`, `data.mrk4`,
and independent ordered RowBinary digests above. ClickHouse
26.12.1.1087 testing reports revision 54517 and commit
`7ec1ea84b2b74947124dd5ae043f6da3acbc8a4b`. The executed arm64 binary
SHA-256 is `21bff754aa30a62f3b54a995ba7e01896217c99bcb99a6fbc1ba89d6e5a21341`.
Diagnostics confirmed the full selected mark range and one or four
threads reading rows with `checksum_on_read=1`.

Crystal 1.22.3 uses the same Release flags and Boehm 8.2.12 on an M2 Max.
The timer covers serial `CompactPartTable#scan_typed` with 2,048 rows per
batch and buffered RowBinary writes. Each trial admits a fresh reader
and measures admission separately. A forced Boehm collection precedes
the scan timer. ClickHouse `elapsed_ns` covers the SQL pipeline and
buffered RowBinary for `SELECT id, payload ORDER BY id`.
Transfer and output verification are outside both timers.

Each of the two randomized schedules used 20 warmups and 200 timed
trials per fixture and arm. The schedules included a role-list-only arm,
and all 4,400 outputs matched the independent RowBinary oracles.
`CHECK TABLE` passed and the 11 file hashes of each live part agreed
before and after. The table pools 400 timed samples per row.

| Marks | Reader | p50 (ms) | p95 (ms) | Median Boehm allocation (bytes) |
| ---: | --- | ---: | ---: | ---: |
| 4 | Crystal `917f926`, one worker | 0.645 | 0.712 | 577,912 |
| 4 | Crystal optimized normalization, one worker | 0.632 | 0.719 | 583,072 |
| 4 | ClickHouse 26.12.1.1087, one reader | 1.001 | 1.275 | |
| 4 | ClickHouse 26.12.1.1087, four readers | 0.788 | 1.076 | |
| 32 | Crystal `917f926`, one worker | 5.643 | 5.854 | 4,640,088 |
| 32 | Crystal optimized normalization, one worker | 5.431 | 5.700 | 4,626,896 |
| 32 | ClickHouse 26.12.1.1087, one reader | 4.080 | 4.488 | |
| 32 | ClickHouse 26.12.1.1087, four readers | 1.989 | 2.653 | |

On 32 marks, p50 and p95 fell by 3.8% and 2.6%. Both improved in each
seed and the candidate was faster in 326 of 400 rounds. Median bytes
allocated per scan fell by 13,192, with four Boehm collections
per scan at the median for both builds. Crystal's p50/p95 on 32 marks
are 1.33×/1.27× the one-reader ClickHouse times and 2.73×/2.15× the
four-reader times. On four marks, the pooled p50 fell by 2.0%, p95 rose
by 1.1%, and median allocation increased by 5,160 bytes. Median
admission moved from 0.465 to 0.465 ms on four marks and from 0.578
to 0.573 ms on 32 marks.

The separate baseline probe reused one reader and reached the default
64 MiB cumulative decoded transport limit on the 139th scan of the
four-mark part. The fresh-admission comparison measures the scan
after opening and preserves that limit. Refresh these results when the
part shape, worker counts, or timing boundaries change.

#### Compact nullable row iteration

`Row#each` validates the element range once and walks the existing
null and value lanes. UInt64 decoding remains unaligned-safe and the
row retains its mark. Indexed access and manually constructed invalid
rows preserve the original bounds checks and valid-prefix yields.
A 1,472-case Release differential against `bec675d` covered unaligned
borrowed bytes, GC inside the callback, empty rows, invalid offsets,
count overflow, callback errors, and reentrant iteration.
The focused nullable mark and Compact typed Release specs passed all
46 examples.

The same Compact MRK4 parts reproduced the `data.bin`, `data.mrk4`, and
RowBinary digests above on ClickHouse 26.12.1.1113 (official build),
revision 54517, at `69cabc4ad4e7cab38369602eb68e97e370a17e76`. The
executed arm64 binary SHA-256 is
`407382f79e5a2557eaf5c6fc3c07b956b0c259ece0ffe7a45fef0a9d7e56b581`.
Diagnostics confirmed the full mark ranges and one or four actual
readers with `checksum_on_read=1`. `CHECK TABLE` passed, and all 11
file hashes for each live part and its detached copy agreed before
and after the campaign.

Crystal uses the same 1.22.3 Release flags and Boehm 8.2.12 on the M2
Max. Its scan timer covers serial `CompactPartTable#scan_typed` and
ordered RowBinary writes to a reused buffer. Fresh reader admission
and forced GC precede the scan timer. ClickHouse reports server
`elapsed_ns` for the ordered SQL query and buffered RowBinary with
query, condition, uncompressed, and deserialization prefix caches
disabled. Transfer and byte verification are outside both timers.
Host samples before the run showed 57–68% idle CPU.

Seeds 2711 and 9217 each used 20 warmups and 200 timed trials per
fixture and arm, randomly ordered within each round. All 4,400
outputs matched their independent RowBinary bytes, including the
separate reused-role-list arm. The table pools 400 timed samples per
row with nearest-rank quantiles.

| Marks | Reader | p50 (ms) | p95 (ms) | Median Boehm allocation (bytes) |
| ---: | --- | ---: | ---: | ---: |
| 4 | Crystal `bec675d`, one worker | 0.636 | 0.701 | 581,360 |
| 4 | Crystal row iteration, one worker | 0.605 | 0.672 | 580,776 |
| 4 | ClickHouse 26.12.1.1113, one reader | 1.225 | 1.650 | |
| 4 | ClickHouse 26.12.1.1113, four readers | 1.025 | 1.581 | |
| 32 | Crystal `bec675d`, one worker | 5.519 | 5.841 | 4,627,104 |
| 32 | Crystal row iteration, one worker | 5.283 | 5.600 | 4,629,336 |
| 32 | ClickHouse 26.12.1.1113, one reader | 4.479 | 4.946 | |
| 32 | ClickHouse 26.12.1.1113, four readers | 2.346 | 4.316 | |

Crystal p50/p95 fell by 4.9%/4.2% on four marks and 4.3%/4.1% on 32.
Both quantiles improved in both seeds. On 32 marks, the Crystal
times are 1.18×/1.13× the one-reader ClickHouse times and 2.25×/1.30×
the four-reader times. The median collection count was four for both
Crystal builds on 32 marks and zero on four. Median admission moved
from 0.435 to 0.439 ms on four marks and from 0.518 to 0.525 ms on 32.

A separate instrumented run of 140 timed scans per arm put 32-mark
callback p50 at 1.716 ms before and 1.502 ms after. Work outside the
callback had a p50 of 3.655 ms after the change. Reusing the role list
saved a median 17,744 allocated bytes on 32 marks, with p50/p95 at
5.527/5.860 ms in the matched campaign. Retest when the part shape,
worker counts, host load, or timer boundaries change.

For fixture replay, create a fresh table per row count and perform
one ordered `INSERT INTO fixture FORMAT RowBinary`.

```sql
CREATE TABLE fixture (id UInt64, payload Array(Nullable(UInt64)))
ENGINE = MergeTree ORDER BY id
SETTINGS index_granularity = 2048,
         min_rows_for_wide_part = 4294967295,
         min_bytes_for_wide_part = 4294967295,
         default_compression_codec = 'LZ4',
         write_marks_for_substreams_in_compact_parts = 1,
         compress_marks = 0
```

The following generator takes 8192 or 65536 as its only argument and
writes the insert bytes and independent ordered output oracle.

```python
import struct
import sys

out = sys.stdout.buffer
for i in range(int(sys.argv[1])):
    patterns = [
        [], [None], [i], [None, i * 7], [i * 3, None, (i + 1) * 11],
        [None, None, None], [0, (1 << 64) - 1, i],
        [None if j % 3 == 1 else i * 17 + j for j in range(33)],
        [i * 13], [None, (1 << 63) + i], [], [i * 19, i * 23, None, i * 29],
        [None], [i, None, None, i * 31],
        [None if j % 4 == 0 else j for j in range(17)], [i * 37, None],
    ]
    values = patterns[i % 16]
    out.write(struct.pack("<QB", i, len(values)))
    for value in values:
        out.write(b"\x01" if value is None else struct.pack("<BQ", 0, value))
```

#### Compact nullable mark census

The exact ordinary MRK4 reader uses the normalized null lane length as
the element count when the three lanes retain the same authenticated
physical window and the reader uses default codec limits. Normalization
already checks the sum of `root.sizes` against the exact byte lengths of
the null and UInt64 events. The mark reads sizes once to build the row
offsets after the budget and workspace checks. The public materializer
and copied lanes still count sizes before building offsets.

The MRK4 spec counted 16 size decodes before and eight after in mark
materialization on an eight-row fixture. It also covers mixed ownership
and all-empty authenticated lanes. A 1,368-case Release differential
against `a77c112` matched the public materializer's values, charges,
and errors, including malformed input and preflight failure order.
The focused nullable mark and Compact typed Release specs passed all
47 examples.

Both Compact parts reproduced the pinned `data.bin`, `data.mrk4`, and
RowBinary digests on ClickHouse 26.12.1.1123, revision 54517, at
`1265e0944fefbd028113c8e56a41309ec203c02a`. The executed arm64 binary
SHA-256 is `28bf6533d8d2b9394c79ad5eb1d694a67f2e0827d31e3f9a387d04e9bc03c614`.
Separate diagnostics confirmed one and four actual readers and all rows
on both parts. Timed queries use `checksum_on_read=1`. `CHECK TABLE` and
all 11 file hashes for each live part and detached copy passed before
and after both campaigns.

The same serial Crystal scan and ordered ClickHouse SQL/RowBinary
boundaries above apply. Each campaign used two independent seeds, each
with 20 warmups and 200 timed trials per fixture and arm, with random
arm order within every round. All 9,680 outputs matched the independent
RowBinary bytes, including the alternative decoder arms in the first
campaign. Crystal used Boehm 8.2.12 throughout. Each p50/p95 pair pools
400 timed samples.

| Marks | Reader | First p50/p95 (ms) | Repeat p50/p95 (ms) | Repeat median Boehm allocation (bytes) |
| ---: | --- | ---: | ---: | ---: |
| 4 | Crystal `a77c112`, one worker | 0.618/0.896 | 0.615/1.306 | 580,208 |
| 4 | Crystal census, one worker | 0.604/1.037 | 0.604/1.295 | 581,224 |
| 4 | ClickHouse, one reader | 1.135/3.117 | 1.100/4.332 | |
| 4 | ClickHouse, four readers | 0.932/2.869 | 0.882/3.923 | |
| 32 | Crystal `a77c112`, one worker | 5.340/5.608 | 5.356/7.447 | 4,629,032 |
| 32 | Crystal census, one worker | 5.201/5.525 | 5.255/9.129 | 4,625,088 |
| 32 | ClickHouse, one reader | 4.208/4.666 | 4.141/7.807 | |
| 32 | ClickHouse, four readers | 2.126/3.001 | 2.094/6.735 | |

On 32 marks, Crystal p50 fell by 2.6% and 1.9%. The candidate was faster
in 542 of 800 paired rounds across both campaigns. The median Boehm
allocation fell by 2,744 and 3,944 bytes, with four median collections
for both Crystal builds. Median reader admission was 0.539/0.541 ms
before/after in the first campaign and 0.566/0.569 ms in the repeat.
On four marks p50 fell by 2.4% and 1.7%, with zero median collections.
P95 was variable. In one repeat seed, all four 32-mark arms had at
least 19 samples above 7 ms, while the other seed had at most one
per arm. The 32-mark Crystal/ClickHouse p50 ratios were 1.24–1.27×
against one reader and 2.45–2.51× against four.

A separate 140-sample-per-arm profile on 32 marks showed preparation
p50 falling from 0.174 to 0.055 ms. The row-offset build measured
0.140/0.139 ms before/after. The candidate spent 3.555 ms outside the
callback, including 1.554 ms decoding 64 frames and 0.184 ms verifying
their checksums. All 640 outputs across both fixture sizes matched.

In the first campaign, removing the decoded allocation's zero fill
gave 5.350/5.643 ms on 32 marks. Replacing the normalizer's bytewise
size load with an unaligned word load on top of the census change
gave 5.208/5.494 ms, with the winning variant switching between
seeds. These probes use the same fixture and scope as the table.

#### Compact cumulative row boundaries

The Compact mark index builds a cumulative row boundary for every mark,
including the terminal boundary, while validating the adaptive row counts.
It replaces the separate count array and retains one additional UInt64 per
part. The writer's readback preflight includes that word. Physical windows,
parent-granule checks, and sparse capture can look up their starting row
directly. A scan of `M` separate one-mark windows previously visited
`M * (M - 1)` earlier mark counts to compute the two starting offsets per
window. The focused physical-context spec checks a short final mark, an empty
terminal window, and late parent validation and sparse capture.

The fixed-row comparison kept the nullable RowBinary generator above and
used four native Compact MRK4 LZ4 parts, each with 8,192 identical rows.
`index_granularity` was 2,048, 256, 64, or 32 rows, with
`index_granularity_bytes=10485760`, `min_compress_block_size=0`, and
`max_compress_block_size=4096`. The baseline was `7cea6cb`. Crystal
1.22.3 Release used one worker with Boehm enabled.
The timer includes the typed scan and ordered RowBinary output. Reader
admission is measured separately. ClickHouse 26.11.1.2919 server time
includes ordered SQL execution and RowBinary serialization with
`checksum_on_read=1`. Diagnostics found one and four threads with
positive `read_rows` on the four parts.

| Marks | Crystal before scan p50/p95 (ms) | Crystal row boundaries scan p50/p95 (ms) | Crystal row boundaries with admission p50/p95 (ms) | ClickHouse 1 reader p50/p95 (ms) | ClickHouse 4 readers p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 0.912/1.030 | 0.925/1.042 | 1.723/2.051 | 2.307/3.218 | 2.108/2.702 |
| 32 | 1.486/1.678 | 1.476/1.646 | 2.293/2.648 | 2.447/3.024 | 2.126/2.878 |
| 128 | 3.706/4.083 | 3.735/4.138 | 4.677/5.128 | 2.771/3.390 | 2.248/2.868 |
| 256 | 8.138/8.734 | 8.003/8.698 | 9.030/9.709 | 3.180/3.720 | 2.431/3.297 |

Each pair of quantiles uses 96 timed samples across two randomized seeds.
Frame checksums and the complete 313,856-byte RowBinary output
(`bc646630ec21398917b69a7e8fd3e68661dea924b6533c0b55fe2180c8b2a67c`)
were checked on every scan. `CHECK TABLE` and the live and copied part file
hashes passed before and after. On 256 marks, paired median changes were
−69 and −43 µs per seed. Smaller grids had mixed paired directions.

The exact MRK4 UInt64 and nullable-array pair shares a mapping and still
checks every frame header for each selected column at each mark. The
256-mark fixture has 512 frames, yielding 262,144 such validations across
the scan. A separate 3-second stack sample found header validation in 344
of 1,056 samples on the main execution stack, including admission and
serialization. A 4,096-mark fixture with the same rows and 8,192 frames
hit the default header-record budget during the baseline scan. The
sparse retained-mapping regression covers mutations to an unselected
frame with the original modification time restored.

#### Batching Compact frame record charges

Compact workers sharing a transport budget previously locked it for
every checked frame header. A geometry pass whose known record count
fits now reserves those credits once and validates headers outside the
mutex. If validation exits early, it refunds the unvisited suffix.
Near the limit, incremental charging preserves the prefix and error
order of a single pass. Outstanding reservations count toward the same
shared cap. Each header check and selected frame checksum still runs.

A differential against `1e8a3fc` checked 414 combinations of source
mutations, record limits, and synchronized or ordinary budgets. It matched
the exception class and message and all four final counters. The transport
spec also covers concurrent passes competing for the same record cap.

The Release geometry probe shared the 512-frame index from the 256-mark
part above. Four isolated OS threads performed 512 passes in total and
charged 262,144 records in every sample. Across 41 interleaved samples per
arm, p50/p95 fell from 28.892/34.993 to 1.317/2.093 ms. One isolated thread
with a serial budget measured 4.921/6.417 before and 4.398/5.597 ms after.
The timer includes worker release and completion. It covers header
validation and budget accounting, with no payload decode or callback.

At 256 marks, the public one-worker `UInt64` and nullable-array scan
with ordered RowBinary measured 16.482/17.408 ms before and
15.852/16.735 ms after in a Crystal-only interleave. The paired median
changes were −549 and −549 µs across the two seeds. Each arm had 150
samples. Boehm allocation was about 4.45 MB per scan on both builds.
Four-mark results showed no repeatable gain. The part bytes and the
complete output matched throughout.

A separate interleave reran the public scan and the native SQL query
against the same parts. Times below include Crystal reader admission or
ClickHouse server SQL execution through RowBinary output, with checksums
enabled. Each cell uses 96 samples. The four-thread ClickHouse diagnostic
reported three readers with positive `read_rows` on the 256-mark part and
four on the other parts. Tail latencies were wide in this replay, and the
paired median scan change at 256 marks reversed direction between seeds.
Use the separate geometry probe to isolate budget contention.

| Marks | Crystal 1 before p50/p95 (ms) | Crystal 1 batched p50/p95 (ms) | ClickHouse 1 p50/p95 (ms) | ClickHouse max_threads=4 p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 3.231/7.649 | 3.342/6.608 | 6.286/15.892 | 6.495/19.638 |
| 32 | 4.547/9.245 | 4.480/7.855 | 6.788/18.604 | 6.332/26.639 |
| 128 | 8.713/20.388 | 9.128/20.506 | 6.847/16.727 | 6.693/23.409 |
| 256 | 18.744/36.820 | 17.784/36.707 | 8.306/18.451 | 7.247/21.006 |

At that revision the nullable-array pair was a serial public selection.
On a separate 65,536-row native MRK4 part with 32 marks, a scratch adapter opened one
reader per worker and passed batches back to one ordered caller. It
observed four distinct OS thread IDs with `CRYSTAL_WORKERS=1`.
`CompactPartTable#scan_typed` and RowBinary measured 6.817/7.019 ms, and
the four-worker adapter measured 4.164/4.500 ms, or 5.667/6.191 ms with
setup. ClickHouse 26.11.1.2919 measured 10.108/12.386 ms with one reader
and 7.369/15.572 ms with four readers including SQL execution. All 42
samples per arm matched the complete 2,510,848-byte RowBinary output.
On an 8,192-row four-mark part, duplicate worker setup raised total p50
from 1.547 to 1.754 ms. Both Crystal arms used Boehm, with a collection
before each scan. A later interleave on the 32-mark adapter showed no
median win from batching the budget alone. Further scaling depends on
the shared reader plan and mapping, worker-local storage, and a cap on
concurrently live decoded batches.

#### Parallel Compact UInt64 and nullable-array scans

`TypedPartTable#scan_typed_parallel` admits selections of one ordinary
`UInt64` and one `Array(Nullable(UInt64))` in either order across Compact
MRK4 parts on little-endian Unix hosts with execution contexts. The
physical part can contain other columns. All selected parts must admit
the same two-column path.

The caller shares the admitted physical index and one read-only
`data.bin` mapping per part. It checks the mapped frame headers at
admission. Each worker runs in a `Fiber::ExecutionContext::Isolated`
on its own system thread. Workers use private decode storage and check
each touched frame's checksum before consuming it. Callbacks run on the
caller in selected part, mark, and row order. In the initial `1d72916`
implementation, a worker waited for an acknowledgement after every
callback before reusing its UInt64 slab. A copied nullable-array view
keeps its detached mark owner alive.
The caller joins workers before closing the mappings on both normal
and exceptional exits.

Before launching workers, the reader bounds the admitted Compact metadata
plus the largest live mark and workspace estimate for each worker against
the 64 MiB logical materialization allowance. If the estimate does not fit,
the request uses the serial scan before launching workers. This allowance
covers scan-owned decoded state. Callers control the lifetime of data they
retain from callbacks.

The caller checks the combined device, inode, size, mtime, and ctime
stamp before delivering each prefetched batch. Workers check it before
decoding each mark. The part files must stay immutable for the
reader's lifetime. The stamp checks catch ordinary same-mtime writes
and replacements, and the frame checksum checks cover the compressed
bytes each worker reads.

The two 8,192-row fixtures from ClickHouse 26.12.1.1143 have the same
ordered `RowBinary` output (313,856 bytes) and the same 485,888 decoded
bytes. The 4-mark fixture stores those bytes in 8 LZ4 frames (137,690
compressed bytes). The 256-mark fixture uses 512 frames (200,756
compressed bytes). The larger 65,536-row fixture has 32 marks and 64
LZ4 frames. These counts exclude the zero-row terminal mark. The
4-mark and 256-mark comparison therefore measures differences in both
per-mark work and compression layout.

The fixtures are native MergeTree parts with `id UInt64` and
`payload Array(Nullable(UInt64))`, ordered by `id`. The three
`index_granularity` settings are 2048, 2048, and 32. They use LZ4,
`min_compress_block_size=0`, `max_compress_block_size=4096`,
`write_marks_for_substreams_in_compact_parts=1`, `compress_marks=0`,
and `compress_primary_key=0`. Payloads vary across a deterministic
16-row cycle that includes empty arrays, nulls, and unsigned boundary
values. Both engines read the same parts. `CHECK TABLE` and file hashes
verified the parts before and after the campaign, and every measured
response matched the ordered `RowBinary` oracle byte for byte.

The Crystal timer covers `scan_typed_parallel` and its callback writing
`RowBinary` to a reusable in-memory buffer. A separate timer covers
`open_selected_typed` on every iteration. The one-worker public path is
the existing serial reader. The ClickHouse timer is the server-reported
`X-ClickHouse-Summary.elapsed_ns` for
`SELECT id, payload ... ORDER BY id FORMAT RowBinary`. It includes SQL
execution and ordering. A matching C++ `readRows` profile for this column
pair remains to be measured. Query, condition, prefix, and
uncompressed caches were disabled on the server and
`checksum_on_read=1` was explicit. A separate query-log witness confirmed
the 1- and 4-reader runs. The query used `max_threads` 1 or 4,
`optimize_read_in_order=0`, `query_plan_read_in_order=0`,
`merge_tree_min_rows_for_concurrent_read=0`,
`merge_tree_min_bytes_for_concurrent_read=0`, and
`merge_tree_min_read_task_size=1`. The 4 MiB HTTP response buffer fit
the largest `RowBinary` output (2,510,848 bytes).

A separate control on the 32-mark part ran 20 samples per buffer and
worker count. The default-buffer p95 was 39.63 ms at one reader and
39.07 ms at four. With the 4 MiB buffer it was 3.69 ms and 1.86 ms.
Separate query-log probes recorded one external-processing file and two
file-descriptor writes per default-buffer query. The larger buffer removed
these events. This control isolates an HTTP output cost from the reader
comparison.

The Release campaign ran on an Apple M2 Max with Crystal 1.22.3,
LLVM 23.1.5, and Boehm 8.2.12. The Crystal binaries were built with
`--release --no-debug -Dpreview_mt -Dexecution_context`. Each Crystal arm
used a separate persistent process and called `GC.collect` outside the
scan timer before each iteration. Each arm had 20 warmups per fixture.
Seeds 2711 and 9217 each ran 150 rounds per fixture in randomized arm
order. The table reports nearest-rank p50 and p95 across 300 samples per
cell (4,500 timed scans overall). The native revision was 54517. The
candidate source tree SHA-256 was
`65908c81edf4cfcc45d814fca1d56fdb8f8ea160d85df494f878c9e8da0213f5`.

| Data marks / rows | Crystal `cb7bb43` W1 p50/p95, ms | Crystal W1 p50/p95, ms | Crystal W4 p50/p95, ms | CH 26.12 W1 p50/p95, ms | CH 26.12 W4 p50/p95, ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 / 8,192 | 0.707 / 0.772 | 0.692 / 0.746 | 0.555 / 0.616 | 1.144 / 1.428 | 0.924 / 1.193 |
| 32 / 65,536 | 5.995 / 6.376 | 6.072 / 6.339 | 3.685 / 3.899 | 4.397 / 4.903 | 2.218 / 2.685 |
| 256 / 8,192 | 5.106 / 5.451 | 6.154 / 6.809 | 5.158 / 5.900 | 1.984 / 2.290 | 2.652 / 3.036 |

Adding Crystal's admission time to each sample before computing the quantiles
gave W4 p50/p95 of 1.034/1.147, 4.559/4.865, and 6.023/6.909 ms in
fixture order. The four-mark result is sensitive to that timing boundary.
Crystal W1/W4 median allocation during the scan was 565/585, 4521/4090,
and 4349/4299 KiB. The corresponding collection totals across 300
samples were 0/0, 1177/900, and 1166/900. On the 256-mark W1 track,
the baseline and candidate allocated median 4,452,736 and 4,453,104
bytes, and the baseline collected 301 times. With the
same 64 MiB `GC_INITIAL_HEAP_SIZE` in a separate 180-sample control per
binary, neither collected during timed scans. Baseline and candidate
p50/p95 were 4.571/4.917 and 4.559/4.923 ms, respectively. The slowdown
observed with default settings was sensitive to the collector's heap state.

A separate 20-sample-per-route instrumented run verified four distinct
workers and the exact RowBinary output. For public W4 on 256 marks, the
median was 3.323 ms and the median busy-only wait on the shared
`CompressedStreamBudget` mutex was 24 microseconds. The accumulated
wait was below 1% of accumulated scan elapsed time on all three parts.
The median total acknowledgement wait across workers was 5.849 ms on the
256-mark part. That wait overlaps across workers and includes the
caller's ordered traversal and callback. The lock measurements cover the
budget mutex. The Boehm measurements cover allocations and collections.

With the same four-mark part and eight LZ4 frames, reducing
`batch_rows` from 2048 to 32 increased callbacks from 4 to 256. Over 80
samples per configuration, W1 scan p50 rose from 0.681 to 1.074 ms and
W4 from 0.525 to 2.630 ms. W4 median allocation rose from 586 to
1646 KiB. The W4 median also rose from 0.552 to 2.496 ms with a
64 MiB initial Boehm heap and zero collections during timed scans. This
control holds physical reads constant. It measures the combined cost of
batch allocation, source stamp checks, and ordered handoffs.

#### Grouped Compact nullable-array handoffs

The exact two-column Compact MRK4 route assigns small groups of consecutive
marks within each part to isolated workers. Each worker keeps one group
pending. It decodes into a reusable UInt64 slab and retains the nullable
mark owners until the caller acknowledges the group. The caller builds and
delivers the original row-sized batches in order, then acknowledges the last
one. A group's first callback waits for the worker to finish decoding that
group or to report its valid prefix and an error.

Admission tries groups of four, two, or one mark. It selects a width with
work for every active worker that fits the 64 MiB logical allowance. The
estimate includes the shared readers, schedule, caller batch, and each
worker's high-water slab, decoder workspace, and pending mark owners.
The legacy BinaryValue and typed-adapter materialization checks still apply
to each mark. The group estimate sums bounds for retained typed owners and
their possible lazy nested rows.
When even one mark per worker exceeds the allowance, the scan uses the
serial reader.

Decoders authenticate every touched frame. The worker checks the source
stamp before each mark, and the caller checks it before each callback.
A later checksum or decode failure is relayed after the group's valid
prefix as long as the source stamp still matches. Early exit and callback
failure cancel the pending groups and join their workers before the part
mappings are closed. Borrowed key slices expire with their callback.
Copied nullable-array views retain their own detached mark owners.

The paired benchmark uses baseline `1d72916` and the grouped implementation
on an Apple M2 Max with Crystal 1.22.3 and Boehm enabled. Both binaries use
`--release --no-debug -Dpreview_mt -Dexecution_context`, with
`CRYSTAL_WORKERS=1` for the caller scheduler. Both native Compact MRK4
parts contain 8,192 identical rows. One contains four data
marks of 2,048 rows and eight LZ4 frames. The other contains 256 data marks
of 32 rows and 512 LZ4 frames. The four-mark part is also scanned with a
32-row batch size to vary callback frequency while holding frames constant.

The Crystal timer covers `scan_typed_parallel` and ordered RowBinary
serialization into a reused buffer. Reader admission is measured separately.
The paired runs interleave both builds in two randomized orders. Each
worker and part configuration has 300 measured samples per build, with 80
per build for the 32-row control. Every output is checked byte for byte
against the same 313,856-byte RowBinary oracle
(`bc646630ec21398917b69a7e8fd3e68661dea924b6533c0b55fe2180c8b2a67c`).

The ClickHouse 26.11.1.2919 reference uses server elapsed time for
`SELECT id, payload ... ORDER BY id FORMAT RowBinary` on the same parts
with checksum verification enabled. It includes the SQL pipeline and
serialization. Each configuration has 300 measured requests with the same
byte check. Both parts passed `CHECK TABLE` before and after the runs.

| Data marks | Batch rows | Workers | Baseline scan p50/p95 (ms) | Grouped scan p50/p95 (ms) | Grouped open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 4096 | 1 | 0.655 / 0.711 | 0.648 / 0.726 | 1.042 / 1.126 | 1.085 / 1.303 |
| 4 | 4096 | 4 | 0.514 / 0.600 | 0.514 / 0.603 | 0.916 / 1.015 | 0.900 / 1.238 |
| 256 | 4096 | 1 | 5.075 / 6.014 | 5.022 / 6.037 | 5.568 / 6.640 | 1.575 / 1.792 |
| 256 | 4096 | 4 | 3.955 / 4.543 | 3.448 / 4.267 | 4.127 / 4.958 | 1.764 / 2.417 |
| 4 | 32 | 1 | 1.175 / 1.397 | 1.051 / 1.190 | 1.436 / 1.596 | — |
| 4 | 32 | 4 | 2.626 / 2.809 | 1.235 / 1.389 | 1.621 / 1.769 | — |

Before timing, an OS thread probe observed four distinct named Crystal
workers simultaneously in each four-worker configuration for both builds.
It observed zero isolated worker threads in the serial control. ClickHouse
query-thread logs also showed four reading threads on each part in its
four-worker probe. The 32-row control changes Crystal callback frequency.
The ClickHouse query uses its own pipeline block sizes.

On the 256-mark part with four workers, grouped scan p50 and p95 fell
12.8% and 6.1%. The candidate won 248 of 300 pairs. The two seed medians
improved by 191 and 709 microseconds. Including open, its p50 and p95 were
2.34× and 2.05× the ClickHouse server time. Median Boehm allocation rose
from 4,401,696 to 4,560,160 bytes per scan. The four-mark 32-row control
delivered 256 callbacks with four acknowledgements and improved in all 80
pairs. Its median Boehm allocation fell from 1,682,816 to 1,674,768 bytes.
The four-mark full-size batches showed similar timings on both builds.

The focused Release spec covers actual four-worker dispatch, ordered split
batches, retained nullable views, a valid prefix before a later checksum
error within one group, the source stamp guard, and cleanup on cancellation.
It passed 10 examples. The 37 neighboring typed, mapping, and nullable-mark
examples also passed with a 32 MiB stack for the non-Release test binary.
The runner typechecked with `-Dwithout_mt`. The timed tracked source SHA-256
is `c24777bbc533d01c71a01d67467c694ceb5d553c0f9666955002f9056405f37d`.

#### Direct Compact nullable-array callback batches

The ordinary Compact MRK4 selection of one `UInt64` and one
`Array(Nullable(UInt64))` carries both typed views directly in
`WidePartTableBatch`. Reader admission binds their column indexes and
type names once. The serial reader and the grouped workers deliver the
same callback row windows. The key slice borrows the decoder's storage
for the duration of the callback. A copied nullable view retains its
decoded mark, and the two legacy accessors still share that mark's
lazily materialized nested rows.

In `e194dde`, each callback for this pair initialized 59 hash objects in
the generic batch sidecar, including the map that received the key slice.
The emitter also installed the nullable view in its own map. The exact
pair now delivers both columns without allocating those maps.
Every touched frame still passes checksum validation. The grouped reader
checks the source stamp before mark decoding and again before callback
delivery. Parallel admission keeps its conservative callback allowance.

The replay uses baseline `e194dde` and candidate tracked-source SHA-256
`221059ac893dfdf6eed6b3bada8ba57895f679d6eff62ea52ed36a8b728b557d`.
Both runners use the same source, Crystal 1.22.3 Release with
`-Dpreview_mt -Dexecution_context`, and Boehm on an Apple M2 Max.
The caller scheduler uses `CRYSTAL_WORKERS=1`. Each configuration runs
ten pairs of processes in randomized order, with 20 warmups and 30
measured samples per process. Both arms call `GC.collect` before each
trial, outside the timed intervals. Each response matches the same
313,856-byte RowBinary oracle byte for byte. The parts reproduce the four-mark and
256-mark `data.bin` hashes used for the grouped handoff comparison.

Crystal scans use `batch_rows=4096`. Each mark yields one callback, so
the parts compare four large batches with 256 small batches over the
same 8,192 rows. Scan time includes ordered RowBinary output into a
reused memory buffer. Reader admission is timed separately and the
combined percentiles use the sum within each sample.

The ClickHouse 26.11.1.2919 binary has SHA-256
`f997931c73eba6b8af5e2215b0d58655f0c990efe6da551ed359bf3599ea6514`.
The reference uses the server-reported elapsed time for ordered SQL and
RowBinary output. Its warmups and 300 timed
requests per configuration use a 4 MiB HTTP buffer with
`wait_end_of_query=1`, explicit `checksum_on_read=1`, and disabled query,
condition, uncompressed, and deserialization-prefix caches. Query and
thread logging are disabled during timing. Separate diagnostics verify
one and four ClickHouse threads with positive read counts on both parts.
Process sampling confirms four distinct Crystal worker threads on the
256-mark part in both builds. Both parts passed `CHECK TABLE` before
and after measurement, with identical hashes for all 11 files per part.

| Data marks | Workers | Baseline scan p50/p95 (ms) | Direct batch scan p50/p95 (ms) | Direct batch open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 1 | 0.709 / 1.030 | 0.677 / 0.992 | 1.222 / 1.658 | 1.129 / 1.473 |
| 4 | 4 | 0.544 / 0.856 | 0.514 / 0.691 | 1.051 / 1.322 | 0.981 / 1.494 |
| 256 | 1 | 6.666 / 7.460 | 6.166 / 6.583 | 6.774 / 7.255 | 1.784 / 2.174 |
| 256 | 4 | 4.338 / 5.559 | 3.358 / 4.854 | 4.003 / 5.770 | 2.523 / 3.610 |

On the 256-mark part, median Boehm scan allocation fell from 4,456,176
to 3,356,872 bytes at one worker and from 4,559,936 to 3,201,512 bytes
at four workers. Four-worker p50/p95 fell 22.6%/12.7%. The candidate
improved the four-worker scan median in all ten paired blocks. Four
workers reduced the candidate p50 by a factor of 1.84 versus its serial
scan. Its four-worker p50 was 1.33× the ClickHouse SQL time, or 1.59×
including reader admission. The ClickHouse comparison covers its SQL
pipeline. The C++ `readRows` harness has no profile for this column pair.

The focused Release spec passed 11 examples, including ordered two-part
and split-batch delivery, retained views, a valid prefix before a later
checksum failure, source mutation, and worker cleanup. The neighboring
typed and mapping suite passed 76 examples. A separate `-Dwithout_mt`
replay checked a window starting inside a mark with reversed columns,
borrowed key aliases, same-batch installer overlays, and retained views.

#### Fixed-lane Compact nullable-array decoding

The exact typed reader binds the recursive callback roster during
admission, then uses the three authenticated size, null, and value
slices directly for each ordinary MRK4 `Array(Nullable(UInt64))` mark.
It retains the physical window with the mark. The decoder checks lane
lengths and row sizes, counts valid NULL flags in the same validation
pass, and preserves the wire, traversal, and workspace charges. Other
layouts and caller-supplied codec budgets use recursive normalization.

The serial exact-pair path traverses the complete frame index on each
column read. Revalidation reads the two size fields as one little-endian
word after the full-header bounds check. It visits the current headers
outside the selected marks and retains the original frame-record charges
and failure order. A shared writable mapping can change a header before
file timestamps change. In a local differential probe against
`c4503a7`, 9,987 cases matched the status, error, and all four transport
budget counters, including unaligned input, partial record budgets, and
mutations at both ends of the 512-frame index.

Checksummed invalid sizes and NULL flags fail before delivery of their
mark. The scan publishes the preceding valid callbacks in order. Copied
nullable views retain their decoded bytes across later worker handoffs.

The Release parallel spec passed 12 examples with
`-Dpreview_mt -Dexecution_context`.
[Parallel pair spec](../spec/compact_nullable_pair_parallel_scan_spec.cr)

The nullable-mark and compressed-mark transport specs passed 39 examples
with `-Dwithout_mt`.
[Nullable mark spec](../spec/compact_array_nullable_uint64_mark_spec.cr)
[Compressed transport spec](../spec/compressed_mark_transport_w124_root_spec.cr)

The replay compares with `c4503a7` on the same 4- and 256-mark parts.
The [direct-batch comparison above](#direct-compact-nullable-array-callback-batches)
records the ClickHouse 26.11.1.2919 binary pin and the common scan,
admission, and SQL timing boundaries. Both Crystal arms use the same
Crystal 1.22.3 Release runner on an Apple M2 Max with Boehm enabled,
`CRYSTAL_WORKERS=1` for the caller scheduler, and 1 or 4 scan workers.
Each configuration has 300 measured samples per arm, in ten randomized
pairs of process runs. Each process runs 20 warmups. Every sample
matches the ordered 313,856-byte RowBinary oracle for all 8,192 rows.
The candidate production diff SHA-256 is
`9e2f1aa7809c78b6a2d53fd7f676e23a13a73ed16534a561e00877e260b6d60f`.

| Data marks | Workers | Baseline scan p50/p95 (ms) | Fixed-lane scan p50/p95 (ms) | Fixed-lane open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 1 | 0.662 / 0.724 | 0.637 / 0.698 | 1.051 / 1.384 | 0.893 / 0.992 |
| 4 | 4 | 0.500 / 0.548 | 0.486 / 0.535 | 0.846 / 0.930 | 0.714 / 0.840 |
| 256 | 1 | 5.492 / 6.037 | 3.423 / 3.816 | 4.045 / 4.408 | 1.538 / 1.656 |
| 256 | 4 | 2.647 / 3.228 | 1.461 / 1.795 | 1.904 / 2.278 | 1.641 / 2.244 |

The table uses nearest-rank percentiles. The scan includes ordered
RowBinary output to a reused memory buffer. Open and scan are timed
separately, then added per sample for the combined percentiles.
The server time includes SQL execution, ordering, and RowBinary output.
The primary runs disable read-in-order planning. Separate thread-log
probes confirm one and four readers with positive row counts. Both parts
pass `CHECK TABLE` before and after the runs. All 11 files for each part
match their preflight hashes. The C++ `readRows` harness lacks this column
pair.

On 256 marks, the scan p50 improved in all ten paired runs at both
worker counts. Four workers reduce the candidate scan p50 by a factor
of 2.34 versus one. Median Boehm bytes per scan fell from 3,356,704 to
1,635,696 at one worker and from 3,201,744 to 1,478,192 at four. Natural
collections during the 300 timed samples fell from 1,006 to 345 and
from 570 to 164, respectively. The four-mark control also improved
its scan median in all ten paired runs at both worker counts.

On the 256-mark four-worker run, scan p50/p95 fell 44.8%/44.4% from
`c4503a7` and were 11.0%/20.0% below ClickHouse SQL. With reader
admission included, the same p50/p95 were 16.0%/1.5% above ClickHouse.

An additional 300-sample server control per worker count leaves both
read-in-order settings at their enabled defaults. On the 256-mark part,
`EXPLAIN PIPELINE` reports `ReadPoolInOrder` with the `InOrder` algorithm.
The positive-read thread counts are still one and four. ClickHouse
p50/p95 are 1.613/1.732 ms at one reader and 1.081/1.202 ms at four.
Compared with this four-reader plan, the Crystal scan is 35.2%/49.4%
slower at p50/p95. With admission included it is 76.2%/89.6% slower.
The configured read-order plan is material to the comparison.

#### Direct decoding for one compressed interval

For one coalesced physical interval without a fingerprint sink, the
indexed reader uses its single-interval decoder. It reserves the same
transport charges before allocating the detached result and verifies
each touched frame's checksum before decoding it. Complete LZ4 and ZSTD
frames decode into that result.
Partial frames use the reusable decode workspace. A probe of 256 short
intervals removed 224 Boehm allocation bytes per interval. A differential
checked range results, checksum failures, fingerprints, budget counters,
and detached bytes after workspace reuse. The transport and physical-context
specs passed 57 examples. The Release nullable-pair parallel spec passed 12.

The native replay compares with `01289c5`. The candidate source diff
has SHA-256 `5a872b22bd066a00718d74e61cc68e98b72c37e841e5f18779b829194cd2a270`.
Both 8,192-row parts reproduce the four- and 256-mark fixtures above.
Each Crystal sample opens a fresh reader, then times
`scan_typed_parallel` with ordered RowBinary output to a reused memory
buffer. The Release binaries use Boehm and `CRYSTAL_WORKERS=1` for the
calling scheduler. Each run checks all 313,856 output bytes outside the
timer. ClickHouse 26.11.1.2919 reports server elapsed time for the
ordered RowBinary query with checksum verification and default
read-in-order planning. The concurrency thresholds permit 1 or 4
positive readers on both parts, as confirmed by the thread log.

Each arm has 300 samples across ten randomized blocks with 20 warmups
per arm per block. The percentiles use nearest rank. Both parts passed
`CHECK TABLE` before and after the run, with all 11 files per part
matching their preflight hashes. A C++ `readRows` comparison for this
schema remains open.

| Data marks | Workers | Baseline scan p50/p95 (ms) | Direct scan p50/p95 (ms) | Direct open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 1 | 0.457 / 0.751 | 0.539 / 0.737 | 1.015 / 1.216 | 1.654 / 1.991 |
| 4 | 4 | 0.327 / 0.627 | 0.331 / 0.619 | 0.747 / 1.101 | 1.519 / 1.997 |
| 256 | 1 | 3.447 / 3.682 | 3.390 / 3.608 | 3.890 / 4.208 | 2.260 / 3.002 |
| 256 | 4 | 1.697 / 1.970 | 1.687 / 1.917 | 2.171 / 2.414 | 1.742 / 2.552 |

On 256 marks, Boehm scan allocation fell from 1,631,648 to 1,518,128
bytes at one worker and from 1,476,080 to 1,418,736 at four. The block
median improved in eight of ten pairs at one worker and four of ten
at four. Admission p50/p95 was 0.475/0.662 ms at one worker and
0.479/0.535 ms at four. Four workers reduced the candidate scan p50
by a factor of 2.01. Its four-worker p50 including admission was 24.7%
above the server SQL p50 in this run. The server timings are specific
to this campaign and vary from the preceding read-in-order run.

The four-mark, one-worker pooled p50 varied across blocks. A follow-up
without concurrent SQL queries used 20 order-balanced A/B pairs with 20
samples and 10 warmups per arm per pair. Baseline and candidate scan
p50/p95 were 0.441/0.702 and 0.440/0.701 ms, and each arm won ten block
medians. Each output again matched the RowBinary oracle.

A separate four-worker diagnostic on the 256-mark baseline tested
group sizes of 4, 8, 16, and 32. At 16, group handoffs fell from 64 to
16. Across 13 sequential samples per size, scan p50 was 1.537 ms at 4
and 1.612 ms at 16. The first callback arrived later in the instrumented
samples at 16. An order-balanced replay would be needed to establish a
latency gain at a different size.

A focused serial probe tried advancing by the admitted frame end after
matching the live header against the retained descriptor. Seven paired
samples each checked 512 passes over the 512-frame native part and
charged all 262,144 records. The candidate was slower in all seven pairs
and raised p50 from 1.546 to 1.790 ms. The scan keeps its existing
frame-geometry loop.

#### Lower per-mark costs for Compact nullable arrays

The single-interval reader skips the temporary range plan when no frame
fingerprints are requested. The coalesced event path uses the admitted lane
order and forms each checked read-only slice over the decoded extent.
The flat nullable-array carrier allocates its mark mutex on the first call
to the nested `rows` accessor. Four simultaneous readers tested the
publication of one nested owner.

The serial frame guard compares the live header with the admitted frame
endpoints. The mismatch path preserves the original diagnostic order and
record charging. On the 256-mark fixture, the isolated geometry median
fell from 1.103 to 0.917 ms in seven paired runs, each checking and charging
all 262,144 frame records across 512 passes. The scan still verifies the
checksum of every decoded frame.

The native replay compares with `d0d594d` on the same 8,192-row parts
and uses the [same timing boundaries](#direct-compact-nullable-array-callback-batches).
Each worker/part/build combination has 300 measured samples in 12 process
blocks, with 20 warmups per process and balanced arm order. Both Crystal
builds use Crystal 1.22.3 Release and `CRYSTAL_WORKERS=1` for the caller
scheduler on an Apple M2 Max. Boehm collects on its normal schedule across
trials, each of which opens a fresh reader. ClickHouse 26.11.1.2919 uses
`ReadPoolInOrder` with one or four positive readers. Every output matched
the 313,856-byte RowBinary oracle. Both parts passed `CHECK TABLE` and all
22 part-file hashes matched.

| Data marks | Workers | Baseline scan p50/p95 (ms) | Candidate scan p50/p95 (ms) | Candidate open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 1 | 0.856 / 1.010 | 0.868 / 0.979 | 1.442 / 1.750 | 0.987 / 1.260 |
| 4 | 4 | 0.743 / 0.880 | 0.748 / 0.857 | 1.351 / 1.646 | 0.901 / 1.187 |
| 256 | 1 | 4.144 / 4.546 | 3.849 / 4.167 | 4.498 / 4.836 | 1.724 / 1.966 |
| 256 | 4 | 2.005 / 2.410 | 1.904 / 2.354 | 2.507 / 3.000 | 1.176 / 1.423 |

The percentiles use nearest rank. On 256 marks, scan p50 fell 7.1% at one
worker and 5.0% at four, with lower block medians in 12 of 12 and 9 of 12
blocks, respectively. Median Boehm allocation fell from 1,517,360 to
1,313,504 bytes at one worker and from 1,420,416 to 1,256,576 at four.
Four workers delivered 2.02× the candidate serial scan throughput. The
candidate scan p50 is 2.23× and 1.62× the ClickHouse SQL time at one and
four workers. A direct `readRows` measurement for this schema remains open.

A separate 300-sample balanced replay called `GC.collect` before each
trial outside the timer. On 256 marks, scan p50 fell 8.4% at one worker
and 18.5% at four, with lower block medians in all 12 blocks at both
worker counts. On four marks, pooled p50 shifted with the share of timed
scans that triggered a collection. In the main replay with normal GC
cadence, the four-mark p50 differed by at most 1.5%.

The focused Release suite passed 92 examples. The production diff SHA-256
is `918afd409300b094c0027a366b454031844fd595e545f079cee71152a574daad`.

#### Borrowed Compact slot rosters and live frame checks

Compact window assembly walks a read-only view of the admitted slots. It
copies the stream names into the owned shards. The nullable-array lane reader
also walks the window's shard roster through a read-only view. The public
slot and shard accessors still return detached snapshots.

The serial geometry pass compares each live header with the retained frame
coordinates and the current read limits in one predicate. A mismatch enters
the ordered validator. On the 256-mark part, isolated p50/p95 fell from
0.830/0.876 ms to 0.769/0.796 ms across 108 samples per build, with lower
medians in all 12 order-balanced blocks. Each sample checks and charges all
262,144 headers across 512 passes. The replay scans still authenticate every
decoded frame before use.

The native replay compares with `946f30e` on the same 8,192 rows and uses
the [same timing boundaries](#direct-compact-nullable-array-callback-batches).
Both runners use Crystal 1.22.3 Release and `CRYSTAL_WORKERS=1` on an
Apple M2 Max. Each trial opens a fresh reader. Boehm collects on its normal
schedule. Each build, part, and worker count has 300 measured samples in 12
order-balanced process blocks, with 20 warmups per invocation. Each
ClickHouse 26.11.1.2919 cell also has 300 measured samples, using
`ReadPoolInOrder` and the verified number of active reading threads. Every
output matched the 313,856-byte RowBinary oracle. Both parts passed
`CHECK TABLE` before and after replay and all 22 part-file hashes matched.

| Data marks | Workers | Baseline scan p50/p95 (ms) | Candidate scan p50/p95 (ms) | Candidate open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 1 | 0.771 / 0.901 | 0.774 / 0.872 | 1.248 / 1.516 | 0.775 / 0.815 |
| 4 | 4 | 0.705 / 0.817 | 0.697 / 0.807 | 1.173 / 1.468 | 0.679 / 0.777 |
| 256 | 1 | 3.303 / 3.525 | 3.245 / 3.431 | 3.740 / 4.058 | 1.353 / 1.424 |
| 256 | 4 | 1.612 / 1.990 | 1.590 / 1.922 | 2.051 / 2.426 | 0.891 / 0.964 |

On 256 marks, scan p50/p95 fell 1.8%/2.7% on one worker and 1.4%/3.5%
on four. The candidate had lower medians in 9 of 12 and 8 of 12 blocks,
respectively. Median Boehm allocation fell from 1,310,496 to 1,204,880
bytes on one worker and from 1,256,464 to 1,150,168 on four. The serial
candidate triggered two collections in 269 of its 300 scans, up from
229. The four-worker candidate triggered two in 24 scans, down from 56.
The four-mark control moved less than 0.01 ms at p50 in both worker modes.

Four workers gave 2.04× the serial Crystal throughput on 256 marks. Its
scan p50 was 2.40× the ClickHouse SQL time with one worker and 1.78× with
four. Including reader admission, these ratios were 2.76× and 2.30×.
Both timings include ordered RowBinary output. ClickHouse time covers the
SQL pipeline and the direct `readRows` comparison for this schema remains
open.

The focused Release suite passed 53 examples covering header revalidation,
current limits, record charging, and detached public snapshots. The broader
non-Release suite passed 96 examples, including mutation between sparse
callbacks, ordered parallel batches, and checksum failures. The production
diff SHA-256 is
`44c19f6c895217b0d8406f533723e032ca01f40623eaac8ff4efe43cb1849e95`.

#### Direct ownership of Compact nullable-array lanes

For an admitted MRK4 `Array(Nullable(UInt64))` mark with adjacent size, null,
and value ranges, the reader authenticates and decodes one physical extent.
The typed mark keeps three read-only slices into that detached buffer.
This removes the per-mark physical window, its shard and granule rosters,
and the copies of the three stream names. Other bindings use the generic
window. Frame checksums, transport charges, and workspace limits apply to
both paths.

The focused suite passed 58 examples. A copied row retained its values
after a four-worker scan, part removal, and `GC.collect`. Across 916
paired observations, fresh, retained, and indexed reads returned the same
values or errors, with identical transport counters and workspace events.
The Release runners also rejected a deliberately damaged last frame.
The production diff SHA-256 is
`e437aee08cc4dcec0d5ef813a3799046306c9a9587a07195854cf3a4626e012a`.

The replay compares `12baef8` and the candidate on an Apple M2 Max. Both
use Crystal 1.22.3 Release and Boehm on its normal schedule. Each trial
opens a fresh reader. The scan timer covers `scan_typed_parallel` and
ordered RowBinary output into a reused buffer. Admission is measured
separately. The ClickHouse 26.11.1.2919 server timer covers ordered SQL
and RowBinary output with an explicit 4 MiB HTTP buffer. A separate
alternating control on 256 marks found that the default buffer added
about 0.86 ms at p50 (40 measured requests per arm and worker count).

The two native Compact parts contain the same 8,192 rows. Each arm, part,
and worker count has 300 measured samples in 12 order-balanced blocks,
with 20 warmups per invocation. ClickHouse uses `ReadPoolInOrder` with the
verified one or four active readers and `checksum_on_read=1`. All outputs
matched the 313,856-byte RowBinary oracle. Both parts passed `CHECK TABLE`
before and after replay, with unchanged hashes for all 22 part files.
The table reports nearest-rank percentiles.

| Data marks | Workers | Baseline scan p50/p95 (ms) | Candidate scan p50/p95 (ms) | Candidate open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 1 | 0.810 / 0.974 | 0.807 / 0.969 | 1.325 / 1.680 | 0.761 / 1.684 |
| 4 | 4 | 0.759 / 0.917 | 0.742 / 0.865 | 1.291 / 1.645 | 0.799 / 1.003 |
| 256 | 1 | 3.497 / 3.722 | 3.193 / 3.392 | 4.013 / 4.292 | 1.517 / 1.846 |
| 256 | 4 | 1.687 / 2.080 | 1.691 / 2.063 | 2.207 / 2.603 | 0.975 / 1.155 |

On 256 marks, one-worker scan p50/p95 fell 8.7%/8.9%, with lower medians
in all 12 blocks. Four-worker scan p50 changed by 0.004 ms and p95 fell
by 0.017 ms. With admission included, p50 fell 0.6% at one worker and
2.7% at four. Median Boehm allocation during the scan fell from 1,205,048
to 1,062,328 bytes at one worker and from 1,151,328 to 1,006,744 at four.
Two collections occurred in 273 and 25 baseline scans at one and four
workers. Candidate scans triggered at most one collection in both modes.

Four workers gave 1.89× the serial Crystal scan throughput on 256 marks.
The candidate scan p50 was 2.10× and 1.73× the ClickHouse SQL time at one
and four workers. Including reader admission, these ratios were 2.65×
and 2.26×. A storage-only comparison for this schema needs a matched
`readRows` benchmark.

#### Lower allocation in retained Compact range reads

The serial MRK4 `UInt64` and `Array(Nullable(UInt64))` lanes pass a single
logical interval to the retained mapping reader and receive its detached
bytes directly. The reader shares admission and decode with the generic
transport. It still checks the source identity and the live geometry of
every frame for each access, charges the same transport limits, and checks
each decoded frame's checksum.

The shared single-interval decoder creates scratch only when a partial
frame or `MULTIPLE` needs it. Complete LZ4 and ZSTD frames decode directly
into the detached result. On the 256-mark native part, both intervals for
each mark contain only complete LZ4 frames. The serial scan therefore
skips 512 scratch workspace allocations on that part.

The differential against `95a08f7` matched all 840 observations over MRK3
and MRK4, including sparse marks, both column orders, and all four transport
limits. It compared the delivered rows, the exact error, and the charged
file bytes, records, decoded bytes, and result bytes. In 368 observations
a cap was reached after at least one callback. The differential output
SHA-256 is `62ec8e4ee820066c94fc6b1275634b38bd770fce7fee633cfa380b7fb5739461`.
The focused transport spec passed 15 examples covering partial and empty
intervals and error precedence. The broader execution-context suite passed
94 examples with a 32 MiB main stack, including live header mutation between
callbacks, nullable-pair scans, and shared mapping checks.

The replay compares `95a08f7` and the candidate using the same native
parts, Crystal 1.22.3 Release, and ClickHouse 26.11.1.2919 as above. Boehm
remained enabled, with no explicit pretrial collection. Each arm, part,
and worker count has 300 measured samples in 12 order-balanced blocks.
Each invocation had 20 warmups. The machine also ran an unrelated Adamas
workload during the campaign.

Every timed scan produced the same 313,856-byte RowBinary output, with
SHA-256 `bc646630ec21398917b69a7e8fd3e68661dea924b6533c0b55fe2180c8b2a67c`.
Both parts passed `CHECK TABLE` before and after replay, and the hashes
of all 22 files stayed the same. The candidate rejected a deliberately
damaged last LZ4 frame with a checksum error at both worker counts.

| Data marks | Workers | Baseline scan p50/p95 (ms) | Candidate scan p50/p95 (ms) | Candidate open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 1 | 0.827 / 0.957 | 0.839 / 0.962 | 1.344 / 1.678 | 0.814 / 0.963 |
| 4 | 4 | 0.725 / 0.853 | 0.732 / 0.854 | 1.269 / 1.568 | 0.702 / 0.833 |
| 256 | 1 | 3.254 / 3.526 | 3.264 / 3.628 | 4.044 / 4.402 | 1.591 / 1.965 |
| 256 | 4 | 1.802 / 2.498 | 1.812 / 2.140 | 2.361 / 2.719 | 1.060 / 1.202 |

On 256 marks, median allocation fell 8.5% at one worker, from 1,064,352
to 974,256 bytes per scan. Boehm ran twice in 22 baseline scans and 55
candidate scans. The candidate median was 0.3% higher, with lower medians
in 5 of 12 blocks. Its p95 was 2.9% higher. At four workers, median
allocation moved from 1,004,576 to 1,006,336 bytes. The four-worker pooled
p95 fell, with lower p95 in 5 of 12 blocks. The replay establishes an
allocation reduction for the serial path. A repeatable latency improvement
remains unverified.

On 256 marks, the candidate's p50/p95 was 2.05×/1.85× the ClickHouse SQL
time at one worker and 1.71×/1.78× at four. Four workers gave 1.80× the
serial Crystal scan throughput at p50. Both paths include ordered
RowBinary output. The ClickHouse timer includes its SQL pipeline, and a
storage-only `readRows` comparison for this schema remains open. The
production diff SHA-256 is
`4dc53e581c6ffce42143baca1a68f1d4339ecdbf12c244c3b56caec6d3300346`.

#### Combined checks for retained Compact frame headers

The serial Compact range reader checks each live frame header against the
retained index for every range access. The fast path combines exact field
comparisons with XOR and OR. It combines size bounds by testing the sign
of differences that fit in Int64. The file size and UInt32 header fields
also bound the physical endpoint arithmetic. A failed predicate routes
through the existing ordered error checks and record accounting.

On the native 256-mark part, two range accesses per mark visit 262,144
headers per scan. An isolated Release benchmark used those same 512 LZ4
headers and checked the record count on every sample. Across 12 balanced
blocks of 25 samples per arm, the baseline p50/p95 was 0.893/0.927 ms.
The comparison mask with checked arithmetic took 0.755/0.809 ms. The
selected mask with bounded arithmetic took 0.627/0.655 ms and lowered
both percentiles in all 12 blocks.

The differential against `dea6d5b` matched all 47,263 observations,
including mutated headers and retained descriptors, tighter current
limits, and competing corruption and quota errors. It compared exact
error classes and messages and all four transport counters. The output
SHA-256 is `6453a73df6edce90fbd487d2debe7019460c072da41caec6aad3b3442140a990`.
The execution-context suite passed 99 examples, including live header
mutation, compressed mark transport, and ordered typed scans. It used a
32 MiB main stack.
The production diff SHA-256 is
`568537f714280379e2a2bcda58c8f2fdb88f221bf9ccb7d8bea40e9ace8b39e5`.

The full replay interleaves `dea6d5b`, the candidate, and ClickHouse
26.11.1.2919 in 12 balanced blocks of 25 measured samples per arm and cell.
Each arm invocation has 20 warmups. The native parts and timer boundaries
match the previous replay. Crystal 1.22.3 Release runs on an Apple M2 Max
with Boehm on its normal schedule. Both sides produce
8,192 ordered rows. ClickHouse `ReadPoolInOrder` uses the verified one or
four active readers and `checksum_on_read=1`.

| Data marks | Workers | Baseline scan p50/p95 (ms) | Candidate scan p50/p95 (ms) | Candidate open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 1 | 0.807 / 0.914 | 0.802 / 0.911 | 1.221 / 1.524 | 0.762 / 0.818 |
| 4 | 4 | 0.719 / 0.821 | 0.712 / 0.810 | 1.132 / 1.442 | 0.659 / 0.716 |
| 256 | 1 | 2.552 / 2.711 | 2.347 / 2.500 | 3.036 / 3.290 | 1.348 / 1.408 |
| 256 | 4 | 1.371 / 1.670 | 1.367 / 1.687 | 1.819 / 2.217 | 0.866 / 0.919 |

On 256 marks, serial scan p50/p95 fell 8.0%/7.8%, with both percentiles
lower in all 12 blocks. Including reader admission, p50/p95 fell from
3.271/3.506 ms to 3.036/3.290 ms. Median Boehm allocation was 977,200
bytes before and 975,328 after. The four-worker p50/p95 changed by
−0.3%/+1.0%, with lower percentiles in five of 12 blocks. At p50, four
workers give 1.72× the candidate's serial scan throughput. Candidate
scan p50/p95 was 1.74×/1.78× the ClickHouse time with one worker and
1.58×/1.84× with four. The ClickHouse timer includes its SQL pipeline.

All 3,600 timed outputs matched the 313,856-byte RowBinary oracle. The
baseline and candidate rejected a last-frame checksum mutation at both
worker counts. Both parts passed `CHECK TABLE` before and after the replay,
and the hashes of all 22 live and copied part files matched their initial
manifests. The post-run host snapshot showed filesystem indexing and a
one-minute load average of 8.34. The raw timing log SHA-256 is
`960d0d144075d0366015f0b223ba23d6903b30fee99f555cebb421b4a89c1721`.

#### Allocation-free descriptor checks for Compact nullable arrays

For the authenticated MRK4 `Array(Nullable(UInt64))` path, normalization
and mark materialization charge the three descriptor nodes and two child
edges in their original order directly through the shared codec budget.
The normalizer invokes the workspace observer at the same preflight
boundaries without a capturing adapter. The mark's type gate uses the
immutable descriptor tags and children without rendering its name.

Against `9b982bc`, the end-to-end differential matched 10,613 observations
across the physical window and detached lane owners. It compared typed
and legacy values, workspace and output callback traces, error classes
and messages, and codec counters with both fresh and partly used budgets.
The output SHA-256 is
`5bd8fd783cac2a771c811885070bd712351849a3b505d69dc5ff7c9887f8b075`.
The focused Release suite passed 127 examples with execution contexts and
a 32 MiB main stack. The production diff SHA-256 is
`700f1be76694cf1c606557a19cca638522ff51cf3cf9a435636579b695bf5778`.

The same native 8,192-row parts and pinned ClickHouse 26.11.1.2919 were
used in 12 order-balanced blocks of 25 measured samples per arm and cell,
with 20 warmups per arm invocation. Crystal 1.22.3 Release used Boehm on its
normal schedule. The scan timer includes ordered RowBinary serialization,
and the open + scan percentiles sum those durations within each sample.
ClickHouse reports server elapsed time for ordered SQL and RowBinary. A
logging probe confirmed one and four active readers with checksum
verification enabled.

| Data marks | Workers | Baseline scan p50/p95 (ms) | Candidate scan p50/p95 (ms) | Candidate open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 1 | 0.856 / 0.987 | 0.859 / 0.991 | 1.438 / 1.789 | 0.998 / 1.272 |
| 4 | 4 | 0.677 / 0.834 | 0.697 / 0.847 | 1.294 / 1.603 | 0.884 / 1.063 |
| 256 | 1 | 2.587 / 2.786 | 2.541 / 2.880 | 3.331 / 3.625 | 1.723 / 2.037 |
| 256 | 4 | 1.609 / 1.948 | 1.564 / 1.785 | 2.150 / 2.550 | 1.222 / 1.418 |

On 256 marks, the median scan allocation fell from 974,536 to 857,232
bytes with one worker and from 1,006,512 to 891,272 with four. The
one-worker scan p50 fell 1.8% and was lower in 9 of 12 blocks. Its p95
rose 3.4%. The 16 slowest candidate scans each observed two Boehm
collections inside the scan interval. Two collections fell inside 45
candidate scans and four baseline scans. Including reader admission,
one-worker p50/p95 fell from 3.459/3.729 to 3.331/3.625 ms. The four-worker
scan p50/p95 on 256 marks fell 2.8%/8.4%, both lower in 10 of 12 blocks.
At p50, four workers give 1.63× the serial throughput on that part.

The focused follow-up used 12 balanced blocks of 50 samples per arm and
cell with 40 warmups per invocation while unrelated builds ran on the
host. On 256 marks with one worker, scan p50/p95 moved from 2.584/2.902
to 2.488/2.903 ms. Including reader admission, it moved from
3.415/3.763 to 3.276/3.635 ms. On four marks with four workers, scan
p50/p95 moved from 0.700/0.822 to 0.698/0.846 ms. All 2,400 timed
outputs matched the same RowBinary oracle. The follow-up log SHA-256 is
`f3e5fbf0f9048cd6aad170ba7e3aa2a82b98231bf24b8968144d8e36e64fc210`.

All 3,600 timed outputs matched the 313,856-byte RowBinary oracle. Both
Crystal builds rejected a damaged final frame on both parts at both
worker counts. Both parts passed `CHECK TABLE` before and after the
measurements. The live and detached copies matched all 11 original file
hashes per part. The raw timing log SHA-256 is
`5c12afafe41f6a16b948e00e44b33cb8e3f64de7068a235fc65358008a5eeeef`.

#### Precomputed method validation for retained frame descriptors

Each retained descriptor stores the method byte and an unsupported-method
bit in one word. Comparing that word with the current mapped method byte
checks equality and support together. On arm64 macOS, the 40-byte
descriptor fits the word in its alignment padding. The cold validator
reports size, method, and geometry errors in that order and charges each
visited record.

A disposable copy of the 256-mark part on APFS exposed a changed frame
header through a second mapping after two stores to the same shared
mapping page. The device, inode, size, mtime, and ctime were identical
across the second store. A serial nullable-pair scan runs two live geometry
passes per mark through its retained mapping. The parallel reader runs one
at scan image admission, checks the source stamp at the mark and delivery
boundaries, and uses indexed reads. Both paths verify the checksums of
touched payloads before decode.

The Release differential against `ca4e9b0` compared 123,192 observations
including every method byte, mutable descriptors, frame limits, error
messages, and all transport budget counters. The descriptor layout line
and observation output matched SHA-256
`56dc51ff7e46b1908b90f37e0214c1618f67b93ca8c1f41a7ff8cbea2b47f00a`.
The new regression sets a retained descriptor and its live header to the
same unsupported method. A scratch build that only compared method bytes
accepted that pair and failed the regression.
The focused Release suite passed 128 examples with execution contexts
and a 32 MiB main stack. The production diff SHA-256 is
`03c20cca4818a521da3748ae4fdb62b9fa421b4d9b7ff8a98e8b34e6a5c0ecf9`.

On the 256-mark native part, an instrumented serial baseline attributed
0.652 ms at the median to geometry validation and 0.773 ms to checking
the mapped source. Each full scan visited 262,144 frame headers. The
isolated prototype ran 60 samples per arm, each containing one scan's worth
of header visits. LZ4 geometry p50/p95 fell from 571.1/605.7 to
495.5/526.3 µs. A control that replaced only method bytes with ZSTD and
rebuilt the descriptors fell from 563.0/588.2 to 498.0/514.2 µs. The
isolated timer covers header validation, with original LZ4 payload bytes
in the ZSTD control. Removing only the redundant logical monotonicity
test from `ca4e9b0` improved isolated p50 by 1.7% on LZ4 and 1.9% on the
ZSTD-method control across 30 samples per case. The selected change keeps
that comparison and uses the precomputed method word.

The end-to-end Crystal replay reads the key slice with `values_for("id", UInt64)`
and serializes from `array_nullable_uint64_view_for("payload")`. Calling
`array_nullable_uint64s_for` materializes the legacy nested arrays and
changes the measured allocation workload.

The native fixtures each have 8,192 rows and 4 or 256 data marks. The
Apple M2 Max runs Crystal 1.22.3 with `--release --no-debug -Dpreview_mt
-Dexecution_context` and Boehm enabled. Each scan opens a fresh typed
table. The scan timer covers ordered callbacks and
RowBinary serialization into a reused output buffer. Reader admission is
timed separately. ClickHouse 26.11.1.2919 reports server elapsed time for
ordered SQL and RowBinary. A logging probe confirmed one or four active
`ReadPoolInOrder` readers, and the timed queries set `checksum_on_read=1`.
A matched storage-only `readRows` replay for this schema remains open.

Each seed uses 12 blocks per part and worker count. Every three-arm
permutation runs twice per cell. Each arm invocation warms up 20 times
and records 25 samples. Percentiles use nearest rank over the 300 measured
samples per arm and cell. The two seeds use the same Crystal binaries,
server build, and part bytes.

| Seed | Data marks | Workers | Baseline scan p50/p95 (ms) | Method word scan p50/p95 (ms) | Method word open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 724160331 | 4 | 1 | 0.832 / 0.980 | 0.847 / 0.998 | 1.403 / 1.756 | 0.956 / 2.815 |
| 724160331 | 4 | 4 | 0.729 / 5.054 | 0.755 / 4.964 | 1.355 / 5.771 | 0.831 / 2.998 |
| 724160331 | 256 | 1 | 2.555 / 7.434 | 2.526 / 4.761 | 3.342 / 6.471 | 1.680 / 5.258 |
| 724160331 | 256 | 4 | 1.398 / 9.701 | 1.472 / 2.980 | 2.081 / 3.921 | 1.097 / 3.131 |
| 724160332 | 4 | 1 | 0.845 / 0.974 | 0.860 / 1.010 | 1.427 / 1.791 | 0.986 / 1.324 |
| 724160332 | 4 | 4 | 0.709 / 0.827 | 0.688 / 0.842 | 1.271 / 1.578 | 0.852 / 1.078 |
| 724160332 | 256 | 1 | 2.532 / 2.865 | 2.421 / 2.837 | 3.171 / 3.627 | 1.660 / 2.000 |
| 724160332 | 256 | 4 | 1.509 / 1.883 | 1.537 / 1.789 | 2.109 / 2.518 | 1.219 / 1.665 |

For one worker on 256 marks, scan p50 fell 1.2% and 4.4%, with lower
medians in eight of 12 blocks in each run. The corresponding four-worker
p50 rose 5.3% and 1.9%. Its pooled p95 fell, with lower p95 in four and
five of 12 blocks. On four marks, the one-worker p50 rose 1.7% in each
run, and the four-worker median changed direction between runs.
Median Boehm allocation changed by at most 816 bytes per scan. The
first run showed larger variations in collection counts and tails.
The parallel route calls the optimized pass once. The method field also
feeds frame dispatch, where arm64 code generation changes a byte load to
a halfword load in the indexed fixed-width decoder. These measurements
leave the cause of the parallel median increase unresolved.
In the second run on 256 marks, four workers increased Crystal's scan
throughput 1.58× at p50. Its p50/p95 was 1.46×/1.42× the ClickHouse SQL
time at one worker and 1.26×/1.07× at four.

All 7,200 timed outputs matched the 313,856-byte RowBinary oracle
`bc646630ec21398917b69a7e8fd3e68661dea924b6533c0b55fe2180c8b2a67c`.
Both builds rejected a damaged final data frame at both worker counts.
Both parts passed `CHECK TABLE` before and after each run, and all 11
file hashes per part matched in both the live and detached copies. The
two raw timing log SHA-256 digests are
`20b9b3fa43787139cf880c91b5b832b8a7a5f2a2df39b188fbb280db76c049f4`
and `8fcd0b07e8469cca420a73a4ce1031180108a580ddc51fd6d57dafd98bc3822f`.

#### Compact nullable-array bounds experiment

The candidate parallel `UInt64` and `Array(Nullable(UInt64))` scan derives
lane lengths and workspace bounds once per nonempty mark at admission.
The workers reuse scalar bounds from that plan, tied to the selected
reader, its physical context, and its slot indexes. The dispatcher charges
the memory for every plan before allocating any of the per-mark arrays.
An unadmitted plan falls back to the serial scan, including its original
error and the order of any rows emitted before that error. The physical
read still checks the source, verifies each touched frame checksum, and
decodes and validates the nullable lanes before delivery.

The four-worker regression counts four lane-bound calculations for four
marks. On `99330c8` it counted 12. Another test reseals the mark grid
after corrupting the third mark's NULL lane length and checks that the
four-worker call emits the same prefix and error as the serial scan.
The focused execution-context Release spec passed 14 examples. The
broader Compact, parallel scan, writer, and transport run passed 95.

The selection pilot used six order-balanced blocks of 20 measured scans
on 256 marks at each worker count. With four workers, median Boehm scan
allocation fell from 891,152 to 854,576 bytes with the bounds plan. A
separate candidate that skipped the singleton range and result arrays
allocated 858,224 bytes. Its pooled p95 rose from 1.952 to 2.056 ms and
it improved p95 in one of six blocks. The bounds plan's p95 was 1.913 ms
and improved in four blocks. The pilot selected the bounds plan for the
two-seed native comparison.

The native replay compares `99330c8` and the bounds plan on the same
4- and 256-mark MRK4 parts, with 8,192 rows each. Crystal 1.22.3 runs in
Release with execution contexts and Boehm enabled on the Apple M2 Max.
The Crystal timer covers the ordered scan and serialization into a reused
RowBinary buffer. Reader admission is timed separately. ClickHouse
26.11.1.2919 runs the ordered SQL query with `checksum_on_read=1`.
The thread-log witnesses show one or four positive readers with
`ReadPoolInOrder`. The HTTP request waits for query completion and stages
the entire output in memory with `http_wait_end_of_query=1` and
`http_response_buffer_size=4194304`. A separate `QueryFinish` record
confirms the final row count, and each timed response must report all
8,192 rows in its summary. The first attempt was discarded after a
summary emitted during streaming reported only 6,144 rows for a correct
RowBinary body. A storage-only `readRows` comparison for this schema
remains open.

Each seed runs 12 blocks per part and worker count, twice per three-arm
permutation. Each arm runs 20 warmups and 25 samples per block.
The table uses nearest-rank percentiles over 300 samples for each arm and
cell. Open and scan times are added per sample before computing combined
percentiles.

| Seed | Data marks | Workers | Baseline scan p50/p95 (ms) | Bounds scan p50/p95 (ms) | Baseline open + scan p50/p95 (ms) | Bounds open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 724160331 | 4 | 1 | 0.819 / 0.949 | 0.805 / 0.942 | 1.294 / 1.596 | 1.263 / 1.597 | 0.887 / 1.110 |
| 724160331 | 4 | 4 | 0.692 / 0.806 | 0.667 / 0.825 | 1.146 / 1.454 | 1.166 / 1.511 | 0.740 / 0.874 |
| 724160331 | 256 | 1 | 2.573 / 2.871 | 2.581 / 2.953 | 3.278 / 3.600 | 3.250 / 3.602 | 1.516 / 1.804 |
| 724160331 | 256 | 4 | 1.666 / 2.029 | 1.588 / 2.005 | 2.196 / 2.604 | 2.109 / 2.658 | 1.024 / 2.024 |
| 724160332 | 4 | 1 | 0.803 / 0.953 | 0.786 / 0.940 | 1.298 / 1.619 | 1.267 / 1.566 | 0.892 / 1.078 |
| 724160332 | 4 | 4 | 0.680 / 0.809 | 0.653 / 0.808 | 1.167 / 1.471 | 1.180 / 1.489 | 0.786 / 0.995 |
| 724160332 | 256 | 1 | 2.664 / 2.975 | 2.589 / 5.612 | 3.358 / 3.729 | 3.241 / 6.969 | 1.536 / 1.874 |
| 724160332 | 256 | 4 | 1.550 / 1.974 | 1.544 / 1.968 | 2.039 / 2.516 | 2.046 / 2.554 | 0.978 / 1.294 |

On 256 marks and four workers, Boehm allocation fell from 891,520 to
853,744 bytes per scan in the first seed and from 891,232 to 853,536 in
the second. Collection counts over the timed samples fell from 291 to
281 and from 293 to 286. Scan p50 improved 4.7% and 0.4%, with lower
block medians in eight and six of 12 blocks. Scan p95 fell 1.2% and
0.3%, with six of 12 block wins in each seed. Including open, the
four-worker dense-part median fell from 2.196 to 2.109 ms and rose from
2.039 to 2.046 ms. The repeatable gain for the dense part is in allocated
bytes. Scan medians remained 55–58% above the ClickHouse SQL medians.
On four marks, Crystal's scan p50 and p95 were below the SQL times in
both seeds and at both worker counts. The open-plus-scan times exceeded
the SQL times in all four cases.

The second seed's one-worker 5.612 ms p95 contains a single clustered
spike. All 17 samples over 4 ms in that cell came from one candidate
process. The scored distribution includes every observation.
An independent Crystal-only A/B control used 12 order-balanced blocks
and 300 samples per arm and worker count on the 256-mark part. At one
worker, baseline and candidate scan p95 were 3.003 and 3.092 ms. Both
maxima were below 4 ms. The candidate improved scan p95 in one of 12
paired blocks. At four workers, scan p50/p95 were
1.663/2.028 and 1.682/2.034 ms, respectively. Median allocation fell
from 892,016 to 853,504 bytes. The bounds plan stayed experimental
because the allocation savings did not yield repeatable lower latency
on the dense part.

All 7,200 scored observations matched the 313,856-byte RowBinary oracle
`bc646630ec21398917b69a7e8fd3e68661dea924b6533c0b55fe2180c8b2a67c`.
Both parts passed `CHECK TABLE` before and after the score. The live
parts and the detached copies retained all 11 file hashes per part.
Both Crystal builds rejected a modified compressed checksum at both
worker counts on the 256-mark part. The production diff SHA-256 is
`0289e11248371a1847696a0045719e690ed10b8c788b8c9f93dbb1c73017a1f6`.
The scored timing log and the separate A/B control have SHA-256 digests
`e8f9624906a66760e492df461463d5ddf3e7a9adcc7cd3faf89e47c298259d48`
and `9b3b4513b97bfd6506a885a1efb99d02ab98d7ad0eaa71910fd74943c17ec2e6`.

#### Compact nullable-array scaling by mark count

The serial scan at `c032c08` retains one `data.bin` mapping per part.
Each key interval and each nullable-array interval checks the source path
and walks the full retained frame index against the live headers. For `M`
selected marks and `F` frames in the file, this visits `2 * M * F` headers
in the scan. The four-worker route checks all headers once when it opens
the scan image and checks the source stamp before each decoded mark and
emitted batch. The observed APFS same-page mutation in the method-validation
experiment still applies to any proposal to replace a live header pass
with a timestamp check. A drop-in transport replacement also needs to
preserve charged records, error precedence, and the prefix delivered
before failure.

The fixed-row diagnostic used three native Compact MRK4 parts with 8,192
rows and 485,888 uncompressed data bytes each. It used the nullable
RowBinary generator and compression settings in the
[cumulative row boundaries replay](#compact-cumulative-row-boundaries),
with 2,048, 128, or 32 rows per mark. The Crystal probe counts live
header checks inside the scan, after reader admission. Both worker counts
authenticate and decompress each data frame once. On ClickHouse
26.11.1.2919, `SelectedMarks`, `CompressedReadBufferBlocks`, and
`ReadCompressedBytes` matched the physical parts at both worker counts.
The ordered query logs reported 8,192 rows and one or four positive
readers. All results matched the 313,856-byte RowBinary oracle with
SHA-256 `bc646630ec21398917b69a7e8fd3e68661dea924b6533c0b55fe2180c8b2a67c`.

| Data marks | LZ4 frames | Compressed bytes | Serial geometry header visits | Four-worker geometry header visits |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 8 | 137,690 | 64 | 8 |
| 64 | 128 | 153,786 | 16,384 | 128 |
| 256 | 512 | 200,756 | 262,144 | 512 |

The Crystal 1.22.3 Release timer includes the typed scan and ordered
serialization to a reused buffer with Boehm enabled. The ClickHouse
server timer includes the ordered SQL query and RowBinary serialization
with `checksum_on_read=1`. The diagnostic ran separate timing series
with 300 Crystal samples and 75 ClickHouse samples per cell. Each
series varied the order of its cells. The timed Crystal runner disabled
its diagnostic counters.

| Data marks | Readers | Crystal scan p50/p95 (ms) | Crystal admission + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 1 | 0.650/0.766 | 1.207/1.490 | 0.990/1.196 |
| 4 | 4 | 0.535/0.650 | 1.084/1.414 | 0.829/1.091 |
| 64 | 1 | 1.002/1.181 | 1.577/1.945 | 1.146/1.306 |
| 64 | 4 | 0.512/0.791 | 1.288/1.437 | 0.902/1.034 |
| 256 | 1 | 2.682/3.006 | 3.396/3.850 | 1.632/1.815 |
| 256 | 4 | 1.440/1.840 | 2.065/2.595 | 1.066/1.330 |

On 256 marks with one worker, a paired diagnostic on the same Release
binary kept one live geometry pass after reader admission and skipped
the next 511 passes. It kept 512 mapping identity checks and 512 frame
checksums and decodes. Scan p50/p95 fell from 2.747/3.140 to 2.102/2.474
ms across 300 samples per arm, with lower medians in all 12 paired
blocks. The full-validation profile measured 0.632 ms median in
geometry, 0.905 ms in mapping identity checks, and 0.304 ms in LZ4.
Both original scan routes and the diagnostic rejected a corrupted
frame checksum on a disposable copy. The diagnostic omitted the
header record charges of skipped passes and relaxes the offline
reader's mutation checks.

On the same four-mark part, reducing `batch_rows` from 2048 to 32
increased callbacks from four to 256. In the four-worker scan it raised
the number of hot source-stamp checks from eight to 260. The eight LZ4
frames, eight geometry header visits, and four group handoffs stayed
constant. The serial scan retained its eight source checks and 64
geometry header visits at either batch size.

In Release with Boehm enabled, the same-file control raised scan p50/p95
from 0.650/0.766 to 0.675/0.810 ms with one worker and from 0.535/0.650
to 0.954/1.116 ms with four. The four-worker median allocation changed
from 530,064 to 530,568 bytes, with 197 and 200 collections over 300
timed scans. All 12 paired four-worker block medians rose. The control
includes construction, validation, and serialization of the additional
batches. A 30-sample-per-arm profile put the median summed source-stamp
time at 0.034 and 0.450 ms, with callback serialization at 0.112 and
0.113 ms. Source-stamp times include worker and caller work and can
overlap. The additional checks in this control all run on the caller
before delivery.

All three parts passed `CHECK TABLE` before and after the diagnostics.
Their 33 part-file hashes matched. A storage-only ClickHouse `readRows`
timing for this schema is still open.

At ClickHouse `master` commit `64df5691d12c8031af9ef7f2b210eed6aab7791e`,
the Compact reader opens one stream per reader, seeks by mark offsets,
and reuses the decompressed buffer when a mark points within it. With
`checksum_on_read` enabled, it verifies each frame as it reads it. The
ordinary `readRows` path appends multiple granules to the same output
columns up to its row limit. MergeTree mutations publish a replacement
part, and loaded readers retain a shared reference to their part.
Refresh this comparison when either reader's source lifetime, frame
validation, or callback boundary changes.
[Compact stream initialization](https://github.com/ClickHouse/ClickHouse/blob/64df5691d12c8031af9ef7f2b210eed6aab7791e/src/Storages/MergeTree/MergeTreeReaderCompactSingleBuffer.cpp#L142-L158),
[buffer seek](https://github.com/ClickHouse/ClickHouse/blob/64df5691d12c8031af9ef7f2b210eed6aab7791e/src/Compression/CompressedReadBufferFromFile.cpp#L81-L114),
[checksum](https://github.com/ClickHouse/ClickHouse/blob/64df5691d12c8031af9ef7f2b210eed6aab7791e/src/Compression/CompressedReadBufferBase.cpp#L197-L270),
[multi-granule output](https://github.com/ClickHouse/ClickHouse/blob/64df5691d12c8031af9ef7f2b210eed6aab7791e/src/Storages/MergeTree/MergeTreeReaderCompact.cpp#L640-L652),
[part replacement](https://github.com/ClickHouse/ClickHouse/blob/64df5691d12c8031af9ef7f2b210eed6aab7791e/src/Storages/StorageReplicatedMergeTree.cpp#L9235-L9239),
[reader part reference](https://github.com/ClickHouse/ClickHouse/blob/64df5691d12c8031af9ef7f2b210eed6aab7791e/src/Storages/MergeTree/LoadedMergeTreeDataPartInfoForReader.h#L120-L125).

## Reproduce the comparison

Run from the repository root with Python 3, Crystal, and the pinned
ClickHouse binary. Use a disposable directory on the external SSD. The six
server ports starting at 35100 and the Crystal worker port must be free.

```sh
bench_ch=/path/to/clickhouse
bench_work=$(mktemp -d /opt/mldata_ssd/tmp/crystal-click-compare.XXXXXXXX)
bench_reference=09d3d955f0b3cd37d1e114525d4f7e16d7a9e4f5
bench_fixture="$bench_work/native"
bench_manifest="$bench_fixture/fixture-manifest.json"
mkdir -p "$bench_work/tmp" "$bench_work/cache"

git worktree add --detach "$bench_work/reference" "$bench_reference"
cp benchmarks/parallel_scan_http_worker.cr "$bench_work/reference/benchmarks/"
TMPDIR="$bench_work/tmp" CRYSTAL_CACHE_DIR="$bench_work/cache" \
  crystal build --release "$bench_work/reference/benchmarks/parallel_scan_http_worker.cr" \
  -o "$bench_work/reference-worker"
TMPDIR="$bench_work/tmp" CRYSTAL_CACHE_DIR="$bench_work/cache" \
  crystal build --release -Dparallel_scan_bench benchmarks/parallel_scan_http_worker.cr \
  -o "$bench_work/candidate-worker"

python3 -B scripts/parallel_scan_benchmark.py native-start \
  --root "$bench_fixture" --clickhouse-bin "$bench_ch" --wide-port 35100 --compact-port 35103
python3 -B scripts/parallel_scan_benchmark.py prepare \
  --root "$bench_fixture" --wide-port 35100 --compact-port 35103 \
  --rows 131072 --mark-rows 8192
```

Run `native-probe` for both layouts and both thread counts. This checks
actual reads separately from timing.

```sh
for bench_layout in wide compact; do
  for bench_threads in 1 4; do
    python3 -B scripts/parallel_scan_benchmark.py native-probe \
      --manifest "$bench_manifest" --layout "$bench_layout" --threads "$bench_threads"
  done
done
```

Start a Crystal worker for each track. The example runs the four-worker
Compact track. For the one-worker candidate, set `bench_threads=1`. For the
reference pair use `bench_threads=1`, `bench_mode=baseline-serial`, the
`reference-worker` binary, and `bench_revision="$bench_reference"`. Run
all three tracks with each layout. The original track order was Wide
reference, Compact candidate 1, Wide candidate 4, Compact reference,
Wide candidate 1, and Compact candidate 4.

```sh
bench_layout=compact
bench_threads=4
bench_mode=parallel
bench_bin="$bench_work/candidate-worker"
bench_revision=$(git rev-parse HEAD)
bench_part=$(python3 -B -c 'import json, sys
with open(sys.argv[1]) as manifest:
    print(json.load(manifest)["layouts"][sys.argv[2]]["part"]["path"])' \
  "$bench_manifest" "$bench_layout")
TMPDIR="$bench_work/tmp" "$bench_bin" --layout "$bench_layout" --part "$bench_part" \
  --workers "$bench_threads" --port 35900 &
bench_worker=$!
```

After the worker prints `READY`, run the timing track and stop the worker.
The JSON contains the raw paired samples, checks, and summary statistics.
The Compact profile comparison used only the two parallel-mode Compact
tracks, with `--warmups 4 --repeats 21` at revision `4fcf1e1`.
For the direct UInt64 comparison, build `bd0ee29` and the direct-reader
revision with `--release -Dparallel_scan_bench` using their own benchmark
worker source. Run both Compact tracks at each revision with
`--mode parallel --warmups 4 --repeats 21` against the same manifest.
For the slab comparison, use `d46b678` as the reference and build both
revisions with the same flags. Keep one prepared HTTP worker per revision
and rotate the two Crystal requests and the ClickHouse request in each round.
For the shared-mapping comparison, use `2467485` as the reference with the
same flags, HTTP worker source, fixture, and three-way rotation.
Use `c7d1cbd` with `--warmups 4 --repeats 24` for the stock tracks of the
shared scan profile. Stage profiling requires a separate instrumented
worker with elapsed clocks around `verify_frame_checksum!`'s CityHash
call, `LZ4.decode_into`, the reducer loop, the shared map admission, and
the parallel worker boundaries listed above. Fetch stage results outside
the request timer. For the native diagnostic, enable `trace_log` and
`processors_profile_log` on a disposable server. Set
`query_profiler_cpu_time_period_ns=1000000` and
`query_profiler_real_time_period_ns=0` as HTTP parameters. Join the
diagnostic logs by query ID after `SYSTEM FLUSH LOGS`.

For the LZ4 comparison, build `b20028d` and the block-copy revision with
`--release -Dparallel_scan_bench`. Use the Compact fixture and both worker
counts. Start a prepared HTTP worker for each revision and connect both
workers and ClickHouse before the warmups. For each count, run four warmups
per arm and four copies of each three-arm permutation. This run shuffled the
24 measured orders using Python `random.Random(20261115 + workers)`, starting
from `itertools.permutations(("stock", "block_copy", "clickhouse"))`. Call
`/prepare` on the Crystal arm outside each timed request, and use
`settings_sql(workers, 1)` and `checked_request_ns` from the benchmark
script. Preserve all samples when recomputing paired differences.
For the short-match comparison, use `70cba7b` and the short-copy revision
with the same schedule. Substitute `("baseline", "candidate", "clickhouse")`
for the three arm names.
For the fixed-width comparison, use `233783e`, `e0f72f9`, and the revision
with prepared-reader reuse.
Build and prepare each as above. Shuffle two copies of all 24 permutations
of `("clickhouse", "combined", "kernels_only", "stock")` with the same seed.
Run four warmups per arm and verify ordered exports before and after each
worker-count track.

```sh
python3 -B scripts/parallel_scan_benchmark.py bench \
  --manifest "$bench_manifest" --layout "$bench_layout" --crystal-port 35900 \
  --mode "$bench_mode" --threads "$bench_threads" --warmups 2 --repeats 15 \
  --crystal-binary "$bench_bin" --source-revision "$bench_revision" \
  --output "$bench_work/$bench_layout-$bench_mode-$bench_threads.json"
kill "$bench_worker"
wait "$bench_worker" || true
```

After all tracks, stop the two benchmark servers, remove the detached
worktree, and remove the disposable directory after saving any results.

```sh
python3 -B scripts/parallel_scan_benchmark.py native-stop --root "$bench_fixture"
rm "$bench_work/reference/benchmarks/parallel_scan_http_worker.cr"
git worktree remove "$bench_work/reference"
python3 -B -c 'import shutil, sys; shutil.rmtree(sys.argv[1])' "$bench_work"
```

## Regression checks

```sh
crystal spec spec/typed_part_table_parallel_scan_spec.cr \
  spec/offline_catalog_spec.cr spec/lazy_window_reader_spec.cr \
  spec/multicolumn_table_scan_spec.cr \
  spec/compact_mark_file_adapter_w274_integration_spec.cr \
  spec/storage_read_budget_w245_spec.cr
crystal spec -Dwithout_mt spec/typed_part_table_parallel_scan_spec.cr
```

The focused suite passed 89 examples. The `-Dwithout_mt` run passed six
examples and exercised the one-worker scan and execution-context guard.

For the direct reader, run `crystal spec spec/compact_typed_w260_spec.cr`
and repeat with `-Dwithout_mt`. The combined reader, writer, projection,
recursive carrier, and transport regression run passed 120 examples. The
direct Compact suite passed 22 examples with `-Dwithout_mt`.

For the slab, the reader, writer, projection, recursive carrier, and
transport suites passed 165 examples. The Compact typed and parallel scan
suites passed 30 examples with `-Dwithout_mt`. The added guards cover slab
lifetime, capacity accounting, exact-fit fallback, partial frames, and
checksum rejection before a write to the failing frame's destination.

For the shared mapping, `spec/compact_parallel_scan_mapping_spec.cr` passed
three examples. It counts mapping opens, closes, and frame-index builds and
checks cleanup when a worker never reaches a mapped part. The related
parallel, Compact typed, writer, mark adapter, mmap, Dynamic, and offline
transform suites covered 86 passing examples. The offline transform suite
uses a physically resolved `TMPDIR` for its path equality check. The mapping,
parallel, mmap, and W124 transport specs passed 31 examples with
`-Dwithout_mt`.

For the nullable pair, the focused run passed 63 examples across these
execution-context and transport checks and the `-Dwithout_mt` run.

```sh
crystal spec --no-debug --single-module --threads 4 -Dpreview_mt -Dexecution_context \
  spec/compact_nullable_pair_parallel_scan_spec.cr
crystal spec --no-debug --single-module --threads 4 -Dpreview_mt -Dexecution_context \
  spec/compressed_mark_transport_w124_spec.cr \
  spec/compact_physical_context_w259_adversary_spec.cr
crystal spec --no-debug --single-module --threads 4 -Dpreview_mt -Dexecution_context \
  spec/typed_part_table_parallel_scan_spec.cr
crystal spec --no-debug --single-module --threads 4 -Dwithout_mt \
  spec/typed_part_table_parallel_scan_spec.cr
```

## Compact nullable-pair snapshot and grouped batches

The opt-in `TypedPartTable#with_compact_nullable_pair_snapshot` scope prepares
an owned compressed image for each selected ordinary MRK4 Compact part whose
columns form the exact `UInt64` and `Array(Nullable(UInt64))` pair. The caller
opens the table from a quiescent part. Capture reads bounded file bytes into
private storage, verifies the admitted `data.bin` file hash, and checks the
owned frame geometry against the detached mark grid. Each scan uses a fresh
budget derived from the charged preparation, and every touched frame still
passes its checksum before decoding. The snapshot reads its own bytes after
capture. A whole-file hash mismatch rejects the session before its first
callback. The mutable-source scan reads the live file and emits mark-local
callbacks.

The scoped scan may group up to four consecutive marks from one part and
keeps `batch_rows` as a hard limit. The key slice borrows the worker slab for
the callback. An individual typed payload row retains its detached mark owner
and can outlive the callback. The session yields validated rows in part and
mark order, including any completed group prefix before raising a later decode
error. The 64 MiB workspace limit accounts for owned compressed bytes, shared
readers, and worker workspace. Out-of-scope or unbounded preparation fails
before publishing rows.

```crystal
table = CrystalClick::TypedPartTable.open_selected_typed(parts, ["id", "payload"])
table.with_compact_nullable_pair_snapshot do |session|
  session.scan(workers: 4, batch_rows: 4096) do |batch|
    batch.each do |id, payload_row|
      consume(id, payload_row)
    end
  end
end
```

The linked execution-context suite passed 80 examples and the `-Dwithout_mt`
suite passed 45. The snapshot tests count one geometry pass per capture and
exercise cross-mark delivery, source coordinates, retained rows, truncation
after capture, same-size replacement before capture, and the healthy prefix
before a frame checksum failure. They also check callback abort and retry,
fiber ownership, and closure. The threaded command uses a 32 MiB main stack
for the existing Wide regression.

```sh
ulimit -s 32768
crystal spec --no-debug --single-module --threads 4 -Dpreview_mt -Dexecution_context \
  spec/compact_nullable_pair_snapshot_spec.cr \
  spec/compact_nullable_pair_snapshot_integrity_spec.cr \
  spec/compact_nullable_pair_parallel_scan_spec.cr \
  spec/compact_array_nullable_uint64_mark_spec.cr \
  spec/typed_part_table_parallel_scan_spec.cr \
  spec/compact_physical_context_w259_adversary_spec.cr \
  spec/compressed_mark_transport_w124_spec.cr
crystal spec --no-debug --single-module --threads 4 -Dwithout_mt \
  spec/compact_nullable_pair_snapshot_spec.cr \
  spec/compact_nullable_pair_snapshot_integrity_spec.cr \
  spec/compact_array_nullable_uint64_mark_spec.cr \
  spec/typed_part_table_parallel_scan_spec.cr \
  spec/compressed_mark_transport_w124_spec.cr
```

### Native snapshot replay

The two Compact MRK4 parts hold the same 8,192 rows. Their 4 and 256 marks
cover 8 and 512 LZ4 frames and 137,690 and 200,756 compressed bytes.
The [fixed-row diagnostic](#compact-nullable-array-scaling-by-mark-count)
records the workload and the expected work per physical layout.

The baseline is `0854b5c23a2e73cd0eee2c868e3d235dcf3f824a`. Both Crystal
arms use 1.22.3 in Release with execution contexts and Boehm enabled on
the Apple M2 Max. Both time scanning and ordered RowBinary encoding into
a reusable output buffer with `batch_rows: 2048`. The baseline admits a
fresh table outside each scan timer. The snapshot runner measures table
admission, capture, and the first scan once per block. Its timed samples
then reuse the captured image after warmup.

ClickHouse 26.11.1.2919 reports server elapsed time for
`SELECT id, payload FROM ... ORDER BY id FORMAT RowBinary` with
`checksum_on_read=1`. A scored query in each cell and run confirms one
or four positive `ReadPoolInOrder` readers, the physical mark count,
and the frame and compressed byte counts. Both parts passed `CHECK TABLE`
before and after the comparison, and all 22 part-file SHA-256 digests
matched between the server parts and the Crystal copies. A storage-only
`readRows` comparison for this schema remains open. All three arms verify
the full 313,856-byte RowBinary sequence outside the scan timer. Its SHA-256 is
`bc646630ec21398917b69a7e8fd3e68661dea924b6533c0b55fe2180c8b2a67c`.

Seeds `854202691` and `854202692` reorder the three arms across eight
blocks per part and worker count in each run. Per run and cell,
nearest-rank percentiles pool 200 samples per Crystal arm and 80 ClickHouse
samples. The 3,840 timed samples exclude warmups. Crystal allocation and
collection counters cover the timed scan and encoding.

| Seed | Marks | Workers | Live Crystal p50 / p95 (ms) | Snapshot p50 / p95 (ms) | ClickHouse p50 / p95 (ms) |
|---|---:|---:|---:|---:|---:|
| `854202691` | 4 | 1 | 0.636 / 0.776 | 0.580 / 0.660 | 0.908 / 1.056 |
| `854202691` | 4 | 4 | 0.480 / 0.617 | 0.463 / 0.552 | 0.795 / 0.932 |
| `854202691` | 256 | 1 | 2.168 / 2.473 | 0.878 / 1.024 | 1.551 / 1.768 |
| `854202691` | 256 | 4 | 1.286 / 1.545 | 1.058 / 1.373 | 1.003 / 1.202 |
| `854202692` | 4 | 1 | 0.656 / 0.796 | 0.580 / 0.662 | 0.919 / 1.175 |
| `854202692` | 4 | 4 | 0.473 / 0.638 | 0.456 / 0.545 | 0.781 / 0.903 |
| `854202692` | 256 | 1 | 2.161 / 2.458 | 0.886 / 0.991 | 1.506 / 1.956 |
| `854202692` | 256 | 4 | 1.275 / 1.712 | 1.083 / 1.297 | 0.979 / 1.456 |

On 256 marks the snapshot reduces callbacks from 256 to 64 and warmed
Crystal p50 by 59–60% with one worker and 15–18% with four. Median Boehm
bytes fall from 859 to 827 kB with one worker and from 890–892 to
837–838 kB with four. Four-worker collection counts per 200 timed samples
rise from 142–148 to 261–264. The snapshot's four-worker p50 exceeds its
one-worker p50 by 21–22%. These counters leave the contribution of GC
waits and the ordered worker handoff open. Against ClickHouse server
elapsed time on 256 marks, the one-worker snapshot p50 is 41–44% lower,
and the four-worker snapshot p50 is 5–11% higher. The four-worker p95
difference changes sign across seeds.

| Marks | Workers | Capture p50 across seeds (ms) | Snapshot open + capture + first scan p50 (ms) | Live open + scan p50 (ms) |
|---|---:|---:|---:|---:|
| 4 | 1 | 0.060–0.062 | 1.747–1.767 | 1.180–1.200 |
| 4 | 4 | 0.058–0.065 | 1.714–1.751 | 1.013–1.056 |
| 256 | 1 | 0.119–0.127 | 2.173–2.179 | 2.862–2.868 |
| 256 | 4 | 0.122–0.125 | 2.721–2.743 | 1.839–1.840 |

The snapshot totals are medians of the first process-local scan and its
setup in each block. The filesystem cache is warm. The four-mark part
still produces four callbacks at the tested row cap.

On a disposable copy of the 256-mark part, a one-byte change in the last
frame checksum with the outer file hash recomputed passes capture and
fails the frame check during scan. Both worker counts emit the same
8,160-row prefix in 64 callbacks. The final callback emits 96 rows
starting at row 8,064 from the three healthy marks in the last group.
The 312,630-byte prefix matches the full oracle's first 8,160 rows with
SHA-256 `46c605f423d97f763d2c7291a1576a592ed02191bc9bb907fc96623028a25ea1`.

The native oracle binary SHA-256 is
`f997931c73eba6b8af5e2215b0d58655f0c990efe6da551ed359bf3599ea6514`.
The sample stream digests in seed order are
`96dc78cc5c6e1c9b68d4911c3cfa4625721cbe30394dfd5145bacd9e34f1caf3`
and `1a299aed93ad084aaec7d4bc71c52ecd3be11746422dfa24b78740d6e4ddca91`.

### Two-group handoff experiment

A Release comparison against `258521f` tested sending two existing groups
per worker in a single packet and acknowledging it after both sets of
callbacks. Separate key slabs protected the two borrowed slices. The
256-mark scan with four workers reduced publications and acknowledgements
from 64 to 32 while keeping 64 ordered callbacks. The candidate delivered
the healthy prefix before a later frame checksum error and recovered after
a callback raised in the first group.

Seed `2585212026` used 12 order-balanced blocks and 300 timed samples per
arm. The candidate measured 1.007 / 1.116 ms p50/p95, the one-group
baseline 0.972 / 1.193 ms, and ClickHouse server 1.051 / 1.277 ms. The
candidate improved the median in 2 of 12 blocks and p95 in 4 of 12 blocks.
Median Boehm allocation rose from 837,408 to 842,800 bytes per scan. The
median regression keeps the one-group handoff in use.

The input, timer boundaries, checksum and RowBinary checks are the same
as in the native snapshot replay. The alternative production diff SHA-256
is `09db578ea2b69941e9633687476717fbe5438c3c6967d9514f9abe65d8636a26`.
The timed sample stream with warmups and plan has SHA-256
`45d0b8556d01c2e8a8d7026d47ff77995770d17c722365eac4d4c916e4aeb8d7`.

### Worker-local transport accounting experiment

An indexed key read and coalesced nullable-array read acquire the shared
transport budget eleven times per mark. The candidate uses the monotone
mark grid and exact column slots to bound the work over a captured part.
Capture reserves the file and header work first. The remaining whole scan
charges at most 12 additional records per mark and at most the logical
stream size in result bytes. With direct LZ4 or ZSTD, at most four ranges
per mark can each expand into two partial boundary frames. The decoded
work bound is the logical stream size plus eight peak frame sizes per
mark. The corresponding bound on both native replay parts is 3,848,704
decoded bytes before adding prepared charges.

When all three bounds fit, a worker can reuse a private scan image and
budget across its groups in the same part. Each transport reservation and
frame checksum still runs. Other codecs and parts with insufficient
headroom use the synchronized budget. Every private image and its budget
must also fit the same 64 MiB logical workspace admission. The mutable
reader uses the shared budget.

The linked suites passed 83 examples with execution contexts and 48 with
`without_mt`. The guard admitted exactly enough remaining headroom and
rejected one unit less on each of the three checked limits. The isolated
corrupt frame at mark 17 preserved the preceding 34 rows with either
worker count.
Callback offsets, hard batch caps, retained payload rows, and restarting
the same session after a callback exception passed the integrity checks.

The baseline is `258521f`. Both Crystal 1.22.3 Release arms time repeated
ordered scans and RowBinary into a reused buffer with Boehm active on the
Apple M2 Max. Table admission and snapshot capture are recorded separately.
The ClickHouse 26.11.1.2919 server timer and RowBinary oracle are the ones
described in the snapshot replay. Every measured server query reported the
matching marks, frames, compressed bytes, and actual reading threads.
All 1,980 timed results matched the oracle, both parts passed `CHECK TABLE`,
and the part-file hashes stayed stable. All six arm permutations run once
for a 90-sample campaign and twice for the 300-sample campaign. The
percentiles use the nearest rank.

| Seed | Marks | Workers | Samples per arm | Shared budget p50 / p95 (ms) | Private budget build p50 / p95 (ms) | ClickHouse p50 / p95 (ms) |
|---|---:|---:|---:|---:|---:|---:|
| `2585212027` | 256 | 4 | 90 | 0.963 / 1.274 | 0.855 / 1.033 | 1.154 / 1.477 |
| `2585212028` | 256 | 4 | 300 | 1.152 / 1.337 | 1.024 / 1.211 | 1.271 / 1.523 |
| `2585212029` | 256 | 1 | 90 | 0.992 / 1.202 | 0.998 / 1.194 | 1.569 / 1.863 |
| `2585212030` | 4 | 1 | 90 | 0.629 / 0.680 | 0.618 / 0.669 | 0.908 / 1.244 |
| `2585212031` | 4 | 4 | 90 | 0.489 / 0.556 | 0.488 / 0.544 | 0.820 / 0.980 |

The four-worker median improved by 11% in both runs, with 5 of 6 and 12
of 12 block wins. The confirmatory p95 fell 9.4%, with 11 of 12 block
wins. The candidate was 19.4% lower at p50 and 20.5% lower at p95 than
ClickHouse server elapsed time in that run. Median Boehm allocation rose
from 837,760 to 841,312 bytes, and collections increased from 276 to 296
over 300 timed scans. Median capture was 0.139 ms with the shared-budget
build and 0.147 ms with the private-budget build. The control medians
moved by at most 1.8%, with three median block wins out of six in each
cell. Keep worker-local transport accounting for admitted snapshots.
Recheck the bound after changes to the slot profile, reservation sites, or
codec traversal.

The worker-local production diff SHA-256 is
`86ca04e58a19111fcfae2b01ab5ee873529ac5d4ade714db66ec9af76d1c8217`.
The timed sample stream digests with warmups and plan in seed order are
`d5403fa86aaf05a4cf852cf524c85cff0bbe13c43756d34c729750b2da66d160`,
`7611d30f206bb90825ca3da3ffcd61ddbd0e8577f337d5a945720ceaba1ee68f`,
`3e86b391d25c503d545c80a76a4a43e176dbd09b3a5351911cafb4373eb7d22a`,
`70c576419fe98fc6499fbe0960afa0a8013312b1c287e5351f686fca0f3c4609`,
and `9adb0522a9b87e6a3b41bf1de0338031467bbfc366d3475f4ad749b5d0d14058`.

## Packed geometry checks for live Compact nullable scans

The live serial scan still visits 262,144 headers on the 256-mark part.
Each descriptor now stores the compressed size, decoded size, and method
in its existing eight-byte slot. Exact starts and sizes imply both ends.
Each pass still checks the current file boundary and caller limits, and
charges every visited header. Out-of-range values or mismatches use the
ordered validator. The live guard still detects changes with a matching
source stamp, and touched frame checksums still run before decode.

The comparison starts at `f1075dcb` and uses the
[same 8,192 rows and 256 positive marks](#compact-nullable-array-scaling-by-mark-count),
512 LZ4 frames, and 313,856-byte RowBinary. Both Crystal 1.22.3 Release
builds use Boehm and time the public typed scan, ordered callbacks, and
RowBinary into a reused buffer. Reader admission is timed separately for
each sample. The official full ClickHouse 26.12.1.932 build reports
buffered server elapsed time for ordered SQL and RowBinary with
`checksum_on_read=1`. Its SHA-256 is
`c2ea48747fe5161e17e946a70466bf168e5e5b91975f060d58bf2c3543c63314`.
The open + scan column combines both Crystal intervals per sample.

Each seed and worker count runs all six arm orders twice, with 200 timed
samples per Crystal arm and 80 for ClickHouse. Percentiles use nearest rank.

| Seed | Workers | Baseline p50/p95 (ms) | Packed p50/p95 (ms) | Packed open + scan p50/p95 (ms) | ClickHouse p50/p95 (ms) |
|---|---:|---:|---:|---:|---:|
| `854202691` | 1 | 2.481 / 2.789 | 2.363 / 2.620 | 2.998 / 3.380 | 1.629 / 1.883 |
| `854202692` | 1 | 2.587 / 2.787 | 2.388 / 2.663 | 3.043 / 3.394 | 1.672 / 1.953 |
| `854202691` | 4 | 1.463 / 1.728 | 1.400 / 1.662 | 1.923 / 2.291 | 1.750 / 2.332 |
| `854202692` | 4 | 1.369 / 1.625 | 1.305 / 1.594 | 1.805 / 2.165 | 1.654 / 2.369 |
| Pooled | 1 | 2.539 / 2.789 | 2.370 / 2.652 | 3.022 / 3.394 | 1.650 / 1.952 |
| Pooled | 4 | 1.407 / 1.702 | 1.362 / 1.649 | 1.870 / 2.260 | 1.715 / 2.336 |

Pooled p50/p95 fell 6.7%/4.9% with one worker and 3.2%/3.1% with four.
The packed build won 21/24 and 18/24 paired block medians respectively.
Against ClickHouse, the packed build took 43.6%/35.9% longer with one
worker and 20.5%/29.4% less time with four. Median Boehm bytes changed
from 857,192 to 857,152 with one worker and stayed at 893,832 with four.
The isolated 262,144-check probe on the same `data.bin` measured
0.501/0.847 ms before and 0.427/0.966 ms after in 96 samples per arm.
Its median gain applies to geometry alone. Its p95 rose on that run.

All 1,920 timed outputs matched the RowBinary oracle. Native witnesses
before and after timing confirmed 256 marks, 512 frames, 200,756 compressed
bytes, and one or four active reading threads. `CHECK TABLE` passed and
all 11 native and replay file hashes matched. Both builds rejected a
damaged final frame at both worker counts. The Release transport suites
passed 46 examples. The Release baseline differential matched 9,409
output lines covering valid and altered geometry, custom limits, record
charging, and error order (SHA-256
`f7bb48099550bf2482d176465681046c7ac024147212fcc4370bd37fb837687e`).

The source diff SHA-256 is
`04ca0e30b7502421a5c1155289d64ab9b2eca5d86d63c56d1f6e500926f347cd`.
The timing stream SHA-256 values in table order are
`d0a0b14ac78ce7310a5772fa5ce79c107ec858d9e1623b53ecb21ca4cf35e639`,
`d48a52f9682bfe35b485b527674a82d36cd4209fe5425793ee066417a43e7824`,
`c72337ef7efac17aa3d3933c108eda26a674d6798bb2915aee98c6b83db2a02a`,
and `63092ffebcf2f3b181d5dd37b276f3e92cc7f28115c33ef03b5d708efac90e25`.

### Wire-order header comparison experiment

A follow-up at `fe0e2db` compared the first eight header bytes directly
against the retained descriptor and checked the ninth byte separately.
All geometry passes, per-header charges, and touched-frame checksums
remained in place. The first direct comparison sent tight caller limits
through the scalar validator and doubled the isolated geometry median.
The final trial checked tight limits inline when a prefix matched.

The 256-mark part and RowBinary oracle are the same as above. Each Crystal
sample freshly opens the typed reader and then times the public scan and
ordered RowBinary into a reused buffer with Boehm enabled. The ClickHouse
26.12.1.932 arm uses buffered server elapsed time for ordered SQL and
RowBinary with `checksum_on_read=1`, caches disabled for decompressed
blocks and query results, and query and thread logging enabled. The
storage-only `readRows` measurement for this schema remains open. Both
seeds run 12 blocks per worker count, with all six arm orders twice,
20 warmups, and 25 scored samples per arm and block. Percentiles use the
nearest rank. Open and scan are added per sample before computing their
combined percentiles.

| Seed | Workers | Baseline scan p50/p95 (ms) | Wire prefix scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| --- | ---: | ---: | ---: | ---: |
| `20261202` | 1 | 2.557 / 2.829 | 2.456 / 4.727 | 1.568 / 2.014 |
| `724160332` | 1 | 2.613 / 2.985 | 2.493 / 2.883 | 1.598 / 2.047 |
| `20261202` | 4 | 1.653 / 2.039 | 1.634 / 2.112 | 1.055 / 1.338 |
| `724160332` | 4 | 1.634 / 2.088 | 1.649 / 2.095 | 1.061 / 1.397 |
| Pooled | 1 | 2.587 / 2.896 | 2.474 / 2.945 | 1.586 / 2.046 |
| Pooled | 4 | 1.651 / 2.069 | 1.638 / 2.102 | 1.056 / 1.367 |

With one worker, the candidate improved pooled p50 by 4.4% and had
lower medians in 20 of 24 blocks. Pooled p95 rose 1.7%. The first seed's
17 candidate samples over 4 ms came from two blocks. Open plus scan moved
from 3.201/3.631 to 3.079/3.662 ms at one worker and from 2.209/2.662 to
2.251/2.756 ms at four. Median allocation stayed within 384 bytes of
baseline at both worker counts. Collections increased from 613 to 663 at
one worker and from 437 to 487 at four over 600 scans per arm. Candidate
scan p50 took 56% and 55% longer than the respective ClickHouse medians.

The isolated 262,144-header probe went from 0.418/0.444 to 0.344/0.360 ms
on the native file and from 0.421/0.458 to 0.419/0.445 ms with 4 KiB frame
limits. An independent synthetic geometry control kept the same offsets and
compressed sizes and raised decoded sizes beyond the 24-bit prefix. Its
p50/p95 went from 0.421/0.455 to 0.760/0.810 ms, with a slower candidate
median in all 16 paired blocks. This exercises large, admissible frame
headers without decoding the synthetic payload. Keep the packed validator
given the large-frame regression and the full-scan tail measurements.

All 3,600 timed outputs matched the 313,856-byte oracle. All 11 source
files matched across the replay and attached parts. Native checks
confirmed 256 selected marks, 512 LZ4 frames, and the requested positive
reading threads. Both Crystal arms detected the final-frame checksum
error at each worker count. The exact baseline differential matched
53,762 lines covering altered geometry, caller limits, error precedence,
and charges. The 34 Release transport cases and 47 typed scan and snapshot
cases passed.

The trial production diff SHA-256 is
`7ceb634177706e717b69ec24d66833e589a23aae1b291c2f6bfddd8c2622a287`.
The timing streams for the two seeds are
`661a412e6b95d0e6b9b0e88863440213b2a1644b4d09fafede98b6273e715070`
and `ec8a7539cd6acf5693e7dd2c7f2a332b5d8f40d6f2ebf08c339f296253d778be`.

### Repeated nullable-pair snapshot against ClickHouse 26.12

The replay at `8f98be3` used the same 8,192 rows across 256 Compact MRK4
marks and 512 compressed frames. Both Crystal paths ran with Boehm enabled
and `batch_rows: 2048`. They used the same ordered serializer and reused a
313,856-byte RowBinary buffer. The live path emitted 256 callbacks. The
lexical snapshot grouped them into 64 callbacks and owned a detached copy
of the compressed bytes for the lifetime of each block. The open, capture,
and first scan were measured separately from repeated scans. Each live
sample opened a fresh table to stay within the reader's cumulative
transport budget.

ClickHouse 26.12.1.932 reports elapsed time for buffered ordered SQL and
RowBinary with frame checksums enabled and query-result and uncompressed
caches disabled. Each seed and worker count runs six blocks with all six
arm orders. Each arm runs two warmups and six scored scans per block for 72
scores per cell across both seeds. Percentiles use nearest rank.

| Path | Workers | Scan p50 / p95 (ms) | Median Boehm bytes | GC collections across scored scans |
| --- | ---: | ---: | ---: | ---: |
| Crystal live | 1 | 2.654 / 3.045 | 857,072 | 51 |
| Crystal snapshot, repeated | 1 | 1.198 / 1.462 | 827,344 | 85 |
| ClickHouse SQL and RowBinary | 1 | 1.573 / 1.828 | | |
| Crystal live | 4 | 1.643 / 2.029 | 892,560 | 49 |
| Crystal snapshot, repeated | 4 | 1.011 / 1.186 | 839,776 | 115 |
| ClickHouse SQL and RowBinary | 4 | 1.007 / 1.254 | | |

The repeated snapshot uses 23.8%/20.0% less time at one worker and
0.4% more p50 time with 5.5% less p95 time at four. Live scan time is
68.7%/66.5% above ClickHouse at one worker and 63.2%/61.7% above it at
four. The snapshot open and capture medians were 1.025 and 0.162 ms at
one worker and 0.986 and 0.157 ms at four. The combined first-scan
p50/p95, including open and capture in the same sample, was 2.481/2.828 ms
at one and 2.612/3.138 ms at four. Allocation in this table is measured
inside the scan. GC counts also reflect the different object lifetimes
of a fresh live table and a retained snapshot session.

All 432 scored outputs, 144 warmups, and 48 Crystal first scans matched
the RowBinary oracle. `CHECK TABLE` passed. The 192 native query finishes
each reported 8,192 read and result rows, 256 selected marks, 512 compressed
blocks, and 200,756 compressed bytes. The positive-row thread log entries
matched the requested worker count and covered all 8,192 rows per query.
A disposable copy with a flipped payload byte in its last frame used an
updated outer `data.bin` hash. Live and snapshot
rejected the frame checksum at both worker counts. The ordered prefix
guard is also exercised by `spec/compact_nullable_pair_snapshot_integrity_spec.cr`.
The result applies to repeated queries over the admitted compressed bytes.
A direct nested `readRows` comparison remains open.

| Evidence | SHA-256 |
| --- | --- |
| RowBinary oracle | `bc646630ec21398917b69a7e8fd3e68661dea924b6533c0b55fe2180c8b2a67c` |
| Crystal runner | `0cd8135cc32ec52bbcb2a847c1c59b12efc6a78e5a635d9b71ca84b6cefee902` |
| Seed `202612031` timing records | `3dd1192efa29c47a980809869557f1a7e1615aa9ebadb33cc945af2ba04a5f23` |
| Seed `202612032` timing records | `adff5389433b6f1dc3791f3628a1de43f1b6c015047246c52a0a96b7e5b823d7` |
| Native query and thread logs | `005030bcafa83cf0efe77c037e61a8181e4fd0c5e43cdab5b8d51035f2755dbf` |
| Corrupt last-frame control | `d014830e5cd46e14e87740ccda8eb9d8e41f26f8825fbac2ab7102d2860c80d8` |

### Live nullable-pair accounting experiment

At `1a52716`, an accounting prototype replaced the per-mark closures for
transport and output charges with typed calls on a single mark-local owner.
It kept both live geometry passes on the single-worker path, all touched-frame
checksums, and the same budget and delivery rules. A focused differential
matched the exact cap and one byte short, a mark whose peak exceeds final
workspace, and the error order for output charges and malformed null flags.
The focused execution-context suites passed 82 examples per arm. The
candidate also passed 33 single-threaded and generic-path examples.

The controlled replay used the same 8,192-row Compact MRK4 part and the
same 313,856-byte ordered RowBinary as the snapshot comparison. Each Crystal
sample opened a fresh reader, then timed `batch_rows: 2048` scanning and
RowBinary encoding into a reused buffer with Boehm enabled. ClickHouse
26.12.1.932 reported buffered server elapsed time for ordered SQL and
RowBinary. It ran with frame checksums enabled and query result, condition,
uncompressed block, and deserialization prefix caches disabled. The native
plan disabled in-order reading to admit four positive readers. A direct
nested `readRows` comparison remains open.

Each seed used all six run orders twice per worker count, with 20 warmups
and 25 scored runs per arm and block. The table uses nearest-rank percentiles
and 600 pooled scores per arm and worker count.

| Seed | Workers | Baseline scan p50 / p95 (ms) | Prototype scan p50 / p95 (ms) | ClickHouse SQL p50 / p95 (ms) |
| --- | ---: | ---: | ---: | ---: |
| `20261202` | 1 | 2.424 / 2.661 | 2.441 / 2.714 | 1.406 / 1.480 |
| `854202691` | 1 | 2.454 / 2.814 | 2.369 / 2.681 | 1.391 / 1.509 |
| Pooled | 1 | 2.438 / 2.766 | 2.410 / 2.706 | 1.400 / 1.497 |
| `20261202` | 4 | 1.564 / 1.996 | 1.543 / 1.908 | 1.550 / 2.243 |
| `854202691` | 4 | 1.564 / 1.979 | 1.638 / 2.026 | 1.860 / 2.388 |
| Pooled | 4 | 1.564 / 1.988 | 1.574 / 1.991 | 1.588 / 2.330 |

The single-worker median dropped from 855,256 to 832,376 Boehm bytes per
scan, with 613 and 504 collections across the two arms. The prototype had
a lower scan median in 12 of 24 paired blocks and a lower p95 in 11. At four
workers, the median moved from 891,848 to 890,136 bytes, collections moved
from 520 to 516, and the prototype had a lower scan median in 8 of 24 blocks.
Open plus scan, summed per sample, moved from 3.059/3.450 to 3.002/3.320 ms
at one worker and from 2.059/2.508 to 2.061/2.584 ms at four. The sign of the
scan-time effect reverses across seeds at both worker counts. Keep the
existing accounting code given the allocation effect and four-worker tail.

All 3,600 scored outputs and 2,880 warmups matched the RowBinary oracle.
All 11 part files matched the native fixture before and after replay.
`CHECK TABLE` passed. Every native query confirmed 8,192 read rows, 256
selected marks, 512 compressed blocks, 200,756 compressed bytes, and the
requested number of positive reader threads. Both Crystal arms rejected
last-frame corruption at one and four workers.

A separate APFS path-lookup probe returned matching file identity and time
fields for `lstat` and `getattrlist` with `FSOPT_NOFOLLOW` on this part.
Across 20 paired blocks of 4,096 lookups, the medians were 1.425 and 1.492 µs
per call, with the latter faster in two blocks. Keep `lstat` for this check.

| Evidence | SHA-256 |
| --- | --- |
| Accounting trial patch | `30f0943b77d8e9d91a0f0595e148a3d3f171381e738174a2f8cac63ee2e3424f` |
| Crystal timing records | `c842cfd38b88d75b22848dd9b6bc088d29d043afc61d5ca999136e7b815b310b` |
| ClickHouse timing records | `39cc7e68f183da264c40aa698b1b9bf89671e3664dcd6020d6b33d1e3253635d` |
| ClickHouse query log witnesses | `e9f06985e1bef058be26e6a440284e0c3e502e141e7342b8bef07c10a8e50842` |
| ClickHouse thread log witnesses | `e0612f480dad9dba04f6daf13481fdb9f8be0ebf7512424c6ee4a97343d42068` |
| RowBinary oracle | `bc646630ec21398917b69a7e8fd3e68661dea924b6533c0b55fe2180c8b2a67c` |

### Scalar indexed read for coalesced nullable lanes

The coalesced `Array(Nullable(UInt64))` lane reader uses a scalar interval
when it borrows an admitted Compact scan image. It calls the existing
checked single-interval decoder and keeps the detached payload backing all
three lanes. This removes the range array and the result array per mark.
The ordinary one-worker live scan uses the retained-mapping overload. The
indexed path also serves the explicit snapshot API.

The Release comparison used `1a52716` and the scalar change with
`-Dpreview_mt -Dexecution_context`, Boehm enabled, and the same 8,192-row,
256-mark part and ordered RowBinary. Crystal opens a fresh reader each
sample. The scan timer covers the public `scan_typed_parallel` callback
and RowBinary encoding. Buffered ClickHouse 26.12.1.932 server time covers
ordered SQL and RowBinary with the same cache and checksum settings as the
accounting experiment, with `optimize_read_in_order=1` and
`query_plan_read_in_order=1`. `EXPLAIN PIPELINE` confirmed `ReadPoolInOrder`.
The two seeds `20261202` and `854202691` used all six arm orders twice
each per worker count, with 20 warmups and 25 scored samples per arm and
block. The table pools 600 scores per cell and uses nearest rank.

| Workers | Baseline scan p50 / p95 (ms) | Scalar scan p50 / p95 (ms) | ClickHouse SQL p50 / p95 (ms) | Median Boehm bytes, baseline → scalar |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 2.580 / 2.888 | 2.584 / 2.875 | 1.486 / 1.769 | 856,920 → 856,184 |
| 4 | 1.600 / 1.977 | 1.607 / 1.958 | 0.965 / 1.098 | 892,336 → 859,264 |

The scalar path saves 33,072 Boehm bytes per four-worker scan (3.7%).
The two seed medians each save about 33,000 bytes. Four-worker collections
moved from 475 to 444 in 600 scored scans. Four-worker open plus scan moved
from 2.117/2.551 to 2.127/2.501 ms, summed per sample. The candidate scan
p50 wins in 11 of 24 paired blocks and p95 wins in 13. The seed medians
drift in opposite directions. Retain the allocation improvement and treat
the timing differences as variation on this host. Against the in-order
ClickHouse SQL timer, the scalar path takes 74.0%/62.5% more scan time at
one worker and 66.6%/78.3% more at four. Snapshot timing was outside this
campaign. A direct nested `readRows` comparison remains open.

All 3,600 scored outputs and 2,880 warmups matched the ordered oracle.
Native query and thread logs showed 8,192 rows, 256 selected marks, 512
compressed frames, 200,756 compressed bytes, and the requested positive
reader counts. All 11 part files were unchanged. `CHECK TABLE` passed.
Both Crystal arms rejected malformed geometry and a damaged final frame at
both worker counts. A separate singleton-vector differential passed six
examples per arm, covering LZ4, ZSTD, MULTIPLE, charge and error precedence,
workspace reuse, and retention of the typed lane after scan-image close.
The execution-context transport, physical reader, typed scan, and snapshot
suites passed 76 examples, including the exact singleton record limit.

| Evidence | SHA-256 |
| --- | --- |
| Scalar source patch | `81988d4085c6985a3a1bfc840cb502fa5eb5a547f26d8a05fae092a0a526fc0a` |
| Crystal timing records | `118153a4de0a5a6cfd443149f16176799acda23e05a4543e6046ffce89a3fd52` |
| ClickHouse timing records | `5c7f58d5b6cb35fe2f2b1cba72fde82a8b27c62ab4365bfe0418459bd580d7d9` |
| ClickHouse query log witnesses | `6e5f302128fa20a221a4972778fbd1d32a529c6b01673a67c54120f501b49d95` |
| ClickHouse thread log witnesses | `123d343c5d76b9d062d1aa09d8d856f3ec1161cce9f1cdc530059e335087750f` |
| Baseline and scalar corruption controls | `16cccaf83ffc5333d722778d2a4c85682689315979a20821ac03dc1f6fa5c982` |
| In-order plan | `db67c6d8a13db5c29e010b7d4c6a0b8c9e3b9b7ad2cd0d7a78ccf979e249f42d` |
| Singleton-vector differential source | `a039a12e3204f061698c9166f1744877a39852ebebe84d8cb42216c5a2727da4` |

### Live nullable-pair replay on ClickHouse 26.12.1.1439

The baseline is `21519be`. ClickHouse created two LZ4 Compact MRK4 parts
from the same 8,192 ordered `id UInt64, payload Array(Nullable(UInt64))`
rows. The 256-mark part has 512 frames and 193,855 compressed bytes. The
four-mark part has eight frames and 135,410 compressed bytes. Both export
the same 313,856-byte ordered RowBinary. The native binary was the full
Apple arm64 master build at `7f1927bc7b4dcf655b367641e1246c2ba26c2743`.

Crystal 1.22.3 Release uses `-Dpreview_mt -Dexecution_context` and Boehm
on an Apple M2 Max. Each sample opens a fresh typed reader. The scan timer
covers `scan_typed_parallel`, ordered callbacks (`batch_rows: 2048`), and
RowBinary into a reused buffer. Reader open is measured separately. The
ClickHouse timer covers buffered server execution of ordered SQL and
RowBinary. `ReadPoolInOrder` uses a minimum read task size of one mark on
the four-mark part and four on the 256-mark part. Frame checksum validation
runs in both engines. The query result, condition, uncompressed block,
and deserialization prefix caches are disabled. A direct nested `readRows`
comparison remains open.

An instrumented baseline used 30 scored scans per shape and worker count.
Stage times are medians of the accumulated calls within each scan. Calls
can overlap across workers and the nullable reader includes transport time.

| Marks | Workers | Source checks (calls / ms) | Whole-index header passes (calls / ms) | Frame checksums (ms) | LZ4 (ms) | Nullable reader (ms) | RowBinary encode (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 256 | 1 | 514 / 0.911 | 512 / 0.489 | 0.040 | 0.300 | 1.188 | 0.191 |
| 256 | 4 | 515 / 1.510 | 1 / 0.007 | 0.046 | 0.339 | 0.911 | 0.216 |
| 4 | 1 | 10 / 0.020 | 8 / 0.003 | 0.025 | 0.226 | 0.275 | 0.173 |
| 4 | 4 | 11 / 0.035 | 1 / 0.002 | 0.030 | 0.239 | 0.623 | 0.181 |

The serial route checks the source and all frame headers for both lane
reads at each mark. The parallel route checks full geometry at image
open, then checks the source before mark decode and callback delivery.
An earlier same-stamp APFS write changed an admitted live header, so
matching path metadata alone cannot justify skipping serial geometry.

#### LZ4 distance-one fill before the disjoint branch

The trial fills an already bounded exact match with the preceding byte
when its distance is one. That byte is initialized by the existing distance
check. The fill writes the same match interval as periodic copy and the
padded decoder uses the same fallback. The frame checksum and all input,
output, and partial-copy bounds still run.

Seeds `202612144` and `854202692` use all six arm orders twice per cell,
20 warmups, then 25 scored scans per arm and block. The table pools 600
scored samples per arm and cell and uses nearest-rank percentiles. Open
plus scan is summed per sample before calculating percentiles.

| Marks | Workers | Baseline scan p50/p95 (ms) | Fill scan p50/p95 (ms) | Baseline open + scan p50/p95 (ms) | Fill open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 256 | 1 | 3.054 / 3.454 | 2.855 / 3.381 | 3.723 / 4.240 | 3.642 / 4.397 | 1.775 / 2.153 |
| 256 | 4 | 1.972 / 2.464 | 1.980 / 2.507 | 2.707 / 3.295 | 2.714 / 3.305 | 1.325 / 1.714 |
| 4 | 1 | 0.950 / 1.110 | 0.895 / 1.068 | 1.687 / 2.084 | 1.649 / 2.046 | 1.301 / 1.805 |
| 4 | 4 | 0.629 / 0.756 | 0.611 / 0.763 | 1.250 / 1.591 | 1.240 / 1.591 | 0.880 / 1.012 |

The serial small-part p50 fell 5.8%, with 21 of 24 block wins. The serial
dense-part p50 fell 6.5%, with 16 block wins, while open plus scan p95 rose
3.7%. Four-worker effects were smaller and seed-dependent. Median Boehm
allocation moved by at most 2,176 bytes across the four cells. The
dense-part baseline still took 1.72× and 1.49× the respective ClickHouse
server medians at one and four workers.

All 7,200 scored scans and 5,760 warmups matched ordered RowBinary.
The 4,320 native queries also reported the expected row, mark, frame,
compressed-byte and positive-reader counts. Both parts passed `CHECK
TABLE` and their 11 files remained byte-identical. Both Crystal builds
emitted the same 8,160-row prefix before rejecting the damaged final
frame at one and four workers. The 27 Release LZ4 and compressed-block
examples passed with the fill.

An isolated Release A/B repeated 45,725 eight-byte matches per decode,
with six alternating arm-order blocks of 50 decodes each. The median
paired candidate/baseline ratios for distance-one matches were 0.387
with exact output and 0.407 with padded output. All six blocks improved
in both cases. Disjoint matches at distance eight had ratios of 1.054
and 1.004. Exact output was slower in all six disjoint blocks. Reject this
branch order for the shared decoder.

| Evidence | SHA-256 |
| --- | --- |
| ClickHouse binary | `e2aa27c1f852731e71520186be7e956c36399f06ec05fcf59153d9aff54137fb` |
| Ordered RowBinary | `bc646630ec21398917b69a7e8fd3e68661dea924b6533c0b55fe2180c8b2a67c` |
| Crystal runner | `5d8316a16ebbccd06d731706084aaf6066107fe1dddc4bd354e8ea11dc9458eb` |
| Instrumented baseline samples | `ad88c75a55280ece7cf5131459662e888f88b24cbcf8adcb0f13bcf7e0bc2f4f` |
| Fill variant patch | `20d261eb7ba85709e60f69cf638dedd4d68bd3af902742d28ad9aad7893d6b1c` |
| Seed `202612144` samples | `d32ab74d607821989554476bd91b6f4eed69800b18f424751dcfa90420d59111` |
| Seed `854202692` samples | `67b5d7ef15d50e1410ef027395c5fb33e8d28ffb9e8b12897ff7745220286adc` |
| Seed `202612144` query and thread witnesses | `80e416558a40a26c581db04a0858c8fcc54a432c8874187945cb91dcdd118c44` |
| Seed `854202692` query and thread witnesses | `7fecd4a37361e3ed04564fbd15a2157808b9d694698f4f5098ed431e08800624` |

#### LZ4 distance-one fill after the disjoint branch

This version checks distance one only after dispatching disjoint
matches. The padded decoder continues to use its eight-byte disjoint
copy when eligible. A distance-one match always overlaps, since a match
has at least four bytes. The validated source points to the preceding
initialized byte and `Pointer(UInt8)#fill` writes the bounded match
interval. Other overlapping distances keep the periodic copy loop.

The isolated Release replay used 12 paired blocks with 50 decodes per
arm and the same distance-one and disjoint controls. The median paired
ratios for distance one were 0.382 with exact output and 0.401 with padded
output, with 12 of 12 block wins for both. The disjoint ratios were 0.998
and 0.991, with eight and seven block wins. Exact-sized frame decoding
matched the uncompressed output of the official ClickHouse binary for
both native parts.

The independent Release differential matched 1,404 valid and 7,020
rejected exact and padded cases to the baseline. It also checked expected
periodic bytes, destination guards, partial writes, and error messages.
The 27 focused LZ4 and compressed-block examples passed.

The full replay used the same two seeds and scoring as the preceding
experiment. All 7,200 scored scans and 5,760 warmups matched ordered
RowBinary. All 4,320 native queries matched row, mark, frame, byte, and
active-reader counts. Both fixtures passed `CHECK TABLE`, all 11 files
per part remained byte-identical, and both Crystal builds preserved the
8,160-row prefix before reporting the final-frame checksum error.

| Marks | Workers | Baseline scan p50/p95 (ms) | Fill scan p50/p95 (ms) | Baseline open + scan p50/p95 (ms) | Fill open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 256 | 1 | 2.243 / 2.784 | 2.388 / 2.670 | 3.047 / 3.594 | 3.001 / 3.432 | 1.491 / 1.690 |
| 256 | 4 | 1.416 / 1.834 | 1.429 / 1.867 | 1.934 / 2.380 | 1.951 / 2.441 | 0.928 / 1.081 |
| 4 | 1 | 0.697 / 0.818 | 0.663 / 0.768 | 1.211 / 1.527 | 1.148 / 1.466 | 0.878 / 0.972 |
| 4 | 4 | 0.576 / 0.681 | 0.530 / 0.660 | 1.083 / 1.428 | 1.058 / 1.384 | 0.729 / 0.800 |

The four-mark p50 fell 4.9% and 8.1%, with 22 and 19 of 24 block wins.
At 256 marks, one-worker scan p50 changed by −1.0% in the first seed and
+9.4% in the second. Four-worker p50 rose 0.9% and 1.7%. Median Boehm
allocation changed by less than 1 KiB in each pooled cell, and collection
counts shifted between builds. The dense baseline still took 1.50× and
1.53× the respective ClickHouse SQL medians. Including reader open, the
baseline took 2.04× and 2.08× those medians.

A separate Release control fed 45,725 nine-byte matches per decode with
offset two or a cycle of offsets two through seven. It compared full
output and guard bytes across 12 alternating pairs of 50 decodes. The
exact-output medians rose 2.9% and 2.6%, with one of 12 and zero of 12
block wins. Padded-output ratios were 0.999 and 1.000. Keep the existing
shared decoder given the dense results and the exact-output regression.

| Evidence | SHA-256 |
| --- | --- |
| Full-build trial patch | `d5285bc388c3d19f5352d3a487e77a56e4eaaaa7323756ecfdd75eb03602a178` |
| Full-build trial binary | `ac36840c8929849a235fdc07ed257c8861d866d116c60d86e094f8a8e6f8c8eb` |
| Distance-one and disjoint control samples | `beea84b297fe6e1a8f1a45c5f400e80652aee4272931bef78aff7782bf1bf7e2` |
| Other overlapping distance control samples | `fcd9e08b9a3b609e0c5cb0e55903ec283329a4550a52194777b4c88e5cd83559` |
| Independent exact and padded differential source | `8ff81e4a07784274d644112f2ca08c1d0eeb52d61be3f006c8c19aafa4efd4e0` |
| Seed `202612144` samples | `5d3172c88acb5a34d4dfe68430395681ea2f5b44b6948fe90672bf424ce76915` |
| Seed `854202692` samples | `4b09ef42633f826f6abab5e37cbcc55e7213cad16173fb070158468a4859d6ac` |
| Seed `202612144` query and thread witnesses | `37efd87adeec42fcae7dec9152f064e0dbb7b019dd7eb779ace2d2c659d43c43` |
| Seed `854202692` query and thread witnesses | `811c32ef6429ebb0c2a7eb1c9863397ba9f86d3c86cde20754216556296fbea0` |

#### Precomputed live four-worker mark geometry experiment

After workspace admission, the trial stores the admitted nullable lane
coordinates and logical sizes in a per-part geometry array. The workers
can use it for bounds, logical bytes, and coalesced ranges. The scan image,
source checks, ordered callbacks, and touched-frame checksums remain active.

Seeds `202612163` and `724160332` use the same two parts, timers, warmups,
and balanced orders as the LZ4 trial. The table pools 600 timed scans per
arm and part. All 3,600 scored scans and 2,880 warmups matched ordered
RowBinary. All 2,160 native queries reported the expected work and four
active readers. Both fixtures passed `CHECK TABLE` and their files were
unchanged. The trial rejected the damaged final frame after the same
8,160-row prefix with both worker counts. In an untimed dense scan,
the sampler observed all four Crystal isolated worker threads.

| Marks | Baseline scan p50/p95 (ms) | Geometry scan p50/p95 (ms) | Baseline open + scan p50/p95 (ms) | Geometry open + scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 256 | 1.528 / 2.138 | 1.599 / 2.244 | 2.102 / 2.774 | 2.148 / 2.933 | 1.036 / 1.396 |
| 4 | 0.576 / 0.715 | 0.554 / 0.706 | 1.104 / 1.438 | 1.063 / 1.410 | 0.746 / 0.950 |

The 256-mark median rose in both seeds, and the trial won only eight of
24 paired block medians. Median Boehm allocation rose 33,072 bytes to
891,536. The four-mark median fell 3.8%, with 16 block wins. Keep the
existing worker calculation for the dense scan. A future cached descriptor
would also need to derive its ranges and byte charges from the admitted
context. The prototype accepts caller-supplied geometry fields.

| Evidence | SHA-256 |
| --- | --- |
| Geometry trial patch | `5dc6d19ddaadc49c3d97768230d55396e7856777ed7fe3b1ffe8cd8c291ed4f0` |
| Seed `202612163` samples | `3c910336d7d3f54e86e028ad5eec5aa79d62a1b09b55a5a26c5fad414e8e2a31` |
| Seed `724160332` samples | `9619db1452415bdb37b61a93ec41aab570c6e56cfb11ce3f9eaec7de6e8d8ec0` |
| Seed `202612163` query and thread witnesses | `c221f58e4c9cfd120e31d6a57bd58ee9e726b0759190025261b2a4f19667a54d` |
| Seed `724160332` query and thread witnesses | `55c5c2bdee251e8b79a96e09419c5bc28c0637870b48fd35e07d4fd476dbfb1e` |

### Snapshot group-plan reuse against ClickHouse 26.12.1.1441

At `25ff309`, the trial caches one group schedule and its worker assignments
in the lexical snapshot session, keyed by effective workers and admitted group
width. It releases the previous plan before building a replacement. Each scan
still admits workspace, constructs new scan images and transport budgets, and
checks touched frames. A callback-abort and retry test confirms the builder
runs once across repeated scans and batch-size changes. Effective-worker
changes replace the plan, and a new session builds a new one.

The official arm64 ClickHouse build `178f6b693c6d1fbd3d50f1453925b35f9e163fc1`
generated both parts. They contain the same 8,192 ordered `id UInt64, payload
Array(Nullable(UInt64))` rows and produce the same 313,856-byte RowBinary as
the `.1439` replay above. The `.1441` parts have 4 and 256 positive MRK4 marks,
8 and 512 LZ4 frames, and 135,410 and 193,855 compressed bytes, respectively.
All arms read byte-identical files within the new replay.

On the Apple M2 Max, Crystal 1.22.3 and LLVM 23.1.6 ran with Boehm enabled,
`--release --no-debug -Dpreview_mt -Dexecution_context`, and
`CRYSTAL_WORKERS=1` for the caller. The timed scan includes ordered callbacks
and RowBinary into a reused buffer at `batch_rows: 2048`. The snapshot reports
open, capture, and its first scan separately. The live control opens a fresh
table for each sample. ClickHouse reports buffered server `elapsed_ns` for
ordered SQL and RowBinary with frame checksums on. Both in-order settings are
on, the minimum read task is one mark for the small part and four for the dense
part, and the concurrent-read row and byte thresholds are zero. Query-result,
condition, uncompressed-block, and deserialization-prefix caches are off.
HTTP uses `wait_end_of_query=1` and a 4 MiB response buffer. A direct nested
`readRows` comparison remains open.

Seeds `2026120201` and `2026120202` each run 12 balanced blocks per cell
with 20 warmups and 25 scored scans per arm per block. The table pools 600
scored observations per arm and cell, with nearest-rank percentiles.

| Marks | Workers | Baseline snapshot p50/p95 (ms) | Cached plan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) | Baseline / cached median Boehm bytes |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 1 | 0.604 / 0.956 | 0.779 / 1.089 | 0.980 / 2.098 | 523,296 / 522,720 |
| 4 | 4 | 0.645 / 0.752 | 0.643 / 0.758 | 0.859 / 1.080 | 532,768 / 531,392 |
| 256 | 1 | 1.143 / 1.295 | 1.143 / 1.250 | 1.639 / 1.977 | 793,688 / 781,232 |
| 256 | 4 | 0.960 / 1.198 | 0.962 / 1.237 | 1.183 / 1.412 | 808,912 / 796,464 |

The cache saves about 12.5 kB of allocation per dense scan. Dense scan p50
moved by less than 0.3% at either worker count in both seeds. Four-worker
dense p95 rose in both seeds, with a pooled increase of 3.3%. The small
one-worker p50 rose 29% and the trial won two of 24 paired block medians.
Retain the existing schedule construction. On the dense part, the existing
repeated snapshot takes 0.70× and 0.81× the ClickHouse SQL medians. The
same-sample baseline open, capture, and first-scan total was 2.612 / 2.743 ms
at one worker and 2.902 / 3.321 ms at four across 24 first scans per cell.

| Marks | Workers | Live scan p50/p95 (ms) | Live open plus scan p50/p95 (ms) | ClickHouse SQL p50/p95 (ms) |
| ---: | ---: | ---: | ---: | ---: |
| 256 | 1 | 2.422 / 2.781 | 3.170 / 3.544 | 1.615 / 1.819 |
| 256 | 4 | 1.669 / 2.064 | 2.240 / 2.700 | 1.193 / 1.384 |

The live scan p50 takes 1.50× and 1.40× the native elapsed time. The preceding
profile measured repeated geometry and source checks in this reader route.
A separate Release size-lane probe compared the
existing byte assembly with `IO::ByteFormat::LittleEndian.decode(UInt64, ...)`
on 8,192 sizes, including malformed and boundary count controls. The baseline
medians for dense and small mark geometry were 6.967 and 6.739 μs. The trial
took 9.199 and 8.997 μs and lost all 12 alternating blocks at each geometry.

All 9,600 scored outputs and 7,680 warmups matched ordered RowBinary.
Each seed checks all part file hashes and runs `CHECK TABLE` before and after.
The 12 separate native witnesses confirm selected marks, compressed bytes and
frames, and one 8,192-row reader or four 2,048-row readers. The focused trial
passed 84 execution-context and 39 single-threaded examples. Both Release
builds preserved the same 8,160-row ordered prefix before rejecting a damaged
last-frame checksum twice within one snapshot at each worker count.

| Evidence | SHA-256 |
| --- | --- |
| ClickHouse executable | `71dbbfbeec0aa4725f55ee98729b2edfe2fc8735fe3ae04ffed7a1fdffa5d62a` |
| Ordered RowBinary | `bc646630ec21398917b69a7e8fd3e68661dea924b6533c0b55fe2180c8b2a67c` |
| Crystal runner | `0a992b53fafe10956df1336230f42fb60db6ee6c913a0f5b036d72d6b6cbbb74` |
| Crystal baseline executable | `eb88ed058e03a1822d2b5d6b91647236b2390c59796cf5da03ff37b9521e78e6` |
| Crystal trial executable | `87e17f78ccfe556cf57e13e4c753d1cb4d98b6d3755542d7f244b903cb8c3ef3` |
| Seed `2026120201` samples | `8bea6f81eb460f1ffd491e4b4bfe03a542d3cdd63141ad062ba030ddb81674c2` |
| Seed `2026120202` samples | `843eaae0b6a6b435a1e6f017e1d639e28808325817505c7075e1c99c81ac9e83` |
| Seed `2026120201` schedule and native witnesses | `28a066b9975a190013ed16154d77aa7564ca980b9a295da7befe87105c057114` |
| Seed `2026120202` schedule and native witnesses | `b765165cd4218a286e71377febed03adaac26b11bffb61c45e782369d043fae7` |
| Size-lane differential source | `3e13361803dac6ba1aee0b028016eabb264815f202d5af5c3be9df886cfbe8df` |
| Size-lane probe samples | `af3c6a0e85ae03de50b6e99d904fe3c75af2dc3110c1bbfea0c2206f27c9cfdc` |

### Dense nullable-pair control against ClickHouse 26.12.1.1495

A new native Compact MRK4 part contains 8,192 rows in 256 positive marks,
147,351 array elements, and 21,050 NULLs. Array lengths range from four
to 32. It exercises the public live and owned snapshot paths at `b00b0a9`.
The Crystal 1.22.3 Release build keeps Boehm enabled, uses isolated execution
contexts and one caller worker, and writes ordered RowBinary to memory.
The scan timer includes batch checks and the encoder, which writes each
`UInt64` through eight `write_byte` calls. Exact output checking runs outside
the timer. Native uses buffered server elapsed time for ordered SQL and
RowBinary. Frame checksums are enabled in both. The native arm disables
read caches and scored query logging. Separate logged queries confirm the
requested reader counts before and after the run. The work here includes the
application's output encoder and the server's SQL pipeline, respectively.

Crystal contributed 24 scored scans per cell, grouped into six balanced
blocks. ClickHouse contributed 32 scored queries at each reader count. Every
output matched all 1,231,487 ordered RowBinary bytes. Both `CHECK TABLE`
commands passed, and the attached part files stayed byte-identical across the
run. The table uses the ordinary median and nearest-rank p95. The inclusive
snapshot column sums open, capture, and the first scan per session.

| Workers | Live scan p50 / p95 (ms) | Live open + scan (ms) | Snapshot scan (ms) | Snapshot open + capture + first scan (ms) | ClickHouse SQL (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 6.202 / 6.629 | 6.914 / 7.300 | 4.605 / 4.813 | 5.677 / 6.138 | 2.284 / 2.403 |
| 4 | 4.469 / 4.673 | 5.089 / 5.392 | 3.922 / 4.066 | 4.987 / 5.321 | 1.268 / 2.074 |

A paired serializer control changed each `UInt64` emission to one
`IO#write_bytes` in little-endian order. Each of 12 blocks ran all four
snapshot worker and encoder combinations in random order. Each score came
from a fresh process after two warmup scans. All 48 scored scans and 96
warmups matched the ordered bytes. The compiler flags, part, and reader
stayed the same. The encoder runs in the timed callback.

| Workers | Byte-loop scan p50 / p95 (ms) | Bulk-write scan p50 / p95 (ms) | Bulk-write open + capture + scan (ms) | Blocks with lower scan time |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 4.669 / 6.806 | 2.376 / 2.646 | 3.784 / 4.113 | 12 / 12 |
| 4 | 4.330 / 13.182 | 2.527 / 16.075 | 3.846 / 17.952 | 11 / 12 |

The paired median savings are 2.274 ms with one worker and 2.499 ms with
four. Callback serialization explains much of the original measured gap.
The new scan medians are 1.04× and 1.99× the respective native medians
from the separate run above. The four-worker control has isolated tail
outliers and does not establish a p95 improvement. Keep the one-write
encoder for future comparisons and profile four-worker scan handoffs
with that encoder.

On a second part with identical row, array-length, and NULL coordinates,
high-entropy values raised compressed `data.bin` from 293,105 to 820,526
bytes. A live one-worker run exceeded the default cumulative file-byte
limit in `read_ordinary_uint64_mark`. The existing four-worker owned
snapshot returned the exact reference RowBinary. The live path can charge
the full source file again on successive ranges, so this failure measures
budget accounting. The timing table uses the lower-entropy part, which
admitted both arms without changing the limits.

| Evidence | SHA-256 |
| --- | --- |
| Measured fixture manifest | `01032d2fab142727679202987e203ca055ef5e131ebe610148a2b1e8b2b1cb69` |
| Measured ordered RowBinary | `0b8db4054d6a1a11bef74c8f996b5ddb449a3921e6ab1e30943ac11369e924f7` |
| Crystal and native timing records | `402fed99bf87f019d583977edebb4294ef39c838af3774a68cfc47a9382f032a`, `2f6c1406c833d7a827473b5ac6d1288e83669de5f5cac2aa264c3183a4e1f996` |
| Paired serializer timing records | `9a351b435671e5b748f636699151d4c827b76a13a7408bc1b39acdd7674cf25b` |
| Byte-loop and one-write runner sources | `3e4c7a99c0f6f02cb9218d85f3e13c1c918ed9447a5538a1e592524a6ceb4c90`, `cfc022ad2f9042cd385a8e2e5db3aa8048845995e6d27e1494e395fdacd9dc8e` |
| High-entropy `data.bin` and ordered RowBinary | `3017360177f415015d1923ae741d7773145361175fb0cdb7ceda965f321689e0`, `61e1f044c4eaf6fd67933532e9da10683651fd3ba26f58671ca6b331fd078a49` |

### File-byte accounting for the live nullable pair

The live serial Compact MRK4 nullable pair retains one mapping across both
selected columns. Charge its full `data.bin` size on the first checked range
for that scan budget. Each range still rebinds the live path to the retained
descriptor, validates current frame geometry, verifies touched frame checksums,
and charges its records, decoded bytes, and result bytes. A subsequent scan
opens its own mapping and consumes a new file-byte credit. Explicit retained
mmap sessions keep their per-read accounting.

The replay uses the high-entropy part described above. Its 256 positive marks
contain 8,192 rows, with 147,351 array elements and 21,050 NULLs. The 512 LZ4
frames occupy 820,526 bytes and decode to 1,457,231 bytes. The fixture uses
`ORDER BY id`, 32 rows per granule, Compact substream marks, uncompressed
marks and primary index, basic nullable serialization, and LZ4 blocks with
a zero minimum size and 4,096-byte cap. For row `number`, the array has
`4 + number % 29` elements. Element `i` is
NULL when `(number + i) % 7 = 0` and otherwise `number * 100003 + i * 257`.
On `cbc2e86`, the one-worker live scan exhausts the default file-byte budget
after an exact 5,216-row prefix. The scan-owned mapping credit admits all 256
marks and returns the full 1,231,487-byte ordered RowBinary under the same limits.

The repaired one-worker `CompactPartTable#scan_typed` route, including
RowBinary encoding, measured 4.276 / 4.711 ms p50/p95 on 600 scored scans
after 20 warmups. Each sample opened a fresh Compact reader. Open plus scan,
summed per sample, took 4.977 / 5.519 ms. Median Boehm allocation inside the
scan was 1,726,640 bytes. The baseline stops at the cap on this part.

The exact-budget spec leaves one file credit after reader admission.
All four marks complete, both live geometry passes per mark run, and a new
scan fails before the next callback. The sparse-selection control also
rejects a same-size checksum change, an unselected frame header change,
and a source replacement after the first callback. These mutations restore
the original modification time. The focused suites pass 56 examples with
execution contexts and 42 with `-Dwithout_mt`.

#### Repeated snapshot on the higher-entropy part

The Crystal 1.22.3 Release build uses `-Dpreview_mt -Dexecution_context`,
`CRYSTAL_WORKERS=1` for the caller, and normal Boehm scheduling. Its existing
nullable-pair snapshot at `cbc2e86` scans with one or four readers and a
2,048-row cap. The timer covers ordered scan and RowBinary serialization
into a reused memory buffer. The encoder makes one little-endian write per
`UInt64`. Every scan is compared byte for byte outside the timer. Each of two
seeds alternates worker-count order over 12 blocks, with 20 warmups and 25
scored scans per block and worker count.

ClickHouse 26.12.1.1513 (build `C3791D296D07308DB696ABBDDBA8DCF6`) runs
ordered SQL with `ReadPoolInOrder`, frame checksums enabled, and query-result,
query-condition, uncompressed-block, and deserialization-prefix caches
disabled. The timed query log is off.
The server-side HTTP elapsed summary uses a 4 MiB buffer and waits for
query completion. Logged witnesses confirm the requested number of active
readers, all 256 marks and 512 frames, and 1,457,231 decoded bytes. Each
native seed uses 300 timed queries and 20 warmups per worker count. Every
query matches the oracle hash, and `CHECK TABLE` passes with unchanged
part files. Crystal and ClickHouse ran in consecutive campaigns on the
same Apple M2 Max, with unrelated host activity. The ClickHouse timer
includes the SQL pipeline. A nested storage-only `readRows` comparison
remains open.

| Workers | Crystal snapshot p50 / p95 (ms) | ClickHouse SQL p50 / p95 (ms) | Snapshot time saved p50 / p95 | Median Boehm bytes / scan |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 2.329 / 2.580 | 2.710 / 3.046 | 14.0% / 15.3% | 1,663,168 |
| 4 | 1.350 / 1.640 | 1.426 / 1.717 | 5.3% / 4.5% | 1,677,848 |

Each table cell pools 600 samples. p50 uses the ordinary median and p95
uses nearest rank. Increasing from one to four workers multiplies median
Crystal snapshot throughput by 1.73. Boehm reported 839 and 845 collections
across the respective 600 scored scans. The four-worker seed medians are
1.418 versus 1.344 ms and 1.235 versus 1.504 ms for Crystal and ClickHouse,
respectively. The difference changes sign across seeds. These timings
exclude snapshot preparation. The two first-use observations include reader
open and capture. They took 10.752 ms in the first seed's one-worker process
and 4.046 ms in the second seed's four-worker process.

A separate instrumented pilot with three scans per worker count put the
four-worker callback at 0.674 ms and ordered receive wait at 0.263 ms at the
median. Delivery outside the callback accounted for about 0.007 ms. The wait
includes time until the next required worker finishes decoding. Keep the
existing delivery schedule at this measured cost.

The raw scorer recorded a literal executable digest in its metadata. The
native audit binds the timed server to the verified executable hash below
and preserves the original sample files.

| Evidence | SHA-256 |
| --- | --- |
| ClickHouse executable, hashed at the running process path | `b9619dbd6387d8924fd6e9abdde96e625d257d6823731e96c8c3ef8d1180fd96` |
| Live Crystal samples | `4fbd190329ac0ca8cef64428ab935decf009c5b47310cb0cdb0bf9c8e769a9fb` |
| Crystal snapshot runner | `ed412a7137e66f379469e9209e8fda60d51fd7188662156e85f475ab5af5de88` |
| Crystal snapshot samples by seed | `610f414c8f6220d48ea6b43796c1c4b1fb146bb837db075abc86e4a4f225e9fe`, `46786912a2b6aee09ccb740ae77088687138aa07491968a5d69883809f35998d` |
| ClickHouse samples by seed | `9af9ecb259f77166997991384fd21b051df81b6c21dcdf3198cf881ae7400450`, `b4afb4943ca5772353e935802ab33dbaa8f13cd67957ac9d46621d1534373f22` |
| ClickHouse worker and fixture audit, executable provenance correction | `615fc3e471e3c03404910af432d3ab73d145b0d2d73f36cdc327b4dbf9ada74a`, `7cddbc5b4a2953a976115e4dc4a59567b7573d456cc559e07213af34b947044b` |

#### Live phases and LZ4 controls on the higher-entropy part

At `eb57b29`, a one-worker Release profile with Boehm enabled ran 50 live
scans. Each emitted 256 ordered callbacks and matched the full RowBinary
oracle. The median attributed times were 0.983 ms in LZ4, 0.826 ms in live
source checks, 0.541 ms in geometry, 0.162 ms in frame checksums, and 0.797 ms
in the callback encoder. Each of the first four stages ran 512 times per scan.
Every geometry pass visited all 512 descriptors. Instrumented p50/p95 were
4.603/4.936 ms and the separate 50-scan uninstrumented control took
4.068/4.539 ms. These stage timers overlap with nested budget instrumentation
and the reported medians describe approximate attribution.

The decoder-only control uses the same 512 LZ4 payloads and preallocated
buffers. The 1,457,231 decoded bytes matched liblz4 in every frame before and
after the timed rounds. All 512 CityHash checks passed during preflight.
Across 36 balanced rounds, exact Crystal p50/p95 were 1.010/1.040 ms per pass,
padded Crystal took 0.973/1.012 ms, and liblz4 1.11.1 took 0.621/0.642 ms.
The table above uses a separate timer for the complete scans and queries.

A scratch Crystal variant combines an exact eight-byte literal/match pair
with a masked word store. A distance of at least eight and a full initialized
source word let it use the earlier bytes directly. It enters the stock path
for aliasing, short margins, other widths, or overlapping copies. An
independent replay counted 141,073 eligible pairs using a six-byte input
margin and matched liblz4 on all 512 frames. The Crystal variant also matched
stock bytes on all frames and preserved stock errors, partial writes, and
canaries across distance boundaries, truncation, aliasing, and 2,500 malformed
inputs. In 48 order-balanced sweeps per arm, exact stock p50/p95 were
0.987/1.067 ms and the trial took 1.114/1.182 ms. The timing log retained only
the runner's upper median and p95. Keep the stock decoder for this path.

A separate arm64 C++ pilot extracts the small-block kernels from ClickHouse
HEAD `64df5691d12c8031af9ef7f2b210eed6aab7791e`. Clang 23.1.6 builds the
kernels with `-O3 -DNDEBUG`. Each frame uses one shared pair of source and
destination buffers with 64 bytes of padding per buffer, allocated before
timing. The pilot checks all 512 CityHash values during preflight and each
decoder matches all the liblz4 output bytes before and after the timed sweeps.
The dispatcher selects the stock eight-byte path on 256 key frames and the
short-pair path on 256 array frames. The 48 rounds cover all 24 run orders
twice. Timing includes the codec calls and excludes the part reader and
checksums. p50 is the ordinary median and p95 uses nearest rank.

| Decoder | p50 / p95 per 512 frames (ms) |
| --- | ---: |
| liblz4 1.11.1 | 0.609 / 0.728 |
| ClickHouse source, stock eight-byte | 0.481 / 0.572 |
| ClickHouse source, short pairs | 0.454 / 0.475 |
| ClickHouse source, dispatch | 0.461 / 0.545 |

The dispatcher saves about 4% median time over the stock source kernel on
this fixture. The stock source kernel already has a substantially lower
median than the exact Crystal decoder in these separate pilots. Validate
any future kernel under the existing exact-buffer, alias, malformed-input,
and checksum tests, then remeasure the live and snapshot readers.

The Crystal and C++ sample tables hash to
`f1b34dd2856ada0a0b528151b203c1f84b8d172052b8b4462626a24fc98b296f` and
`aa2f41af478104265f679ceae3ef169ececa3679a6761253522f8fe97d0da25e`, respectively.
The extracted C++ kernel slice hashes to
`cf7c857598cfe3df77f6a902acf89cf3184cd5a57aea3ce27046a2dc47b7fd4b`.

#### Paired LZ4 trials against ClickHouse 26.12.1.1519

An official macOS ARM64 build of ClickHouse 26.12.1.1519 reproduced the
256-mark high-entropy fixture. The server and local replay matched all 11
part files by SHA-256. The server part passed `CHECK TABLE` before and after
timing. Native witnesses recorded 256 selected marks, 512 checksum-verified
LZ4 frames, and 1,457,231 decoded bytes. The one-reader witness read all
8,192 rows. The four-reader witness read 2,048 rows per reader.

The decoder-only comparison uses the same source and destination addresses
for every arm, with 64 bytes of backing padding per buffer. It checks all
frame checksums and poisons the destination before the untimed comparison
with liblz4. Twenty warmups precede 24 matched `ABBA` or `BAAB` blocks, with
12 of each order per pair. The time covers 512 decode calls and excludes
checksums, part reading, and row serialization. p50 uses the ordinary median
and p95 uses nearest rank throughout this section.

| Decoder and matched control | Trial p50 / p95 (ms) | Control p50 / p95 (ms) | Lower trial block median |
| --- | ---: | ---: | ---: |
| liblz4 1.11.1 vs Crystal exact | 0.594 / 0.616 | 0.972 / 0.998 | 24 / 24 |
| ClickHouse HEAD stock vs Crystal exact | 0.475 / 0.492 | 0.967 / 0.986 | 24 / 24 |
| ClickHouse HEAD dispatcher vs Crystal exact | 0.457 / 0.475 | 0.974 / 0.988 | 24 / 24 |
| Index arithmetic, exact vs Crystal exact | 0.910 / 0.929 | 0.972 / 0.990 | 24 / 24 |
| Index arithmetic, padded vs Crystal padded | 0.857 / 0.879 | 0.935 / 0.961 | 24 / 24 |
| One-shot short-token loop, exact vs Crystal exact | 1.016 / 1.053 | 0.980 / 1.000 | 0 / 24 |
| One-shot short-token loop, padded vs Crystal padded | 0.991 / 1.017 | 0.942 / 0.961 | 1 / 24 |

LLVM inlines the decoder's length and copy helpers. The index-arithmetic
trial uses wrapping additions exclusively for advances already bounded by
the token loop or a preceding input or output extent check. It preserves the
checked accumulation of extended lengths and the checked four-byte match
minimum. The ARM64 exact and padded loops each contain five overflow branches
after this change, down from eight. The trial matched stock output, errors,
partially written logical bytes, and guard pages over 82,560 exact and padded
cases, plus 21,600 exact alias placements. Two oversized extensions kept the
stock overflow errors. Another 49,152 cases covered six integer types for
the expected size. The same guard controls reject a deliberate overread.

The separate scan campaign uses Crystal 1.22.3 Release with isolated execution
contexts and normal Boehm scheduling. Timing includes ordered RowBinary writes
to a reused memory buffer. Every timed result matches the full 1,231,487-byte
oracle. The live path opens a fresh reader per sample and records open time
separately. The snapshot arm captures once per process and reports repeated
scans separately from capture. ClickHouse measures buffered server elapsed
time for ordered SQL and RowBinary with `checksum_on_read=1`, read caches
disabled, and scored query logging disabled. This comparison includes the
SQL pipeline. The codec comparison above shares the decode-only boundary.

Each of two seeds runs 12 blocks per worker count and path, with eight warmups
and 25 scored scans per arm and block. Arm positions and worker order are
balanced. The table pools 600 scores per cell. The ClickHouse SQL arm is
sampled separately in the live and snapshot blocks.

| Path | Workers | Crystal stock p50 / p95 (ms) | Index arithmetic (ms) | One-shot short tokens (ms) | ClickHouse SQL (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Live | 1 | 3.950 / 4.294 | 3.892 / 4.241 | 3.885 / 4.216 | 2.438 / 2.771 |
| Live | 4 | 2.428 / 2.855 | 2.440 / 2.751 | 2.291 / 2.620 | 1.194 / 1.495 |
| Snapshot | 1 | 2.800 / 3.001 | 2.766 / 3.026 | 2.754 / 2.930 | 2.368 / 2.565 |
| Snapshot | 4 | 1.874 / 2.127 | 1.868 / 2.154 | 1.799 / 2.041 | 1.179 / 1.504 |

The index-arithmetic trial wins 15/24 and 10/24 live block medians with one
and four workers, and 21/24 and 13/24 snapshot block medians. Boehm allocation
per scan stays within 432 bytes of stock for the arithmetic trial, across
all four cells. Stock allocates about 1.66 MB per snapshot scan with one
worker and 1.68 MB with four. It collects 963 and 1,296 times, respectively,
over 600 scans for each worker count. Opening and scanning the live reader
in the same sample takes 4.516/4.929 ms with one worker and 3.030/3.392 ms
with four. Stock snapshot open and capture take 1.402/1.715 and 1.362/1.694
ms, respectively, across 24 observations each.

#### Short-token reentry and collector control

The reentry trial tries the short-token path again after a slow token. On
the fixed replay it admits 170,026 of 174,032 matches, compared with 14,848
in the one-shot loop. Two further decoder windows reverse the candidate
order while retaining the 24 paired blocks, shared buffers, and byte
checks. The cells below give p50/p95 in milliseconds. Each stock cell
comes from the trial's matched blocks.

| Decoder and matched control | A trial | A stock | B trial | B stock | Lower trial block medians |
| --- | ---: | ---: | ---: | ---: | ---: |
| Index arithmetic, exact | 0.817 / 0.867 | 0.896 / 0.957 | 0.823 / 0.897 | 0.900 / 0.975 | 48 / 48 |
| Index arithmetic, padded | 0.783 / 0.834 | 0.860 / 0.926 | 0.787 / 0.850 | 0.888 / 0.938 | 48 / 48 |
| Short-token reentry, exact | 0.864 / 0.935 | 0.898 / 0.967 | 0.861 / 0.935 | 0.902 / 0.976 | 44 / 48 |
| Short-token reentry, padded | 0.864 / 0.921 | 0.865 / 0.935 | 0.870 / 0.983 | 0.883 / 0.944 | 28 / 48 |
| ClickHouse HEAD dispatcher vs exact | 0.417 / 0.447 | 0.931 / 0.978 | 0.426 / 0.455 | 0.955 / 0.998 | 48 / 48 |

The one-shot loop loses 47 of 48 exact paired blocks. The new reentry
trial passes 205 differential cases. A malformed padded witness returns
the stock error and the same decoded prefix and canaries, with a different
logical suffix. After a valid fast token and an unterminated literal
extension, stock has `ff ff` at offsets 6–7 and the trial has `a5 a5`.

The second scan campaign pools 500 scored scans per cell, with 10 blocks
in each of two seeds and balanced arm positions. It adds the reentry
trial and a run of the stock binary with `GC_INITIAL_HEAP_SIZE=134217728`.
The collector remains enabled in every arm.

| Path | Workers | Crystal stock (ms) | Index arithmetic (ms) | Reentry (ms) | 128 MiB initial heap (ms) | ClickHouse SQL (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Live | 1 | 3.901 / 4.516 | 3.829 / 4.164 | 3.844 / 4.158 | 3.900 / 4.362 | 2.404 / 2.560 |
| Live | 4 | 2.446 / 2.739 | 2.432 / 2.752 | 2.367 / 2.697 | 2.178 / 2.320 | 1.194 / 1.503 |
| Snapshot | 1 | 2.809 / 3.017 | 2.728 / 2.913 | 2.715 / 2.894 | 2.659 / 2.812 | 2.355 / 2.539 |
| Snapshot | 4 | 1.873 / 2.113 | 1.870 / 2.140 | 1.779 / 2.058 | 1.518 / 1.596 | 1.189 / 1.488 |

Index arithmetic gives a reproducible one-worker snapshot improvement.
The four-worker result is unresolved. It lowers 13/24 and 10/20 paired
snapshot block medians, and raises pooled p95 by about 0.03 ms in each
campaign. Reentry lowers 17/20 live and 20/20 snapshot four-worker block
medians. Its exact microbenchmark gain is smaller than index arithmetic's.
Keep the two levels of measurement separate when choosing a decoder.

The larger-heap stock process records zero timed collections in each cell.
The normal-heap process records 431 and 588 in the live cells and 820 and
1,081 in the snapshot cells. The four-worker snapshot still allocates
about 1.68 MB per scan with either heap. Its p50 decreases 19.0% and p95
decreases 24.5% in the heap control. Live one-worker p50 changes by 0.001
ms. This is a short process-per-block diagnostic and measures the impact
of heap policy on that run. Keep the default heap as the scan baseline
when reducing allocation pressure.

#### Exact-output reentry

The adopted decoder tries the short-token path at each token in exact
output mode. It requires at least 18 input bytes and 32 output bytes
before admitting a token with two short lengths. The token, at most 14
literal bytes, and two distance bytes consume at most 17 input bytes.
The input margin always leaves the distance field after the literal run.
The literal run and a match of at most 18 bytes
fit in the output margin. Literals are copied before reading the distance,
which preserves ordering when the input and destination alias. Extended
lengths and insufficient margins use the existing checked loop. Padded
output uses that loop, including its partial writes on malformed input.

The Release codec, transport, and nullable snapshot specs passed with
59 examples under isolated execution contexts and 51 codec and transport
examples in the single-threaded build. Guard-page and differential checks
matched stock values, errors, and output bytes for 82,560 exact and padded
cases, 21,600 exact alias placements, two extended-length overflows, and
49,152 cases covering six integer types for the output size. The focused
regression exercises short tokens on both sides of an extended overlapping
match in an exact slice with an adjacent canary on each side.

The dense decoder replay drops from 0.885/0.925 to 0.823/0.841 ms
p50/p95, with a lower median in all 24 matched blocks. Separate synthetic
replays check the full output against liblz4 outside timing. Each row
uses 24 matched blocks and 5,000 decodes per trial.

| Synthetic control | Stock p50 / p95 (ns per decode) | Exact reentry p50 / p95 (ns per decode) | Lower reentry block medians |
| --- | ---: | ---: | ---: |
| 64-byte literal-only block | 5.429 / 5.475 | 5.692 / 5.733 | 0 / 24 |
| 16 short overlapping matches at distance one | 258.683 / 357.983 | 253.508 / 353.883 | 23 / 24 |
| Extended overlapping match at distance one | 32.767 / 40.717 | 33.567 / 41.967 | 3 / 24 |

The final scan campaign follows the 600-sample design above. All
9,600 results match the full RowBinary oracle. Both seeds lower p50 and
p95 across the four exact reentry cells. The ClickHouse cells use the
same part, mark coverage, and checksum setting.

| Path | Workers | Crystal stock p50 / p95 (ms) | Exact reentry (ms) | ClickHouse 26.12.1.1519 SQL (ms) | Lower reentry block medians |
| --- | ---: | ---: | ---: | ---: | ---: |
| Live | 1 | 3.871 / 4.156 | 3.779 / 4.047 | 2.444 / 2.622 | 19 / 24 |
| Live | 4 | 2.433 / 2.748 | 2.348 / 2.660 | 1.209 / 1.372 | 21 / 24 |
| Snapshot | 1 | 2.771 / 2.960 | 2.658 / 2.846 | 2.374 / 2.534 | 24 / 24 |
| Snapshot | 4 | 1.873 / 2.144 | 1.802 / 2.046 | 1.198 / 1.355 | 24 / 24 |

Boehm bytes allocated per scan stay within 672 bytes of stock across
the four cells. Live open and scan together change from 4.394/4.780 to
4.319/4.698 ms with one worker and from 3.043/3.279 to 2.950/3.188 ms
with four. Snapshot open and capture, measured separately in 24 samples
per cell, change from 1.475/1.657 to 1.385/1.600 ms with one worker and
from 1.281/1.644 to 1.510/1.690 ms with four. The four-worker result
supports a repeated-scan improvement. Its setup measurement leaves the
first-use result open. The small literal and extended-match regressions
also leave other workload mixes open.

| Evidence | SHA-256 |
| --- | --- |
| Expanded ClickHouse executable, build `346245E0420030F2A4C9B54D4123A0AD` | `ba839a1370ac7fe1b17ad4244fa99045255a3fbf273920164875d4ab8b36b632` |
| Decoder timing table | `f2545f0c9adf8d48f8c38ef80f3e48d537f6581eb953bb19b7245de65f00fc74` |
| Reentry decoder windows A and B | `ba2174c8a83b84855bf3248cf854eb5374bf0266ee9891b0b356d7b873061044` / `910a91c5af305d56948e71e6f99a63c8533dec7bb4a0972de99669c3d9be3014` |
| Paired scan timing table | `2504436df0da61c9848926756630ae631a397f4e6587ab3f15b5454fe823b135` |
| Scan replication with heap control | `77abb9a494ac01e131b3fbee4243e65a8b90141de959cac8deb768100a8529e0` |
| Exact reentry scan samples | `72e4d5bd54702b183cc326ea255e15bffa478272555531c60f4b74f7b1480821` |
| Exact reentry dense decoder samples | `5a1b7b107dec9d6640c4ab9adc73e0798e6b9454e163fe245b116e33169d2816` |
| Exact reentry synthetic decoder samples | `f553b5758a4b0a23d0b4b7273e160ad6a7672a908e632c54f808a860deac3f4d` |
| Exact reentry Crystal source | `25f9243894856e89bb5a4d09e57b1ceb5eb8374e003c60dcbfa8b1f41bb99b49` |
| Crystal scan driver | `f3133da37e3b10f757ce377a4a6079eaf7332b9c30ff8808ce47d58e6e7160bb` |

#### Reusing authenticated nullable lanes

The exact MRK4 nullable-pair snapshot now retains the detached read-only
array lanes when the coalesced mark interval spans one complete LZ4 or
ZSTD frame. An entry is published after normalization and typed
materialization have accepted the mark. Partial, shared, and multi-frame
intervals use the existing reader. Each entry retains its own lane owner.
A row copied from a callback keeps only its own mark alive.

On a hit the reader checks the indexed range, charges the normal record,
decoded-byte, and result-byte budgets, and verifies the current frame
checksum against both the stored header and the original authenticated
fingerprint. A resealed changed frame fails on subsequent attempts too.
The normalizer and typed materializer still apply their budgets, and
each scan creates its own mutable legacy representation on demand.
The cache can use only the part of the 64 MiB logical workspace left after
the usual scan and any worker-local budgets are admitted. The reservation
covers all potential entries and bounds their payload by the logical
size of the part stream. If the full reservation exceeds the remaining
workspace, the scan falls back at the originally admitted group width.
The cache belongs to the snapshot scope.

Independent transport counters held at 3,072 records, 1,457,231 decoded
and result bytes, and 512 checksums per 256-mark scan. Cold decode count
was 512. Subsequent scans used 256 decodes with either worker count. A
32-mark part with the same rows and different compression boundaries
kept 64 checksums and went from 64 to 32 decodes. An additional native
256-mark part uses an explicit ZSTD codec on the array column and the
LZ4 table default. All 256 LZ4 and 256 ZSTD frames are checked on every
pass, the warm pass decodes 256 frames, and both worker counts produce
the same RowBinary as the LZ4 fixture. The 32-part workspace control
would retain 26,256,832 compressed bytes and reserve up to
46,631,392 decoded bytes before entry and worker overhead. Repeated scans
fell back to 16,384 decodes with the same checksums and charges.

Changing the final captured frame's LZ4 literal and recomputing its
checksum produces a valid different value under the stock reader. Once
the frame was cached, the damaged and resealed cases each stopped after
the same 8,160 healthy rows with one and four workers. A second attempt
at the resealed frame failed too. Restoring the original bytes recovered
all 8,192 rows. An escaped row kept its original payload after the
snapshot closed and the collector ran.

The paired Release campaign compares `57a3e96` with the lane-cache build
on the pinned 26.12.1.1519 server. Both fixtures have 8,192 ordered rows.
Each of two seeds uses six blocks with each worker count first. There
are 600 scored scans per warm cell after eight warmups per block. All
samples match every RowBinary byte. `CHECK TABLE` and all eleven file
hashes pass before and after each campaign. Crystal uses the default
Boehm heap. The ClickHouse SQL timer covers execution through buffered
RowBinary. With its decoded cache enabled, all selected frames hit the
cache after warmup and ClickHouse skips rehashing them on a hit. Crystal
retains all touched-frame checksum checks in both cases.

| Marks | Workers | Crystal before p50 / p95 (ms) | Crystal warm cache (ms) | ClickHouse SQL (ms) | ClickHouse SQL, warm decoded cache (ms) | Crystal allocation before / after (bytes per scan) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 256 | 1 | 2.765 / 3.007 | 1.453 / 1.772 | 2.432 / 2.810 | 1.913 / 2.211 | 1,663,808 / 252,464 |
| 256 | 4 | 1.803 / 2.046 | 1.335 / 1.620 | 1.174 / 1.580 | 1.092 / 1.460 | 1,678,656 / 268,688 |
| 32 | 1 | 2.572 / 2.753 | 1.269 / 1.368 | 1.925 / 2.176 | 1.407 / 1.626 | 1,472,208 / 79,376 |
| 32 | 4 | 1.676 / 1.840 | 1.178 / 1.430 | 1.024 / 1.229 | 0.898 / 1.107 | 1,507,304 / 114,504 |

Crystal warm-cache p50 wins all 24 paired blocks in every cell. On 256
marks the timed collection count goes from 965 to 120 at one worker and
from 1,296 to 144 at four. On 32 marks it goes from 1,200 to 24 and from
1,019 to 48. Compared with cached ClickHouse SQL, Crystal p50 is 24.0%
lower at one worker and 22.3% higher at four on the 256-mark part. It is
9.8% lower and 31.2% higher on the 32-mark part, respectively.

Capture plus the first scan in a new process takes 4.330/4.549 ms before
and 4.392/4.704 ms after at one worker. Four workers take 3.320/3.730 ms
before and 3.276/3.736 ms after. Each cell has 48 observations with zero
prior snapshot scans. Median allocation in the first scan grows by 46–48
kB. Warm live-path allocation stays within 368 bytes per scan of the
baseline. Live p50 is 3.969 to 3.876 ms at one worker and 2.360 to 2.369
ms at four. The second live seed raises p95 across the arms, so the live
tail is inconclusive.

The separate callback-timing binary, with 160 checked scans per worker
count on the 256-mark part, measures a 1.083 ms callback median within a
1.514 ms scan at one worker and 1.237 ms within 1.327 ms at four. The
median within-scan callback share is 72.3% and 93.5%, respectively. This
includes reading each typed value and writing RowBinary in the ordering
fiber. Elapsed time outside that callback at four workers is 0.090 ms p50
and 0.229 ms p95. Worker progress overlaps the callback. A nested
`readRows` replay with the same materialization and checksum work is
still open.

| Evidence | SHA-256 |
| --- | --- |
| 256-mark warm samples | `c1a79d4130cf63cecb396ed0984cf3a2994b5b6fc90dd866dddc803d5465d4d2` |
| 32-mark warm samples | `ade39d1cebd46e26fd92ff79b5a17253c3a1e09a40c578cca79fbbf2b4bcdb67` |
| 256-mark first-scan samples | `71650a801aa90a399f64d5c17e491432b24a156ceba16eb90d72077c16a34dd8` |
| Callback timing at one and four workers | `fc3393d4d5f20310cd9e15ab6b5fff4c9533208b0ca2d28591f1b122aaaf9921` / `b390a92f78098758af719fe39015a2032fdf42346bde28a8a7d52b31ad9bb9a0` |
| Dense transport | `19a1b4490e80b41cff45b199dbc8c7de123345b05765adf8a8e75f1ecb0a773a` |
| 32-mark transport | `9e5f717df447e3b9f3399f6c78e53866a285545b6c5c4f44b74dabae41c97011` |
| Mixed LZ4 and ZSTD `data.bin` | `fd72a254275f3f27b2577ad29cbf469ff94b70299364cda7aa4dbd80b64c4b3b` |
| 32-part workspace fallback | `254b65739e87d62e05d7365488f9485c201b13c4c2b8bfd3d8dc67534a3900ae` |
| Resealed frame and retry | `bc14901efbbf9b06c44911dd8f056daf686c81c4bb16848652bc80e4225720fd` |

#### Writing nullable array RowBinary from the typed lanes

`CompactArrayNullableUInt64View::Row#write_row_binary(io)` appends one
`Array(Nullable(UInt64))` value. It writes the VarUInt length and packs up
to 32 cells at a time in a 288-byte stack buffer. A NULL emits one marker.
A present value emits its marker and eight existing little-endian bytes.
The row keeps the lane owner alive. The method uses the same checked row
bounds as `each` and leaves legacy row materialization lazy. The scan
still authenticates and decodes its selected frames before exposing a row.

The Release replay compares scalar `each` with the packed sink at
`756a1b4`. It writes the same key and array fields into a reused memory
buffer and compares all 1,231,487 RowBinary bytes after every timed read.
The 256- and 32-mark parts each have 8,192 rows from the
[fixed-row MRK4 replay](#live-nullable-pair-replay-on-clickhouse-26121439),
with `index_granularity` set to 32 and 256 respectively. ClickHouse
26.12.1.1524 on macOS arm64 reproduced all eleven file hashes for both
fixtures and passed `CHECK TABLE` before and after timing. The SQL arms
include server query execution and buffered RowBinary. With the decoded
cache disabled, the native log witnesses show 512 and 64 compressed
frames read at each worker count, respectively. With it enabled, the
warm queries hit every frame and decompress zero. `checksum_on_read=1`
is set on both SQL arms. Crystal keeps the existing touched-frame checks,
including on snapshot cache hits. Both sides use one or four actual
readers of the same marks. Crystal keeps default Boehm scheduling.

Each warm cell has 600 scored samples in 24 order-balanced blocks across
two seeds. p50 is the median and p95 is the nearest rank. The snapshot
columns exclude open and capture. Live scan timing starts after a fresh
table open. A direct nested ClickHouse `readRows` comparison remains open.

| Mode | Marks | Workers | Crystal scalar p50 / p95 (ms) | Crystal packed (ms) | ClickHouse SQL (ms) | ClickHouse SQL with decoded cache (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Snapshot | 256 | 1 | 1.482 / 1.835 | 0.697 / 1.062 | 2.511 / 2.864 | 1.992 / 2.320 |
| Snapshot | 256 | 4 | 1.347 / 1.677 | 0.526 / 0.896 | 1.198 / 1.656 | 1.134 / 1.721 |
| Snapshot | 32 | 1 | 1.276 / 1.517 | 0.503 / 0.552 | 1.957 / 2.231 | 1.423 / 1.723 |
| Snapshot | 32 | 4 | 1.184 / 1.450 | 0.405 / 0.671 | 1.026 / 1.214 | 0.903 / 1.069 |
| Live | 256 | 1 | 4.210 / 4.571 | 3.431 / 3.813 | 2.481 / 2.876 | 1.957 / 2.373 |
| Live | 256 | 4 | 2.364 / 2.719 | 1.708 / 2.082 | 1.190 / 1.534 | 1.143 / 1.596 |

The packed sink lowers p50 in all 24 paired blocks of each warm cell.
Median Boehm bytes change by at most 728 bytes per scan. The prepared
256-mark packed scan allocates 253,120 bytes at one worker and 269,032
bytes at four. It retains the baseline counts of 120 and 144 collections
across 600 samples. The 32-mark snapshot has the same collection counts
as its baseline too. The gain comes from fewer small writes and direct
byte copies inside the ordered callback. The live path remains 38% and
44% slower at p50 than its checksum-enabled SQL control with the decoded
cache off, respectively. Live open plus scan takes 4.081 / 4.587 ms at
one worker and 2.334 / 2.728 ms at four.

A separate first-scan campaign uses 48 new processes per cell with zero
prior Crystal scans. Capture plus the first scan goes from 4.359 / 4.623
to 3.668 / 3.908 ms at one worker and from 3.295 / 3.733 to 3.195 / 3.787
ms at four. First-scan p95 rises by 0.054 ms at four workers.
In that campaign, native SQL with its decoded cache off takes
2.713 / 3.101 ms and 1.430 / 1.723 ms at one and four readers.

| Evidence | SHA-256 |
| --- | --- |
| ClickHouse executable, build `B131F14A62F13FAEB35675E5733344A6` | `a9cd00490a8ac08f9400d9a3eac0f2a20229cc80d41a6d35bde419994cc0a055` |
| Ordered RowBinary oracle | `61e1f044c4eaf6fd67933532e9da10683651fd3ba26f58671ca6b331fd078a49` |
| Dense warm samples | `3b6e31b95e06cd482a7dcf00cf7d8bc6e179acf68977c35fbf7315c87c6a1121` |
| 32-mark warm samples | `46d7094099ee75cfc820a8ae7ee178061491dcdb5948d035ebbeff41d78d272d` |
| Dense first-scan samples | `3a41acac130eb456e3b5e84792ab307d8d0380ef6f97da7d918a4a663af19dc1` |
| Matched Crystal scan driver | `9310925f52110149b71e60c13f3db3bffeb4c8e2239c6b72fa3abc7f1667b314` |

#### Live nullable scan stages after packed RowBinary

A Release instrumentation replay at `70a8f44` uses the same dense
256-mark part, the packed sink, and the exact 1,231,487-byte RowBinary
oracle above. Each arm opens a fresh table per scan. Five fresh-process
groups alternate the baseline and profiled order at one and four workers.
There are four warmups and 20 scored scans per arm per group. All scored
runs emitted 256 batches and passed exact byte comparison. Default Boehm
settings remain in use.

| Workers | Baseline scan p50 / p95 (ms) | Profiled scan p50 / p95 (ms) | Baseline open + scan (ms) | Baseline allocated bytes p50 |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 3.562 / 3.814 | 3.642 / 3.807 | 4.256 / 4.544 | 1,726,920 |
| 4 | 1.804 / 2.158 | 1.785 / 2.127 | 2.396 / 2.727 | 1,728,384 |

| Instrumented stage | One worker p50 (ms) | Four workers p50 (ms) | Calls at one / four workers |
| --- | ---: | ---: | ---: |
| Live source lookup and stamp sampling | 0.844 | 1.662 | 514 / 517 |
| Full geometry validation | 0.486 | 0.022 | 512 / 1 |
| Touched-frame checksum | 0.143 | 0.156 | 512 / 512 |
| LZ4 | 0.854 | 1.014 | 512 / 512 |
| Nullable lane normalization | 0.064 | 0.072 | 256 / 256 |
| Nullable lane materialization | 0.056 | 0.076 | 256 / 256 |
| Ordered RowBinary callback | 0.357 | 0.360 | 256 / 256 |

The four-worker stage timings sum elapsed intervals over concurrent workers
and the caller. They do not add up to scan latency. The caller performs 261
source lookups or stamp reads at a median of 0.767 ms. This includes the
checks before delivering prefetched results. The serial route revisits
262,144 headers across its 512 geometry passes. The four-worker route
visits 512 at image admission. The timers cover nested intervals and
include time spent descheduled or paused in a measured interval.

The [matched native replay above](#writing-nullable-array-rowbinary-from-the-typed-lanes)
uses the same part and bytes. It estimates the native SQL gap separately
from the cost of profiling. The serial profile points to source checks,
geometry, and LZ4 as the largest measured stages. At four workers, the
caller-side source guard is the largest measured serial stage. Any reuse
of a live validation result must preserve the first failed read boundary,
including same-stamp file changes.

The sorted `filename<TAB>SHA-256<LF>` manifest over the 40 scored sample
and profiling logs has SHA-256
`2a6755b82725a558e50e61585e7e111f350a723c30754dd402c17ae06cc95dff`.

#### Eight-byte LZ4 matches at distance one

The dense 256-mark fixture has 20,196 eight-byte matches at distance one
in its nullable-array frames, and none in the key frames. The previous
byte is the complete period of each match. Read it once and fill exactly
eight destination bytes after the same distance and output bounds checks.
The ARM64 Release probe lowers the fill to a replicated byte load and one
eight-byte store. Both exact and padded readers retain their other copy
paths.

The raw decoder replay covers 512 frames and 1,457,231 decoded bytes.
In 24 alternating blocks with two repeats per arm, p50/p95 fell from
0.959 / 1.446 to 0.737 / 1.079 ms. Every block median improved. This timer
excludes checksum and result handling. Stock Crystal, the candidate, and
liblz4 produce identical output from all 512 checksummed frames. Guards
outside the destination, an aliased exact-output probe, and 5,016
malformed exact/padded cases preserve stock error and partial-write behavior.
The final source passes 118 Release execution-context and 80 serial focused
examples across the codec and compressed-mark paths.

The full scan replay compares `70a8f44` to the fill on the identical dense
and 32-mark parts used above. Each cell has 600 observations across 24
balanced blocks and two seeds. Default Boehm stays enabled and every scan
matches the ordered 1,231,487-byte RowBinary oracle. Pre- and post-run
ClickHouse 26.12.1.1524 witnesses pass `CHECK TABLE`, preserve all 11 part
file hashes, use the requested one and four active readers, and confirm
the frame counts. Uncached queries verify 512 or 64 frames. Warm decoded
cache queries record that many hits and zero misses or decoded frames.

| Marks | Route | Workers | Crystal before p50 / p95 (ms) | Crystal fill p50 / p95 (ms) | ClickHouse SQL p50 / p95 (ms) |
| ---: | --- | ---: | ---: | ---: | ---: |
| 256 | Live | 1 | 3.302 / 3.593 | 3.072 / 3.341 | 2.471 / 2.631 |
| 256 | Live | 4 | 1.612 / 1.947 | 1.566 / 1.946 | 1.187 / 1.387 |
| 256 | Warm snapshot | 1 | 0.685 / 1.023 | 0.687 / 1.018 | 1.947 / 2.009 |
| 256 | Warm snapshot | 4 | 0.484 / 0.840 | 0.492 / 0.823 | 1.096 / 1.190 |
| 32 | Live | 1 | 1.926 / 2.088 | 1.720 / 1.901 | 1.939 / 2.047 |
| 32 | Live | 4 | 1.142 / 1.287 | 1.093 / 1.246 | 1.021 / 1.123 |
| 32 | Warm snapshot | 1 | 0.500 / 0.546 | 0.504 / 0.558 | 1.425 / 1.484 |
| 32 | Warm snapshot | 4 | 0.407 / 0.642 | 0.412 / 0.653 | 0.891 / 0.953 |

The ClickHouse column includes buffered SQL and RowBinary. It uses the
decoded cache off for the live rows and warm for the snapshot rows. The
Crystal live timer begins after opening the selected table. With the fill,
dense open plus scan takes 3.725 / 4.069 ms at one worker and 2.186 / 2.519
ms at four. Dense snapshot capture including open takes 1.507 / 1.644 and
1.469 / 1.650 ms separately. No direct nested `readRows` timer is available
for this comparison.

Both seeds improve live p50 for each fixture and worker count. The dense
live block medians improve in 23 of 24 and 17 of 24 blocks at one and four
workers. The 32-mark live counts are 24 of 24 and 18 of 24. Median Boehm
allocation changes by at most 408 bytes on live scans. Warm snapshot p50
rises by 2–8 microseconds. The dense warm p95 declines by 5–17 microseconds,
and the 32-mark warm p95 rises by 11–12 microseconds. The change favors live
decoding on these fixtures and leaves the dense live gap to ClickHouse at
24.3% and 31.9% p50 for one and four workers. A different LZ4 match mix,
compiler target, or timer boundary requires a fresh replay.

| Replay evidence | SHA-256 |
| --- | --- |
| Fill patch against `70a8f44` and Release candidate executable | `2922ef3007faff79afb62c3fed83fcbc9ef759f3578fedd4d483a2c5e26fc19c`, `cd05055adfdfe0eccfb0d70bbb50a68568611c3fe5b6fca9b61966a7b2111ac8` |
| Dense LZ4 match census and raw decoder replay | `1ae24bbe5bcade82135c3b1e2192098e4ac428089627342dd6c2e0b415e47c24`, `efea64222d87e3e837789dd428e33656710ac9e5535471250450bc46da241c32` |
| Dense and 32-mark full scan sample tables | `304fa37f4a9f9e2660370d51d4b15b7bca0facdc87dfe794b3ed10e44d020359`, `ee8b0831c421926ba74292f2cd209e97ca41d7f1e374026afacc00d0f0ae54d0` |

#### Exact LZ4 token for two literals and a six-byte match

On the 256-mark Compact nullable-pair fixture above, 116,789 of the
174,032 match-bearing tokens are `0x22` with enough input and output to
enter the existing exact-output fast loop. The match is disjoint in
116,526 of those cases. Copy its two literals before loading the distance
and rejecting invalid offsets. For distance at least six, copy the six
match bytes as disjoint four- and two-byte writes. Distances one through
five use the standard repeated-copy path. The fast-loop bounds still
cover every read and write. Padded output and other tokens retain their
copy paths.

The raw replay times only LZ4 into preallocated buffers. All 512 dense and
64 control frames agree byte for byte with stock and liblz4. A synthetic
mixed-token control has 512 frames, 123,367 matches, the same decompressed
sizes as the dense part, and zero `0x22` tokens. The two real layouts use
24 balanced blocks and 48 observations per arm. The mixed control has 48
blocks and 96 observations per arm.

| Compressed frame set | Stock p50 / p95 (ms) | Candidate p50 / p95 (ms) |
| --- | ---: | ---: |
| 256-mark Compact | 0.709 / 0.818 | 0.457 / 0.526 |
| 32-mark Compact | 0.595 / 0.660 | 0.363 / 0.393 |
| Mixed tokens without `0x22` | 1.058 / 1.238 | 1.057 / 1.229 |

An independent 62,685-case differential checks stock error status,
exception type and message, complete destination and canary bytes, alias
layouts, and scalar expected successes. It crosses both fast-loop
margins and the distance-five/six boundary. This includes truncated
inputs and exact/padded destination handling.

The full live scan replay compares `0b00121` and this change on Apple M2 Max
with Crystal 1.22.3 and LLVM 23.1.6. Release builds use the same driver,
default Boehm, and isolated execution contexts. The two 8,192-row parts
store the same values with 256 and 32 positive marks. The regenerated
`data.bin` and `data.mrk4` match the previous fixture bytes. Both Crystal
arms open a fresh selected table and time the ordered scan and packed
RowBinary sink after open. Native ClickHouse 26.12.1.1548 uses an in-order
SQL scan into buffered RowBinary with checksum verification on and the
decoded cache off. Server-side elapsed time includes SQL planning and
output. Every invocation compares the same 1,231,487 bytes. Two independent
seeds permute cells and all six orders of the three arms, with 24 blocks
and 600 observations per arm per cell.

The pre- and post-run native witnesses read 8,192 rows, report 512 or 64
decoded frames (1,457,231 bytes in either layout), and show one or four
active readers. `CHECK TABLE` passes before and after. All 11 hashes in
each part remain unchanged. In a disposable copy, flipping only the
first checksum byte fails with checksum verification on and returns
the same RowBinary with it off. The matching nested storage-only
`readRows` timer is still open.

| Marks | Workers | Crystal before p50 / p95 (ms) | Crystal after p50 / p95 (ms) | ClickHouse SQL p50 / p95 (ms) | Crystal p50 / p95 latency delta vs ClickHouse |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 256 | 1 | 2.973 / 3.222 | 2.715 / 2.912 | 2.368 / 2.633 | +14.6% / +10.6% |
| 256 | 4 | 1.591 / 1.934 | 1.525 / 1.886 | 1.148 / 1.321 | +32.9% / +42.8% |
| 32 | 1 | 1.748 / 1.925 | 1.509 / 1.679 | 1.941 / 2.201 | −22.3% / −23.7% |
| 32 | 4 | 1.061 / 1.247 | 1.041 / 1.195 | 0.998 / 1.128 | +4.3% / +6.0% |

With 256 marks, both seeds lower Crystal p50 and p95 at both worker
counts. The candidate is lower at p50 in 24 of 24 paired blocks with one
worker and 21 of 24 with four. The 32-mark one-worker result improves in
all 24 blocks. On 32 marks with four workers, p50 changes in opposite
directions by seed and improves in 11 of 24 blocks. Both seeds lower p95.
The dense scan allocates 1,726,584 bytes at one worker and 1,727,368 bytes
at four, within 1,168 bytes of baseline. Boehm records 615 and 819 timed
collections over 600 scans, versus 613 and 820 before the change.
Untimed sampling observes four isolated group worker threads.

Include Crystal table open and the dense p50/p95 become 3.346 / 3.736 ms
with one worker and 2.288 / 2.565 ms with four. The 32-mark values become
2.054 / 2.401 ms and 1.642 / 1.927 ms, respectively. The 32-mark serial
advantage applies to the scan-after-open interval.

The focused release codec and transport suite passes 89 examples, and
the Compact execution-context suite passes 39, including late-frame
errors, ordered batch delivery, and invalidation after a callback changes
the mapped file. Refresh this replay when the token mix, compiler target,
integrity checks, or timing boundaries change.

| Replay evidence | SHA-256 |
| --- | --- |
| ClickHouse 26.12.1.1548 executable | `3987e1680d28eb26af203ba43d7e73f54b36d0bb007fdd3f212b560650b199b3` |
| Ordered RowBinary oracle | `61e1f044c4eaf6fd67933532e9da10683651fd3ba26f58671ca6b331fd078a49` |
| Dense and 32-mark raw samples | `850fe2bac96b690a056ce3b0c9146321b3a9f098bd9eaaa80d4d88386e410068`, `65d8c306e74ee70308f2f911de3267400a960b8a673093cb834227cb30757322` |
| Mixed-token raw sample windows | `0cdef4e99c1555187552859368b4226ca8a410b1b01e53a407cc36c4af4fc2b4`, `eb3eeb115de12036c70595c8da1c0c12b5550f569941bae0549ad69438a9ff09` |
| Full scan samples and native witnesses | `99249f6284e7cb940b46890e8488f18fc5e2665ecfdcd39b3ae1a36d39ec42fc`, `a78c4af7b54e720e1325735c0c12b3391f993d800a70cba1674f969a96138345` |
| Matched Crystal driver and candidate executable | `ab3b1ced1df5a10390b7777cd264d226cebd7b8f6d5d1620de5454a067403412`, `7cc373c34f9a37d75900274fa385e5ef5678aa6608a5854d85821036b1ec4090` |

## Falsifiers

- An ordered scan must match serial rows, batch coordinates, and batch size
  limits on mixed parts and when one part is split across workers.
- A callback failure or a worker failure must release outstanding buffers and
  join the workers. A subsequent scan of valid parts must still succeed.
- An ordinary `UInt64` Compact scan must build no additional frame index and
  map each accessed `data.bin` exactly once. Its workers must reuse the
  admitted column metadata. Aborting at an earlier part must close a later
  part's mapping even if an assigned worker never acquired it.
- An admitted parallel Wide scan must map each selected data file once per
  touched part, including when workers read disjoint mark ranges. A failed
  mapping open, a worker error, or a stopped callback must release every
  mapping opened by that scan.
- An admitted Wide `UInt64` scan must validate the complete mark range for
  every selected stream before exposing its first batch. A malformed frame
  visited at the mark boundary must fail before that callback, including
  when the first selected column has already decoded successfully.
- A nested Wide `UInt64` scan of the same table with the same worker count
  must leave the enclosing callback's slices writable and intact. Batch
  coordinates and column metadata must still identify the original batch
  after later callbacks and subsequent scans.
- The checked direct Wide runner must reuse the admitted columns, mark
  indexes, and data image, then close the image when the runner exits. Each
  scan must return the same selected rows and detect a data-frame checksum
  error introduced between scans on a disposable test part.
- Splitting Compact marks between workers must keep a cumulative per-part
  transport limit. For the shared `UInt64` path, file and header work is
  charged per mapping and selected range work accumulates across workers.
- The benchmark must reject an incorrect aggregate and changed part bytes.
  Worker probes confirm the Crystal execution contexts and record the number
  of ClickHouse threads that read rows at each `max_threads` setting.

Revert the parallel scan change to remove the opt-in path. Keep the sequential
reference timings as evidence for their pinned revision and runtime.
