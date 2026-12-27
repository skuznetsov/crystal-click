# Wide output ownership and GC

[Measured results](#measured-results) · [All types in CSV](../benchmarks/mergetree_types/wide-ownership.csv) ·
[Raw samples](../benchmarks/mergetree_types/wide-ownership.json.gz) · [Reproduce](#reproduce)

**Output allocation explains only part of the gap.** On Linux x86-64
with the 27.1 reference, one checked 65,536-row UInt64 scan into
reusable storage took **51.3 µs** at p50 in CrystalClick and **80.0 µs**
in ClickHouse C++ using its bulk serializer. The C++ RowBinary formatter
brought the latter to **229.7 µs**. Both sides reused their typed
destination and wrote into fresh, pre-sized sinks. These direct Wide
reads from a warm local part exclude opening the part, SQL execution
and network transport.

For the **read alone**, CrystalClick took **39.3 µs** with a supplied
slice and **87.7 µs** with a new independent array. C++ took **66.9 µs**
with a supplied column and **68.3 µs** with an empty slot. The choice
of API changes which reader has the lower median.

The [phase measurements](mergetree-wide-phases.md) revisit the 27.6 µs
difference with the same ordinary binaries. They also show which reader
loads marks inside the timed interval and how much the probes cost.

## Keep an independent array and reuse the sink

If each result must remain valid after the next read, keep the array
returned by `read_numeric_mark_range`. Each UInt64 array in this study
owns 512 KiB of values. Reusing the separate `IO::Memory` removes a
second payload-sized allocation from the loop. For a little-endian
machine and a nonempty Wide part containing `v UInt64`, the following
example writes one RowBinary batch per mark to standard output.

```crystal
require "crystal-click"

readers = CrystalClick::WidePart.open_primitive_numeric_columns(
  ARGV[0], ["v"], verify_data_checksums: true)
raise "expected a primitive numeric column" unless readers
reader = readers.first
sink = IO::Memory.new(reader.mark_row_counts.max.to_i * sizeof(UInt64))
reader.mark_count.times do |mark|
  values = reader.read_numeric_mark_range("v", mark, 1, UInt64)
  sink.clear
  sink.write(values.to_unsafe.to_slice(values.size).to_unsafe_bytes)
  STDOUT.write(sink.to_slice)
end
```

The array remains independent. The bytes from `sink.to_slice` borrow
the sink and can change on its next write. Finish consuming them before
reuse, or copy them if they escape. Give concurrent writers separate
sinks. For a synchronous destination, `STDOUT.write` can also accept the
array's byte view directly. The benchmark keeps the memory write so
both implementations produce a complete RowBinary buffer. If you can
consume the values immediately, [reuse the typed slice too](mergetree-wide-direct.md#choose-the-lifetime-of-the-result).

## What changed for the ordinary array API

The SDK is identical to the [previous study](mergetree-wide-direct.md).
There is no automatic pool of returned arrays and no global GC setting
in the library. Two independent choices in the calling process matter.

- **Reuse just the sink.** Across 40 cases this reduced median iteration
  allocation in all 40 and median CPU per iteration in 37. Iteration
  p95 improved in 35 cases, yet scan p95 improved in only 10. With
  27.1 on the Mac, UInt64 collections inside the scan rose from 16 to
  100 while collections over the enclosing iterations fell from 192 to
  100. The scan timer alone misses work moved across its boundary.
- **Give this process a larger initial heap.** The benchmark sets
  `GC_INITIAL_HEAP_SIZE=16777216` before starting selected Crystal
  processes and checks the observed initial GC heap. With both sink
  reuse and this 16 MiB setting, cycles over 15,360 measured iterations
  fell from **9,562 to 288**. Median CPU per iteration fell in 39/40
  cases. Whole-iteration p50 fell in 31/40 and p95 in 38/40.
  The two p95 regressions were UInt8 on macOS, from 436.8 to 528.2 µs
  with 26.12 and 467.3 to 521.3 µs with 27.1. CPU rose for Int16
  on macOS with 27.1. The larger heap trades memory for less frequent
  collection. Check your own process under sustained load before using
  it. It affects every allocation in that process.

For Linux 27.1 UInt64, keeping independent arrays and combining the two
choices cut median iteration allocation from **1,063,856 to 538,736
bytes**. Median CPU per iteration fell from **533.3 to 291.6 µs**.
Whole-iteration p50 / p95 went from **599.1 / 623.4** to **189.3 /
450.0 µs**. Heap size alone gave a lower CPU median of 264.2 µs but
raised iteration p95 to 664.2 µs. With both reusable buffers and the
default heap, a different lifetime contract, the iteration allocated
14,008 bytes at p50 and the GC counter did not advance in 384 measured
iterations of this case. Other types did collect.

## How much does column reuse buy in C++?

The previous comparison supplied a typed slice only to CrystalClick.
The new [C++ harness](../benchmarks/clickhouse_read_rows/read_rows.cpp)
accepts `--matrix-reuse-column 1` alongside `--matrix-write-compare 1`
for one complete Wide mark, one reader and a plain numeric column.
It reserves the actual ClickHouse column before warmup. It resets its
logical length inside the read interval and passes the empty column
through the standard `readRows` interface. The same executable supplies
an empty result slot for the control.

The harness checks exclusive ownership, the column object and data
addresses, logical row counts, capacity and allocated storage. It
reclaims the column only after all three writers finish and the block
holds the sole reference. A change of backing store, unexpected alias
or wrong output aborts the run. The runner validates every witness,
including warmups, and records one identical witness per process.
Stable output capacity says nothing about temporary allocations inside
the reader. This experiment did not count C++ allocator calls.

- C++ reuse lowered read p50 in 28/40 cases and 208/320 process
  rounds. The median across cases of the reused-to-fresh p50 ratio
  was **0.989**. The small difference varied in sign. Reusing the
  column alone did not account for the remaining read gap.
- With typed output reused on both sides, CrystalClick's read and
  its scan including the memory write each had a lower pooled p50 in
  **40/40** cases and in **318/320** comparisons of round medians
  against C++ read and read plus bulk serialization respectively.
  Both pooled p95 counts were **38/40**. On macOS the exceptions
  were Int16 with 26.12 and Int64 with 27.1. Scan p95 was 87.5 vs
  72.0 µs and 184.3 vs 114.5 µs respectively.
- With **fresh** typed outputs, CrystalClick's read p50 was lower in
  28/40 cases and p95 in 9/40. It lost all 20 Linux p95 comparisons.
  The default owned path still has a substantial tail.

The separate [ClickHouse investigation](CLICKHOUSE_SERVER_PERFORMANCE.md)
covers implications for the server. A downstream pipeline that retains
a previous block cannot blindly reset its column.

## Method and scope

The 2026-12-27 campaign uses the [pinned builds and fixtures](mergetree-wide-rowbinary.md#builds-and-scope)
from the earlier experiments. Linux used an AMD EPYC 9R14, Clang 22
and jemalloc, with logical CPU 8 for direct processes and CPUs 8–9
for loopback. The shared Mac used a native Apple M2 Max, Clang 23
and the system allocator with normal scheduling. Its tails include
host contention. Both hosts used Crystal 1.22.3 with `--release`.
Each host ran one Crystal binary with both C++ series. Differences
between Crystal repeats cannot establish a version effect.

Each of the ten plain numeric types has one compressible LZ4 Wide
part with one 65,536-row mark. Both readers make one call, check
compressed frames and verify the entire ordered result against the
same oracle on every scan. The [runner](../scripts/benchmark_wide_ownership.py)
compares part and oracle hashes and rejects each path unless it fails
on both corrupted checksums and an altered oracle. The test exercises
short-lived batches. It does not model a queue of retained results,
cold I/O, multiple readers, or sustained memory pressure.

| Path | Typed result | RowBinary sink | Initial GC heap |
|---|---|---|---|
| `owned` | New array | New | Runtime default |
| `owned_sink` | New array | Cleared and reused | Runtime default |
| `owned_heap` | New array | New | 16 MiB |
| `owned_sink_heap` | New array | Cleared and reused | 16 MiB |
| `into` | Reused slice | New | Runtime default |
| `into_sink` | Reused slice | Cleared and reused | Runtime default |
| `cpp` | Empty slot | New per writer | — |
| `cpp_reuse` | Reused column | New per writer | — |

- **Wall time.** The [Crystal probe](../benchmarks/mergetree_wide_ownership.cr)
  opens a checked reader every iteration, then allocates or clears the
  sink. The scan covers materialization and the write. Read time
  subtracts the nested write interval. The enclosing iteration includes
  open, sink setup and inner counter sampling. Verification follows it.
  C++ prepares the reader separately, times result slots, reset,
  `readRows` and shape checks together, then rotates all six writer
  orders. Add read and selected write times **per scan** before taking
  quantiles. The column ownership checks around these intervals and
  sink construction are outside the C++ scan. There is no C++ full
  iteration measurement.
- **CPU and GC.** Crystal user plus system CPU from `Process.times`
  includes the timed iterations, checks, counters and bookkeeping.
  Warmups, startup and JSON output are excluded. Divide by 48 within
  each process, then take the median of eight process averages.
  Allocation and collection counts are process-wide counter deltas.
  Scan and iteration measurements overlap. Never add them. A cycle
  count does not measure pause duration. The largest sampled GC heap
  does not measure peak resident memory.
- **Sampling.** Eight fresh processes per path and case each run
  12 warmups and 48 measured scans, giving 384 samples per path,
  122,880 measured direct scans and 640 negative controls overall.
  A Williams design balances process position and ordered neighbors.
  p50 is the median, p95 is nearest rank, and there is no trimming.
  The headline case counts pool 384 samples per path. The first two
  tables below count a type only when a path wins at least five of
  eight rounds at that percentile.
- **Server control.** The [loopback script](../scripts/mergetree_rowbinary_server.py)
  attached copies of the same parts to official 26.12.3.7 and
  27.1.1.2425 testing binaries. Each case alternated ordered RowBinary
  and Null queries on one thread with `max_block_size=8192`. Two
  warmup pairs preceded six measured pairs, 240 measured pairs total.
  The script checked hashes, row counts and full RowBinary responses.
  These SQL requests exercise compatibility separately from the
  direct C++ controls. The server binaries contain no project patches.

## Reproduce

From the measured checkout, replay the archive and check the source
fingerprints. Omit `--check-source` to check historical evidence after
the measured sources change.

```sh
python3 -B scripts/report_wide_ownership.py --check --check-source
python3 -B -m unittest discover -s scripts -p 'test_mergetree_types*.py'
```

For a new run, follow the [fixture and reference build instructions](mergetree-wide-rowbinary.md#reproduce)
for `build/wide/parts-65536` and both `build/wide/ch-<series>` trees.
Build the current harness, including the new flag. Prepare the parts
once with 26.12.3.7 and use identical copies on both hosts. Set `CH26`
and `CH27` to absolute paths to the official executables. Run the
following in Bash on each host, adapting Linux affinity as needed.

```bash
set -eo pipefail
root="$PWD/build/ownership-replay"
fixtures="$PWD/build/wide/parts-65536"
mkdir -p "$root/results"
python3 -B scripts/benchmark_wide_ownership.py build --build-dir "$root/readers"
host=macos-arm64
pin=()
http=()
if [ "$(uname -s)" = Linux ]; then
  host=linux-x86_64
  pin=(taskset -c 8)
  http=(taskset -c 8,9)
fi
for v in 26.12 27.1; do
  if [ "$v" = 26.12 ]; then
    server="$CH26"
    version=26.12.3.7
  else
    server="$CH27"
    version=27.1.1.2425
  fi
  id="$host-$v-65536"
  "${http[@]}" python3 -B scripts/mergetree_rowbinary_server.py \
    --expect-host "$host" --clickhouse "$server" --expect-version "$version" \
    --fixtures "$fixtures" --output "$root/results/http-$id.json" --warmups 2 --samples 6
  "${pin[@]}" python3 -B scripts/benchmark_wide_ownership.py run \
    --source "$v" --expect-host "$host" --fixtures "$fixtures" \
    --build-dir "$root/readers" --cpp "$PWD/build/wide/ch-$v/read_rows/clickhouse-read-rows" \
    --output "$root/results/direct-$id.json"
done
```

Collect the eight JSON files in one directory. In a separate checkout,
`python3 -B scripts/report_wide_ownership.py --import-dir DIR` validates
them and replaces the archive, CSV and generated tables. Recheck the
narrative separately. For the optional live C++ tests, set
`S9_CLICKHOUSE` to the 26.12.3.7 generator, `S9_CPP` to the corresponding
harness and `S9_SOURCE` to its series. Repeat with the 27.1 harness and
`S9_SOURCE=27.1` using the same generator. The earlier cross-reader
integration test also needs `S9_CRYSTAL` pointing to the generic
`mergetree_types.cr` executable.

## Measured results

Each cell counts types where the left path won at least five of eight paired rounds.
Counts show p50 / p95 wins out of ten types.
Matching scans include read and output writing for both paths.

| Host | Series | Rows | C++ reuse vs fresh read | Into read vs C++ reuse | Into vs C++ reuse + formatter | Into vs C++ reuse + bulk |
|---|---|---:|---:|---:|---:|---:|
| linux-x86_64 | 26.12 | 65,536 | 9 / 3 | 10 / 10 | 10 / 10 | 10 / 10 |
| linux-x86_64 | 27.1 | 65,536 | 8 / 4 | 10 / 10 | 10 / 10 | 10 / 10 |
| macos-arm64 | 26.12 | 65,536 | 5 / 3 | 10 / 9 | 10 / 10 | 10 / 8 |
| macos-arm64 | 27.1 | 65,536 | 4 / 4 | 10 / 9 | 10 / 10 | 10 / 9 |

### Iteration wins

The baseline is owned except in the last column, which compares into_sink with into.
Each count shows types with lower iteration time in at least five paired rounds.
Counts show p50 / p95 wins out of ten types.

| Host | Series | Rows | Owned sink | Owned heap | Sink and heap | Into | Into sink | Into sink vs into |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| linux-x86_64 | 26.12 | 65,536 | 10 / 8 | 6 / 7 | 6 / 10 | 10 / 9 | 10 / 6 | 7 / 6 |
| linux-x86_64 | 27.1 | 65,536 | 10 / 9 | 6 / 7 | 6 / 10 | 10 / 9 | 10 / 6 | 7 / 7 |
| macos-arm64 | 26.12 | 65,536 | 9 / 8 | 6 / 10 | 9 / 10 | 7 / 5 | 10 / 7 | 10 / 8 |
| macos-arm64 | 27.1 | 65,536 | 7 / 6 | 9 / 8 | 8 / 8 | 6 / 7 | 9 / 8 | 9 / 7 |

### UInt64 at 65,536 rows

Times are p50 / p95 in microseconds. Allocation and iteration bytes are per sample.
GC counts cover all 384 measured scans. CPU is median process CPU per iteration.
Heap is the highest observed size across the measured samples.

| Host | Series | Path | Read | Scan | Iteration | Scan bytes | Iteration bytes | Scan GC | Iteration GC | Max heap | CPU per iteration |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| linux-x86_64 | 26.12 | owned | 94.5 / 478.9 | 106.3 / 491.1 | 595.7 / 624.1 | 524,368 / 524,368 | 1,063,744 / 1,072,928 | 240 | 384 | 4,079,616 | 537.6 |
| linux-x86_64 | 26.12 | owned_sink | 80.3 / 480.7 | 91.6 / 492.7 | 208.6 / 610.3 | 525,544 / 527,056 | 539,792 / 544,864 | 192 | 192 | 2,330,624 | 352.5 |
| linux-x86_64 | 26.12 | owned_heap | 46.1 / 271.6 | 63.2 / 514.5 | 184.1 / 659.5 | 524,368 / 527,568 | 1,064,240 / 1,074,432 | 6 | 32 | 16,777,216 | 264.8 |
| linux-x86_64 | 26.12 | owned_sink_heap | 48.7 / 305.2 | 60.4 / 317.1 | 188.0 / 457.7 | 524,368 / 528,448 | 538,656 / 549,136 | 16 | 16 | 16,777,216 | 288.4 |
| linux-x86_64 | 26.12 | into | 38.5 / 44.5 | 50.7 / 58.5 | 204.8 / 605.8 | 64 / 2,624 | 540,192 / 546,320 | 0 | 192 | 4,132,864 | 345.5 |
| linux-x86_64 | 26.12 | into_sink | 37.0 / 48.1 | 48.6 / 61.9 | 177.0 / 200.0 | 64 / 4,144 | 14,008 / 25,488 | 0 | 0 | 2,789,376 | 191.2 |
| linux-x86_64 | 26.12 | cpp | 78.8 / 94.4 | formatter 542.4 / 562.6, bulk 91.8 / 107.5 | — | — | — | — | — | — | — |
| linux-x86_64 | 26.12 | cpp_reuse | 78.5 / 94.4 | formatter 541.5 / 563.6, bulk 91.6 / 107.7 | — | — | — | — | — | — | — |
| linux-x86_64 | 27.1 | owned | 87.7 / 479.9 | 101.7 / 491.9 | 599.1 / 623.4 | 524,368 / 524,368 | 1,063,856 / 1,072,848 | 240 | 384 | 4,132,864 | 533.3 |
| linux-x86_64 | 27.1 | owned_sink | 80.2 / 489.8 | 91.6 / 501.5 | 210.3 / 622.3 | 524,368 / 527,056 | 539,808 / 548,896 | 192 | 192 | 2,383,872 | 356.5 |
| linux-x86_64 | 27.1 | owned_heap | 46.0 / 271.0 | 62.2 / 516.5 | 184.4 / 664.2 | 524,368 / 528,112 | 1,064,200 / 1,074,640 | 4 | 32 | 16,777,216 | 264.2 |
| linux-x86_64 | 27.1 | owned_sink_heap | 48.9 / 300.6 | 60.5 / 312.4 | 189.3 / 450.0 | 524,368 / 528,448 | 538,736 / 551,536 | 16 | 16 | 16,777,216 | 291.6 |
| linux-x86_64 | 27.1 | into | 39.3 / 45.0 | 51.3 / 58.8 | 203.4 / 615.1 | 64 / 2,624 | 540,336 / 546,880 | 0 | 192 | 4,132,864 | 360.0 |
| linux-x86_64 | 27.1 | into_sink | 37.2 / 43.5 | 49.0 / 56.1 | 179.4 / 203.7 | 64 / 4,144 | 14,008 / 25,488 | 0 | 0 | 2,789,376 | 193.3 |
| linux-x86_64 | 27.1 | cpp | 68.3 / 83.2 | formatter 231.4 / 251.7, bulk 81.3 / 96.6 | — | — | — | — | — | — | — |
| linux-x86_64 | 27.1 | cpp_reuse | 66.9 / 79.1 | formatter 229.7 / 247.5, bulk 80.0 / 93.6 | — | — | — | — | — | — | — |
| macos-arm64 | 26.12 | owned | 50.8 / 206.6 | 60.6 / 225.5 | 314.4 / 833.5 | 524,368 / 524,368 | 1,065,408 / 1,071,344 | 12 | 240 | 4,308,992 | 447.5 |
| macos-arm64 | 26.12 | owned_sink | 48.2 / 295.5 | 57.1 / 303.7 | 237.1 / 570.8 | 524,368 / 527,712 | 541,424 / 548,880 | 96 | 96 | 4,014,080 | 373.9 |
| macos-arm64 | 26.12 | owned_heap | 46.8 / 246.1 | 59.2 / 259.8 | 226.1 / 473.0 | 524,368 / 528,304 | 1,064,048 / 1,077,792 | 32 | 32 | 16,777,216 | 298.1 |
| macos-arm64 | 26.12 | owned_sink_heap | 66.1 / 179.0 | 74.9 / 193.5 | 232.2 / 506.2 | 524,368 / 526,288 | 540,224 / 552,848 | 16 | 16 | 16,777,216 | 285.5 |
| macos-arm64 | 26.12 | into | 41.5 / 125.7 | 51.4 / 159.0 | 240.6 / 740.5 | 64 / 304 | 539,824 / 551,856 | 0 | 136 | 4,014,080 | 456.8 |
| macos-arm64 | 26.12 | into_sink | 40.4 / 110.3 | 49.2 / 126.8 | 209.1 / 629.8 | 64 / 4,144 | 16,672 / 31,104 | 0 | 0 | 2,834,432 | 240.1 |
| macos-arm64 | 26.12 | cpp | 70.9 / 114.2 | formatter 395.4 / 539.7, bulk 79.6 / 125.5 | — | — | — | — | — | — | — |
| macos-arm64 | 26.12 | cpp_reuse | 70.8 / 232.3 | formatter 395.4 / 817.4, bulk 79.5 / 266.0 | — | — | — | — | — | — | — |
| macos-arm64 | 27.1 | owned | 48.0 / 156.3 | 58.4 / 174.5 | 257.8 / 836.2 | 524,368 / 524,416 | 1,065,536 / 1,070,128 | 16 | 192 | 4,308,992 | 335.3 |
| macos-arm64 | 27.1 | owned_sink | 50.0 / 321.3 | 59.3 / 334.8 | 239.9 / 1,057.9 | 524,368 / 527,712 | 541,360 / 548,880 | 100 | 100 | 4,014,080 | 331.9 |
| macos-arm64 | 27.1 | owned_heap | 49.9 / 237.6 | 65.8 / 285.7 | 237.4 / 989.5 | 524,368 / 528,304 | 1,064,048 / 1,077,984 | 32 | 32 | 16,777,216 | 287.5 |
| macos-arm64 | 27.1 | owned_sink_heap | 75.5 / 189.9 | 84.3 / 198.4 | 242.3 / 545.9 | 524,368 / 527,696 | 540,248 / 552,896 | 16 | 16 | 16,777,216 | 284.1 |
| macos-arm64 | 27.1 | into | 43.6 / 125.5 | 54.3 / 149.8 | 258.0 / 883.5 | 64 / 64 | 539,184 / 553,584 | 0 | 128 | 3,915,776 | 353.7 |
| macos-arm64 | 27.1 | into_sink | 41.5 / 119.2 | 50.2 / 141.3 | 216.2 / 773.9 | 64 / 4,144 | 16,688 / 31,104 | 0 | 0 | 2,834,432 | 285.0 |
| macos-arm64 | 27.1 | cpp | 69.5 / 292.9 | formatter 209.6 / 741.5, bulk 78.0 / 313.7 | — | — | — | — | — | — | — |
| macos-arm64 | 27.1 | cpp_reuse | 68.1 / 275.2 | formatter 209.5 / 593.2, bulk 76.6 / 291.5 | — | — | — | — | — | — | — |

### Matching scan comparison

Into and C++ reuse scans include read and output writing.
Times are p50 / p95 in microseconds and wins count paired rounds out of eight.

| Host | Series | Into scan | C++ reuse formatter scan | C++ reuse bulk scan | Into wins vs bulk p50 / p95 |
|---|---|---:|---:|---:|---:|
| linux-x86_64 | 26.12 | 50.7 / 58.5 | 541.5 / 563.6 | 91.6 / 107.7 | 8 / 8 |
| linux-x86_64 | 27.1 | 51.3 / 58.8 | 229.7 / 247.5 | 80.0 / 93.6 | 8 / 8 |
| macos-arm64 | 26.12 | 51.4 / 159.0 | 395.4 / 817.4 | 79.5 / 266.0 | 7 / 7 |
| macos-arm64 | 27.1 | 54.3 / 149.8 | 209.5 / 593.2 | 76.6 / 291.5 | 8 / 5 |
