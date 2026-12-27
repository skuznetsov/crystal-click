# Wide numeric reads into reusable buffers

[Results](#measured-results) · [All types in CSV](../benchmarks/mergetree_types/wide-direct.csv) ·
[Samples and build records](../benchmarks/mergetree_types/wide-direct.json.gz) · [Reproduce](#reproduce)

For repeated scans of a primitive numeric column, `read_numeric_mark_range_into`
lets the caller reuse one typed buffer. On Linux x86-64 with the 27.1
reference, reading 65,536 UInt64 values took **38.2 µs** at the median.
The existing API returning a fresh array took **80.6 µs** and the stock
C++ `readRows` control took **68.6 µs**. The result depends on who
provides the output memory. The C++ control starts with empty column
slots on every scan. These are direct reads from warm local Wide parts.
SQL query latency and Native TCP throughput are outside this comparison.

The [ownership follow-up](mergetree-wide-ownership.md) also supplies
a reusable output column to C++ and measures the effects of sink reuse
and initial heap size on the Crystal process.

## Choose the lifetime of the result

Use `reader.read_numeric_mark_range("v", 0, reader.mark_count, UInt64)`
for a new independent array. Keep it as long as you need. For a loop
that consumes each batch immediately, use the following example with
the path to a nonempty Wide part containing `v UInt64`.

```crystal
require "crystal-click"

readers = CrystalClick::WidePart.open_primitive_numeric_columns(
  ARGV[0], ["v"], verify_data_checksums: true)
raise "expected a primitive numeric column" unless readers
reader = readers.first
counts = reader.mark_row_counts
buffer = Slice(UInt64).new(counts.max.to_i)

counts.each_with_index do |rows, mark|
  batch = buffer[0, rows.to_i]
  reader.read_numeric_mark_range_into("v", mark, 1, batch)
  puts batch.first
end
```

The slice must be writable, exclusively available, separate from the
input and sized to the **exact** number of rows in the selected marks.
Marks start at zero. `Slice(T)` selects the precise column type. Both
signed and unsigned integers of 8, 16, 32 and 64 bits and Float32/64
are supported. The read is synchronous. The reader never keeps the
destination. Every view into `buffer` sees subsequent writes. Copy
any data that must survive reuse or give each concurrent reader its
own buffer. Discard the destination contents after an error. A later
frame can fail verification after earlier frames have been written.

The [benchmark](../benchmarks/mergetree_wide_direct.cr) reads **all**
marks in one call and reuses the destination across scans. For that
pattern allocate `Slice(UInt64).new(reader.row_count.to_i)` once and
pass `0, reader.mark_count` as the range. Reading one mark at a time,
as in the example, can decompress the same frame more than once.

## What changed

The previous reader decoded into scratch space and copied each selected
span into an array. Both APIs now decode complete checksummed LZ4 and
ZSTD frames directly into the selected output on little-endian hosts.
The destination is limited to the frame length and the remaining range.
The reader still checks offsets, alignment, byte counts and the final
mark. Partial frames, compound codecs, unchecked reads and big-endian
conversion keep a private workspace, allocated on demand. The performance
matrix uses LZ4. Separate correctness tests cover ZSTD and Delta plus
ZSTD. No big-endian hardware was measured.

## What the timings show

- **Scan including RowBinary.** Against the previous owned API, reuse
  reduced p50 in 80/80 cases and p95 in 79/80. It won 632 of 640
  process rounds by median. The exception at p95 was macOS, 27.1,
  65,536 Int64 values, where 93.5 µs rose to 148.5 µs. The new owned
  API reduced median allocation in all 80 cases and improved scan
  p50 in 70 and p95 in 65.
- **Read alone.** Reuse beat the C++ control at both p50 and p95
  in all 80 cases and in all 640 comparisons of process medians.
  The owned API beat C++ in 67 cases at p50 and 17 at p95. For the
  65,536-row UInt64 case with 27.1, the ratio of C++ to reuse median
  read time was 1.79× on Linux and 1.42× on macOS. Isolating the
  benefit of reuse in C++ requires a matching reusable column control.
- **Writer choice.** Adding the actual C++ RowBinary formatter to
  each read gave higher scan p50 and p95 than reuse in all 80 cases.
  With the C++ bulk serializer the counts were 80 and 77. For Linux
  27.1 UInt64 at 65,536 rows, scan p50 was 50.2 µs with reuse, 81.8 µs
  with C++ bulk and 231.4 µs with the formatter. See the [writer
  experiment](mergetree-wide-rowbinary.md#where-the-server-spends-time)
  for the work each path performs.
- **Full Crystal iteration.** Including open and a fresh sink, reuse
  improved p50 in 78 cases and p95 in 62 against the baseline. For
  the owned API the counts were 68 and 52. There is no equivalent
  full-iteration C++ measurement in this experiment.

### Where allocations and GC went

For Linux 27.1 UInt64 at 65,536 rows the median scan allocated
589,920 bytes before the change, 524,368 with a new array and **64**
with reuse. The 524,288-byte typed buffer was allocated once before
warmup. A fresh RowBinary sink of the same size on every iteration
brought the corresponding iteration medians to 1,129,744, 1,065,976
and **540,864** bytes. Even with reuse, 96 GC cycles occurred across
192 iterations and zero inside the timed scans in this case.

Across all 15,360 measured iterations per Crystal path, GC counters
advanced by 5,333 / 3,220 / 9 cycles inside scans and by
7,452 / 5,886 / 3,968 over the enclosing iterations (base / owned /
into). These are nested intervals. Do not add the two counts.
The 64-byte median inside every reuse case includes the cost of
measurement and runtime activity. It does not establish zero allocation.

On the shared Mac, the 27.1 UInt64 owned scan at 65,536 rows **regressed**
from 78.2 to 223.4 µs at p50 while the whole iteration improved from
420.6 to 378.2 µs. Scan GC counts rose from 0 to 120 and iteration
counts fell from 192 to 120. The timing boundary can change which
interval pays for collection. Counts alone cannot attribute each
latency change to GC. Keep both intervals when rechecking a new build.

## Method and scope

The [builder](../scripts/build_wide_direct.py) compiles one probe against
`86c52fa` (`base`), the current owned API (`owned`) and the same SDK
with the caller-supplied destination (`into`). Crystal 1.22.3 uses
`--release`. Only the probe selects the new API with `-Dwide_numeric_into`.
The [fourth executable](../benchmarks/clickhouse_read_rows/read_rows.cpp)
calls the unmodified MergeTree reader from pinned ClickHouse sources
(`cpp`). The [build table](mergetree-wide-rowbinary.md#builds-and-scope)
lists the exact source and server commits. The official server binaries
come from different commits in the same series. On each host the same
Crystal binaries run against both references. Variation between those
Crystal repeats cannot establish a ClickHouse version effect.

- **Hosts.** Linux x86-64 used an AMD EPYC 9R14 on c7a.16xlarge,
  fresh Clang 22.1.8 builds with jemalloc and logical CPU 8 for direct
  probes. The shared Apple M2 Max ran natively on macOS arm64 under
  normal scheduling, with the earlier uninstrumented Clang 23.1.8
  reference builds and the system allocator.
- **Data.** Ten numeric types × two Wide layouts by mark size × two
  reference series × two hosts give 80 comparisons. All paths use
  the [same compressible data](mergetree-wide-rowbinary.md#measurement-boundaries)
  and ordered RowBinary bytes from the previous study. Each part has
  one `pk UInt64` and one `v`. The small part has four 2,048-row
  marks, the large one a single 65,536-row mark. The compression frame
  limit is 65,536 **bytes**. The C++ probe calls `readRows` per mark
  and Crystal reads one contiguous range. Only the large case matches
  the number of calls. All direct runs use one reader, a warm OS cache
  and data checksums.
- **Timers.** Crystal scan time covers materialization plus one write
  into a pre-sized `IO::Memory`. Read time subtracts the nested write
  interval. The enclosing iteration starts before opening the part
  and includes shape checks, sink allocation and inner GC sampling.
  The final byte comparison is outside timing. Allocation and cycle
  counts are process-wide GC counter deltas. C++ times preparation
  separately. Read time includes preparing empty result slots, reading
  and checking the returned shape. The three C++ writers consume the
  same columns in all six orders. Combined scan quantiles use per-scan
  sums of read and the selected write.
- **Sampling.** The [runner](../scripts/benchmark_wide_direct.py) starts
  a fresh process per path in each of eight rounds. Four orders balance
  positions and adjacent pairs, then repeat. Each process discards six
  warmups and records 24 scans. This gives 192 samples per path and case,
  or 61,440 measured direct scans. p50 is the median and p95 uses nearest
  rank without trimming. Round wins compare within-round medians.
  Every scan must match the complete byte oracle. Every path must
  reject a damaged checksum and an altered oracle for every case.
- **Server control.** The [loopback probe](../scripts/mergetree_rowbinary_server.py)
  attaches copies of the parts to official 26.12.3.7 and 27.1.1.2425
  testing servers, verifies data and mark hashes, and alternates
  `SELECT v FROM … ORDER BY pk FORMAT RowBinary` with `FORMAT Null`.
  Two warmup pairs precede six measured pairs per case, 480 measured
  pairs in total. Queries use one thread, `max_block_size=8192` and the
  [same cache settings](mergetree-wide-rowbinary.md#measurement-boundaries).
  Row counts, bytes and complete responses are checked. This validates
  server compatibility. The direct timings exclude SQL and HTTP.

## Reproduce

To verify the saved runs against the previous fixtures and regenerate
the CSV and tables in memory, run the [reporter](../scripts/report_wide_direct.py)
at the measured checkout. Omit `--check-source` when checking historical
samples after a source change.

```sh
python3 -B scripts/report_wide_direct.py --check --check-source
python3 -B -m unittest discover -s scripts -p 'test_mergetree_types*.py'
```

For new measurements, use the [fixture and C++ build commands](mergetree-wide-rowbinary.md#reproduce)
to prepare both `build/wide/parts-<rows>` directories once on Linux and
copy them to the Mac. Build the two pinned `clickhouse-read-rows` binaries
under `build/wide/ch-<series>` on each host. Set `CH26` and `CH27` to
absolute paths to the matching official binaries. Execute the following
in Bash on each host, choosing an available Linux CPU if needed.

```bash
set -eo pipefail
root="$PWD/build/wide-direct-replay"
mkdir -p "$root/base" "$root/results"
git archive 86c52fa56e0342cf6bfd3a13db8156ce0a77c8e1 -- src shard.yml |
  tar xf - -C "$root/base"
python3 -B scripts/build_wide_direct.py --baseline-root "$root/base" \
  --output "$root/readers"
host=macos-arm64
pin=()
if [ "$(uname -s)" = Linux ]; then
  host=linux-x86_64
  pin=(taskset -c 8)
fi
for v in 27.1 26.12; do
  if [ "$v" = 26.12 ]; then
    server="$CH26"
    version=26.12.3.7
  else
    server="$CH27"
    version=27.1.1.2425
  fi
  for n in 65536 8192; do
    id="$host-$v-$n"
    fixtures="$PWD/build/wide/parts-$n"
    python3 -B scripts/mergetree_rowbinary_server.py \
      --expect-host "$host" --clickhouse "$server" --expect-version "$version" \
      --fixtures "$fixtures" --output "$root/results/http-$id.json" \
      --warmups 2 --samples 6
    "${pin[@]}" python3 -B scripts/benchmark_wide_direct.py \
      --source "$v" --fixtures "$fixtures" --build-dir "$root/readers" \
      --cpp "$PWD/build/wide/ch-$v/read_rows/clickhouse-read-rows" \
      --output "$root/results/direct-$id.json" --rounds 8 --samples 24 --warmups 6
  done
done
```

Collect all 16 JSON files from both hosts in a single fresh directory.
In a separate checkout, `python3 -B scripts/report_wide_direct.py --import-dir DIR`
checks identities, controls, ordering and nested measurements, then
replaces the archive, CSV and tables below. Review the narrative and
host descriptions separately when publishing new measurements.

## Measured results

Each count is the number of types out of ten with a lower p50 / p95.
The first three comparisons use the previous owned SDK as baseline.
The last two compare read time alone against C++.

| Host | Series | Rows | Owned scan | Reuse scan | Reuse iteration | Owned vs C++ read | Reuse vs C++ read |
|---|---|---:|---:|---:|---:|---:|---:|
| linux-x86_64 | 26.12 | 8,192 | 8 / 9 | 10 / 10 | 10 / 7 | 10 / 5 | 10 / 10 |
| linux-x86_64 | 26.12 | 65,536 | 8 / 9 | 10 / 10 | 10 / 7 | 5 / 1 | 10 / 10 |
| linux-x86_64 | 27.1 | 8,192 | 8 / 9 | 10 / 10 | 10 / 7 | 10 / 4 | 10 / 10 |
| linux-x86_64 | 27.1 | 65,536 | 9 / 7 | 10 / 10 | 10 / 7 | 4 / 1 | 10 / 10 |
| macos-arm64 | 26.12 | 8,192 | 9 / 8 | 10 / 10 | 10 / 7 | 10 / 2 | 10 / 10 |
| macos-arm64 | 26.12 | 65,536 | 9 / 7 | 10 / 10 | 10 / 10 | 9 / 2 | 10 / 10 |
| macos-arm64 | 27.1 | 8,192 | 10 / 9 | 10 / 10 | 8 / 8 | 10 / 1 | 10 / 10 |
| macos-arm64 | 27.1 | 65,536 | 9 / 7 | 10 / 9 | 10 / 9 | 9 / 1 | 10 / 10 |

### UInt64 at 65,536 rows

Times are p50 / p95 in microseconds. GC columns count cycles across 192 scans.
The iteration also includes opening the part and allocating a fresh sink.

| Host | Series | Path | Read | Scan | Iteration | Scan bytes p50 | Scan GC | Iteration GC |
|---|---|---|---:|---:|---:|---:|---:|---:|
| linux-x86_64 | 26.12 | base | 352.6 / 501.2 | 364.9 / 513.6 | 581.0 / 648.3 | 589,920 | 160 | 176 |
| linux-x86_64 | 26.12 | owned | 81.0 / 487.3 | 92.6 / 500.8 | 441.6 / 632.6 | 524,368 | 104 | 148 |
| linux-x86_64 | 26.12 | into | 38.1 / 52.6 | 50.4 / 65.4 | 200.2 / 616.5 | 64 | 0 | 92 |
| linux-x86_64 | 26.12 | cpp | 79.5 / 94.3 | 500.0 / 538.7 | — | — | — | — |
| linux-x86_64 | 27.1 | base | 422.2 / 505.0 | 434.1 / 517.1 | 569.2 / 647.6 | 589,920 | 176 | 184 |
| linux-x86_64 | 27.1 | owned | 80.6 / 488.3 | 92.3 / 501.0 | 230.1 / 642.0 | 524,368 | 112 | 152 |
| linux-x86_64 | 27.1 | into | 38.2 / 43.7 | 50.2 / 56.4 | 203.0 / 628.5 | 64 | 0 | 96 |
| linux-x86_64 | 27.1 | cpp | 68.6 / 82.3 | 231.4 / 252.5 | — | — | — | — |
| macos-arm64 | 26.12 | base | 66.9 / 80.5 | 76.0 / 95.5 | 414.7 / 489.4 | 589,920 | 0 | 192 |
| macos-arm64 | 26.12 | owned | 119.8 / 284.7 | 131.9 / 295.5 | 296.9 / 440.3 | 524,368 | 96 | 96 |
| macos-arm64 | 26.12 | into | 39.9 / 61.0 | 49.0 / 72.7 | 259.7 / 447.2 | 64 | 0 | 96 |
| macos-arm64 | 26.12 | cpp | 63.9 / 81.9 | 376.1 / 399.5 | — | — | — | — |
| macos-arm64 | 27.1 | base | 66.6 / 82.2 | 78.2 / 95.2 | 420.6 / 496.2 | 589,920 | 0 | 192 |
| macos-arm64 | 27.1 | owned | 214.1 / 291.3 | 223.4 / 299.3 | 378.2 / 453.5 | 524,368 | 120 | 120 |
| macos-arm64 | 27.1 | into | 43.1 / 61.7 | 52.1 / 72.9 | 385.4 / 461.4 | 64 | 0 | 120 |
| macos-arm64 | 27.1 | cpp | 61.0 / 66.5 | 200.5 / 207.1 | — | — | — | — |
