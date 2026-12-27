# Wide reads and RowBinary costs

How much time does CrystalClick spend materializing a numeric column? How
much does ClickHouse spend writing it? This follow-up to the [S9 type
matrix](mergetree-types.md) times those operations separately, then checks
the results against real servers on both native architectures.

[Results](#measured-results) · [Per-type CSV](../benchmarks/mergetree_types/wide-rowbinary.csv) ·
[Raw samples and build records](../benchmarks/mergetree_types/wide-rowbinary.json.gz) ·
[Reproduce](#reproduce)

See [Wide numeric reads into reusable buffers](mergetree-wide-direct.md)
for the next experiment, including direct frame decoding and GC costs
outside the timed scan. The numbers below describe the earlier builds.

## Findings

Across 80 matched cases the typed scan improved in **80 at p50 and 77 at
p95**. The generic scan improved in **79 at p50 and 63 at p95**. Both
allocated fewer bytes at the median in every case. The typed scan was
faster than C++ read plus the actual formatter at p50 in all 80 cases.
That ranking includes two different output implementations. Read-only
results depend on type, host and mark geometry.

- **Linux, 27.1 series.** At 65,536 rows the median of ten typed scan
  speedups was 7.73×. For UInt64 the scan fell from 789.3 to 99.0 µs.
  The read alone still took 87.7 µs against 69.0 µs in ClickHouse. Only
  the 8- and 16-bit typed reads beat `readRows` at this size. At 8,192
  rows all ten typed reads were faster. The C++ control calls `readRows`
  four times there while Crystal reads one range.
- **Generic tail.** In the same large Linux run the median speedup was
  1.27× and the median allocation across types fell from 217.1 to
  205.1 bytes/row. Int32, Int64 and Float32 regressed at p95. Int32
  improved from 4.06 to 3.29 ms at p50 but rose from 5.52 to 8.52 ms
  at p95. Scans recorded 20 → 59 GC cycles in total for that type.
  Both Int32 and Float32 also regressed at p95 in the 26.12 repeat,
  where UInt32 lost about 3% at p50. GC counts alone cannot establish
  the cause of a slow scan.
- **macOS, 27.1 series.** At 65,536 rows the median speedup was 3.23×
  typed and 1.27× generic. The typed path won 59 of 60 process rounds.
  Int32 typed and Int16 generic had worse p95. At 8,192 rows the generic
  median gain was only 1.07×. Treat the smaller differences cautiously
  given shared-host scheduling and the variation across process rounds.
- **Server output.** For a single 65,536-row UInt64 column on Linux,
  formatter p50 fell from 421.8 µs in 26.12 to 162.6 µs in 27.1.
  The older per-value control took about 107 µs in both builds. Bulk
  serialization took about 13 µs. In the 27.1 HTTP run the median
  paired RowBinary minus Null server time was 192.0 µs. That last
  number includes other work. On macOS the corresponding 27.1 writer
  medians were 140.6 µs for the formatter and 8.2 µs for bulk. The
  paired HTTP delta was 169.8 µs.

## What changed in CrystalClick

- `WidePart#read_numeric_mark_range` allocates one aligned, owned
  `Array(T)` of the checked size. On little-endian hosts it copies complete
  decoded spans directly into that array. The old loop decoded one word
  and grew the array incrementally. The big-endian scalar path remains.
  Direct numeric streams also skip composite stream planning and can use
  the padded LZ4 workspace when data checksums are enabled.
- For exact primitive numeric roots the generic bulk decoder still
  materializes one `BinaryValue` per row. It visits the budget for each
  node and copies up to 4,096 values into private read-only storage at a
  time. One retained value can pin at most 32 KiB of payload. A public
  `bytes` call still returns an independent copy. If the collector cannot
  trace an interior pointer, the decoder copies each scalar separately.
  `-Dcrystal_click_no_numeric_batches` exercises that fallback.
- Both APIs return owned results. Neither exposes a reusable decode
  buffer. No automatic switch between the typed and generic APIs is made.
  For known types the [typed probe](../benchmarks/mergetree_wide_numeric.cr)
  shows the exact call sequence, including checksum verification.

## Where the server spends time

The historical S9 writer called `serializeBinary` for each value. The
[direct C++ harness](../benchmarks/clickhouse_read_rows/read_rows.cpp) now
has an opt-in `--matrix-write-compare 1` mode. It reads once with the
pinned MergeTree `readRows` implementation and times three writers on
**the same materialized columns**.

| Writer | Timed operation |
|---|---|
| Formatter | A real `BinaryRowOutputFormat`, one `IOutputFormat::write(Block)` per data mark, then formatter and buffer finalization |
| Per value | The original loop calling `ISerialization::serializeBinary` once per row, then buffer finalization |
| Bulk | One `serializeBinaryBulk` call per column per mark, then buffer finalization |

In [26.12](https://github.com/ClickHouse/ClickHouse/blob/4eee6cbf676da4861116da8b739389ae5e73c9a6/src/Processors/Formats/Impl/BinaryRowOutputFormat.cpp)
the [generic row loop](https://github.com/ClickHouse/ClickHouse/blob/4eee6cbf676da4861116da8b739389ae5e73c9a6/src/Processors/Formats/IRowOutputFormat.cpp)
reaches `writeField` and calls the serializer. The
[27.1 formatter](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Processors/Formats/Impl/BinaryRowOutputFormat.cpp#L57-L129)
already recognizes exact numeric vector and serializer combinations on
little-endian machines. It still loops over rows and columns and selects
the write width for each field. The
[numeric bulk serializer](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/DataTypes/Serializations/SerializationNumber.cpp#L400-L420)
can send a contiguous span to the sink in one call.

The formatter measurement includes block handoff, chunk handling,
serialization selection and finalization. Header, block and formatter
construction, pre-sizing each fresh string sink and checking its bytes are
outside timing. The bulk arm bypasses the formatter framework. Its
difference from the formatter includes **all** those differences. It
cannot isolate a single instruction or predict the gain in a query.

A candidate server experiment is to reuse the 27.1 raw-value checks for
a single eligible column and emit the span once per chunk. Preserve
`first_row`, empty chunks, format headers, fallback serializers and buffer
boundaries. Two columns require row interleaving. Test both an unchanged
and a modified server on the same revision before estimating the query
impact. This study changes no ClickHouse server code.

## Measurement boundaries

- **Inputs.** Ten primitive types cover signed and unsigned 8/16/32/64-bit
  integers and Float32/64. [Expressions](../scripts/mergetree_types_cases.py)
  repeat unsigned values modulo 251, signed values from −50 to 50 and
  binary fractions in eighths. These are compressible synthetic inputs.
  One Wide part per case has `pk UInt64` and `v` with LZ4, uncompressed
  marks and a final sentinel. The original 8,192 rows span four 2,048-row
  marks. A second input has one 65,536-row mark. The 65,536 **byte**
  compression limit is separate. The two shapes change both row count
  and mark geometry.
- **Direct scans.** One reader, warm OS cache, checksums on. Crystal opens
  a reader on every scan and measures open separately. Scan time includes
  reading `v` and writing ordered RowBinary into a pre-sized memory sink.
  The read interval is scan minus the nested write interval. Allocated
  bytes and GC cycles are deltas inside the scan. They exclude opening
  the part, creating the sink and checking the result. C++ times reader
  preparation separately and calls `readRows` once per mark. Combined
  C++ values sum read and the selected write for each scan before taking
  quantiles. Setup and SQL are outside these direct comparisons.
- **Order and controls.** Each [experiment](../scripts/benchmark_wide_rowbinary.py)
  rotates all six orders of the typed pair, generic pair and C++ process.
  Before and after run in both orders at each group position. Each fresh
  process discards six warmups and records twelve scans, giving 72 samples
  per path. All six writer orders occur twice per measured process.
  Every scan must match the ordered oracle byte for byte. All five
  executables must reject a damaged checksum and an altered oracle.
  The comparison mode also rejects Bool, Date and Nullable(UInt8).
- **HTTP.** The [server probe](../scripts/mergetree_rowbinary_server.py)
  starts a disposable loopback server, attaches a copy of each part and
  checks all `.bin` and `.mrk2` file hashes. It alternates the order of
  `SELECT v FROM … ORDER BY pk FORMAT RowBinary` and `FORMAT Null`,
  with six warmup pairs and 40 measured pairs. Both read `pk` and `v`.
  The probe checks read rows, read bytes, result rows and the full
  response against the oracle or the empty Null response. It uses one
  query thread, `max_block_size=8192`, checksums, serial formatting,
  disabled query, condition, uncompressed and deserialization-prefix
  caches, and `wait_end_of_query=1`. Server time is `elapsed_ns` from
  `X-ClickHouse-Summary`. Client wall time covers a new connection
  through reading the whole response. A paired difference includes
  buffering and query execution variation. It may be negative.
- **Statistics.** p50 is the median and p95 uses nearest rank. No outlier
  removal. A round win compares the two medians within that process pair.
  HTTP deltas are quantiles of within-pair differences. The two reference
  versions use the same SDK executables on each host. Differences between
  SDK repeats do not measure a ClickHouse version effect.

As a separate regression check we ran the original 120 cases × two
layouts × two revisions × two hosts with the new generic executable.
All 960 matched their S9 parts, reader names, type definitions and oracles
and passed the negative controls. This was one scan per reader without
warmup. It supplies no performance update for other types or Compact.
To repeat it use the [full S9 fixtures](mergetree-types.md#reproduce)
with the current `mergetree_types.py run`, `--crystal` set to the new
`generic_after` executable and `--pairs 1 --samples 1 --warmups 0`.

## Builds and scope

| Series | Direct source | Official server and build commit |
|---|---|---|
| 26.12 | [26.12.4.1](https://github.com/ClickHouse/ClickHouse/tree/4eee6cbf676da4861116da8b739389ae5e73c9a6) | [26.12.3.7](https://github.com/ClickHouse/ClickHouse/tree/0d6d6687454bc41200e042634eb386d1bb6313fc) |
| 27.1 testing | [27.1.1.1](https://github.com/ClickHouse/ClickHouse/tree/5990dbacadd0f1d4cfbc52e5301140dd274fb90a) | [27.1.1.2425](https://github.com/ClickHouse/ClickHouse/tree/dc798493df4fcd61e9c13a697366dfb1f3fdb331) |

The server reports `VERSION_GITHASH` in `system.build_options`. For
each series we compared `BinaryRowOutputFormat.cpp`, `IRowOutputFormat.cpp`
and `SerializationNumber.cpp` at the two commits. All three files matched
byte for byte. The rest of each build can differ. The archive records
source identities, binary hashes and host details. The [build script](../scripts/build_wide_rowbinary.py)
uses Crystal 1.22.3 with `--release` here and identical benchmark sources
for the SDK baseline `24a1e20` and candidate `cf489ce`. The benchmark
scripts and results live in the following commit.

- Linux x86-64 used an AMD EPYC 9R14 on c7a.16xlarge, Clang 22.1.8 and
  jemalloc for the reference. Direct probes ran on logical CPU 8, the
  server and HTTP client on CPUs 8 and 9.
- macOS arm64 used an Apple M2 Max, Clang 23.1.8, the system allocator
  for the reference and normal OS scheduling. The 26.12 link reused a
  pinned release build cache. All previously instrumented translation
  units were rebuilt from their unmodified sources, and the linked
  executable was checked for absent profile symbols. The 27.1 reference
  and both Linux references used fresh builds. The Mac was a shared host.
  Short CPU samples showed 0–5% idle immediately before measurement
  and 19–29% just after. Comparisons across hosts are descriptive.

## Reproduce

To verify the archived data and regenerate the statistics in memory,
run the following at the measured checkout. Drop `--check-source` to
check an older archive after the SDK or harness changes.

```sh
python3 -B scripts/report_wide_rowbinary.py --check --check-source
python3 -B -m unittest discover -s scripts -p 'test_mergetree_types*.py'
```

To repeat the measurements, start in a fresh checkout on each platform.
Set `CH26` and `CH27` to absolute paths to the native official binaries
in the table. Prepare the data **once on Linux** using the original
26.12.3.7 generator. Transfer both fixture directories to the same
relative location on the Mac. The importer checks the original S9
8,192-row part and oracle hashes as well as cross-host identity.

```bash
set -e
mkdir -p build/wide
cases=uint8,uint16,uint32,uint64,int8,int16,int32,int64,float32,float64
for n in 8192 65536; do
  mark=2048
  if [ "$n" = 65536 ]; then mark=65536; fi
  python3 -B scripts/mergetree_types.py prepare --clickhouse "$CH26" \
    --fixtures "build/wide/parts-$n" --rows "$n" --granularity "$mark" \
    --cases "$cases" --layouts wide
done
```

Use the [reference build instructions](mergetree-benchmark.md#build-the-server-reader)
for two clean pinned source trees with their submodules. Set `CC` and
`CXX` for Clang. Use a case-sensitive filesystem on macOS. On each host
run the following Bash commands, adjusting CPU affinity for the machine.

```bash
set -eo pipefail
root="$PWD/build/wide"
mkdir -p "$root/base" "$root/results"
git archive 24a1e2005b37676fbe52b9d133174885d04a8e9a -- src benchmarks shard.yml |
  tar xf - -C "$root/base"
python3 -B scripts/build_wide_rowbinary.py --baseline-root "$root/base" \
  --output "$root/paired"
host=macos-arm64
allocator=()
direct=()
http=()
if [ "$(uname -s)" = Linux ]; then
  host=linux-x86_64
  allocator=(--jemalloc)
  direct=(taskset -c 8)
  http=(taskset -c 8,9)
fi
for v in 26.12 27.1; do
  python3 -B scripts/build_mergetree_reference.py "$HOME/ch-$v" "$root/ch-$v" \
    --clickhouse-source "$v" --jobs 8 "${allocator[@]}"
done
for v in 26.12 27.1; do
  if [ "$v" = 26.12 ]; then
    server="$CH26"
    version=26.12.3.7
  else
    server="$CH27"
    version=27.1.1.2425
  fi
  for n in 8192 65536; do
    id="$host-$v-$n"
    "${direct[@]}" python3 -B scripts/benchmark_wide_rowbinary.py \
      --source "$v" --expect-host "$host" --fixtures "$root/parts-$n" \
      --cpp "$root/ch-$v/read_rows/clickhouse-read-rows" \
      --build-dir "$root/paired" --output "$root/results/direct-$id.json"
    "${http[@]}" python3 -B scripts/mergetree_rowbinary_server.py \
      --clickhouse "$server" --expect-version "$version" --expect-host "$host" \
      --fixtures "$root/parts-$n" --samples 40 --warmups 6 \
      --output "$root/results/http-$id.json"
  done
done
```

### Reuse a reference build

Keep the two ClickHouse checkouts, their build directories and the harness
at the same absolute paths on a persistent volume. For a stopped benchmark
host, resume with the same CPU architecture. Check the source pins, clean
submodules, compiler, allocator and Release configuration before reuse.
For matching trees replace just the reference build loop above with the
incremental Ninja build below. It also picks up changes to the harness.
Use new output directories for SDK builds and results. If the source pin
or build configuration changed, make a fresh out-of-tree build.

```bash
for v in 26.12 27.1; do
  git -C "$HOME/ch-$v" rev-parse HEAD
  git -C "$HOME/ch-$v" status --porcelain --ignore-submodules=none
  cmake --build "$root/ch-$v" --target clickhouse-read-rows --parallel 8
done
```

### Validate a new run

Collect all 16 JSON files in one results directory. In a disposable
checkout, the [report script](../scripts/report_wide_rowbinary.py)
validates the complete set before replacing the archive, CSV and tables.

```sh
python3 -B scripts/report_wide_rowbinary.py --import-dir build/wide/results
python3 -B scripts/report_wide_rowbinary.py --check --check-source
```

## Measured results

Each row summarizes ten types. Speedups are medians of the ten before/after
p50 ratios for a full scan. Values above 1 favor the new build. The two
win counts compare scan p50 and p95 separately. The final column counts
types where the new typed read alone had a lower p50 than C++ readRows.

| Platform | Source | Rows | Typed | Typed wins | Generic | Generic wins | Typed read wins |
|---|---|---|---|---|---|---|---|
| linux-x86_64 | 26.12 | 8,192 | 2.57× | 10 / 10 | 1.21× | 10 / 10 | 10 |
| linux-x86_64 | 26.12 | 65,536 | 7.48× | 10 / 10 | 1.26× | 9 / 6 | 4 |
| linux-x86_64 | 27.1 | 8,192 | 2.67× | 10 / 10 | 1.22× | 10 / 10 | 10 |
| linux-x86_64 | 27.1 | 65,536 | 7.73× | 10 / 10 | 1.27× | 10 / 7 | 4 |
| macos-arm64 | 26.12 | 8,192 | 2.03× | 10 / 9 | 1.06× | 10 / 6 | 10 |
| macos-arm64 | 26.12 | 65,536 | 3.54× | 10 / 10 | 1.24× | 10 / 9 | 6 |
| macos-arm64 | 27.1 | 8,192 | 2.08× | 10 / 9 | 1.07× | 10 / 6 | 10 |
| macos-arm64 | 27.1 | 65,536 | 3.23× | 10 / 9 | 1.27× | 10 / 9 | 4 |

### UInt64 scan and allocation costs

Time is p50 / p95 in µs, including output. Allocation is median bytes per
row before → after inside a scan. The CSV includes separate open, read,
write and GC measurements, plus wins across the six process rounds.

| Platform | Source | Rows | Path | Before | After | Bytes per row |
|---|---|---|---|---|---|---|
| linux-x86_64 | 26.12 | 8,192 | typed | 67.9 / 501.8 | 24.2 / 467.2 | 46.7 → 16.0 |
| linux-x86_64 | 26.12 | 8,192 | generic | 980.4 / 1,272.7 | 797.2 / 826.7 | 240.7 → 233.0 |
| linux-x86_64 | 26.12 | 65,536 | typed | 791.0 / 839.2 | 99.9 / 491.1 | 47.2 → 9.0 |
| linux-x86_64 | 26.12 | 65,536 | generic | 4,728.0 / 4,775.6 | 4,124.6 / 4,275.1 | 233.1 → 225.1 |
| linux-x86_64 | 27.1 | 8,192 | typed | 67.9 / 524.8 | 24.2 / 468.2 | 46.7 → 16.0 |
| linux-x86_64 | 27.1 | 8,192 | generic | 976.9 / 1,227.9 | 799.8 / 822.6 | 240.7 → 232.8 |
| linux-x86_64 | 27.1 | 65,536 | typed | 789.3 / 828.0 | 99.0 / 494.7 | 47.2 → 9.0 |
| linux-x86_64 | 27.1 | 65,536 | generic | 5,097.7 / 5,554.2 | 3,274.1 / 5,258.4 | 233.1 → 225.1 |
| macos-arm64 | 26.12 | 8,192 | typed | 77.0 / 374.0 | 37.4 / 284.0 | 46.7 → 16.0 |
| macos-arm64 | 26.12 | 8,192 | generic | 733.9 / 1,317.0 | 690.3 / 1,296.7 | 240.6 → 232.8 |
| macos-arm64 | 26.12 | 65,536 | typed | 532.1 / 1,642.7 | 70.8 / 209.8 | 47.2 → 9.0 |
| macos-arm64 | 26.12 | 65,536 | generic | 4,176.8 / 7,073.3 | 3,288.5 / 3,795.0 | 233.1 → 225.1 |
| macos-arm64 | 27.1 | 8,192 | typed | 67.8 / 307.1 | 30.9 / 277.0 | 46.7 → 16.0 |
| macos-arm64 | 27.1 | 8,192 | generic | 768.3 / 1,150.5 | 719.6 / 902.6 | 240.7 → 232.8 |
| macos-arm64 | 27.1 | 65,536 | typed | 485.2 / 922.6 | 75.3 / 121.5 | 47.2 → 9.0 |
| macos-arm64 | 27.1 | 65,536 | generic | 4,481.9 / 7,304.6 | 3,216.6 / 4,436.5 | 233.1 → 225.1 |

### UInt64 on ClickHouse

Times are p50 / p95 in µs. Only the first three writer columns measure
serialization on materialized blocks. HTTP Δ is the median of paired
RowBinary minus Null server times, in µs. The CSV also has wall times.

| Platform | Source | Rows | Formatter | Per value | Bulk | HTTP RowBinary | HTTP Null | HTTP Δ |
|---|---|---|---|---|---|---|---|---|
| linux-x86_64 | 26.12 | 8,192 | 53.2 / 67.8 | 13.6 / 13.7 | 1.4 / 1.5 | 677.3 / 704.9 | 618.9 / 646.6 | 60.1 |
| linux-x86_64 | 26.12 | 65,536 | 421.8 / 432.4 | 107.3 / 121.8 | 13.3 / 14.4 | 1,581.4 / 1,698.5 | 1,117.7 / 1,236.4 | 466.1 |
| linux-x86_64 | 27.1 | 8,192 | 22.3 / 23.4 | 13.6 / 13.7 | 1.4 / 1.6 | 649.3 / 678.4 | 619.0 / 643.1 | 26.0 |
| linux-x86_64 | 27.1 | 65,536 | 162.6 / 181.7 | 107.3 / 121.8 | 13.2 / 14.2 | 1,322.4 / 1,381.1 | 1,136.3 / 1,188.7 | 192.0 |
| macos-arm64 | 26.12 | 8,192 | 39.6 / 43.2 | 17.4 / 19.1 | 1.7 / 2.1 | 626.4 / 1,091.0 | 583.1 / 990.3 | 52.5 |
| macos-arm64 | 26.12 | 65,536 | 313.2 / 321.6 | 140.0 / 146.1 | 8.2 / 9.8 | 1,207.0 / 1,432.0 | 814.1 / 1,091.8 | 408.5 |
| macos-arm64 | 27.1 | 8,192 | 18.9 / 19.6 | 17.4 / 18.1 | 1.7 / 2.0 | 703.8 / 1,917.7 | 585.9 / 1,808.2 | 38.4 |
| macos-arm64 | 27.1 | 65,536 | 140.6 / 150.0 | 139.8 / 145.9 | 8.2 / 9.6 | 991.5 / 1,101.7 | 819.1 / 899.6 | 169.8 |

### 27.1 by type at 65,536 rows

Read p50 excludes writing. The typed and generic columns show before/after
scan ratios at p50 / p95. Ratios below 1 indicate regressions. GC counts
are cycles inside all 72 generic scans before → after. The last two
columns show writer-only p50. All times are in µs.

| Platform | Type | Typed read | C++ read | Typed p50 / p95 | Generic p50 / p95 | Generic GC | Formatter | Bulk |
|---|---|---|---|---|---|---|---|---|
| linux-x86_64 | UInt8 | 23.3 | 39.7 | 8.22× / 1.42× | 1.37× / 1.35× | 72 → 72 | 155.4 | 1.4 |
| linux-x86_64 | UInt16 | 24.7 | 42.2 | 8.04× / 1.55× | 1.27× / 1.26× | 72 → 72 | 161.2 | 2.6 |
| linux-x86_64 | UInt32 | 71.5 | 47.9 | 6.95× / 1.37× | 1.12× / 1.20× | 11 → 63 | 162.1 | 6.1 |
| linux-x86_64 | UInt64 | 87.7 | 69.0 | 7.97× / 1.67× | 1.56× / 1.06× | 69 → 65 | 162.6 | 13.2 |
| linux-x86_64 | Int8 | 21.8 | 42.7 | 4.75× / 1.23× | 1.37× / 1.26× | 72 → 69 | 155.4 | 1.4 |
| linux-x86_64 | Int16 | 26.9 | 43.5 | 6.65× / 1.45× | 1.27× / 1.16× | 66 → 61 | 161.2 | 2.6 |
| linux-x86_64 | Int32 | 74.4 | 47.0 | 6.98× / 1.58× | 1.23× / 0.65× | 20 → 59 | 162.6 | 6.1 |
| linux-x86_64 | Int64 | 82.8 | 61.1 | 7.89× / 1.83× | 1.13× / 0.79× | 66 → 70 | 162.5 | 13.3 |
| linux-x86_64 | Float32 | 71.4 | 48.0 | 8.07× / 1.43× | 1.25× / 0.83× | 13 → 53 | 162.1 | 6.2 |
| linux-x86_64 | Float64 | 86.2 | 61.8 | 7.57× / 1.72× | 1.42× / 1.30× | 70 → 69 | 162.4 | 13.4 |
| macos-arm64 | UInt8 | 30.0 | 48.0 | 5.90× / 1.73× | 1.44× / 1.74× | 67 → 72 | 138.2 | 1.6 |
| macos-arm64 | UInt16 | 46.4 | 46.3 | 2.85× / 1.17× | 1.24× / 1.14× | 71 → 72 | 135.5 | 2.8 |
| macos-arm64 | UInt32 | 148.2 | 48.6 | 2.38× / 2.22× | 1.23× / 1.28× | 53 → 72 | 157.5 | 4.5 |
| macos-arm64 | UInt64 | 65.3 | 68.9 | 6.44× / 7.59× | 1.39× / 1.65× | 72 → 72 | 140.6 | 8.2 |
| macos-arm64 | Int8 | 26.2 | 43.7 | 3.62× / 1.33× | 1.27× / 1.62× | 72 → 72 | 137.4 | 1.7 |
| macos-arm64 | Int16 | 56.9 | 47.9 | 2.10× / 5.90× | 1.27× / 0.91× | 72 → 72 | 135.1 | 2.8 |
| macos-arm64 | Int32 | 174.0 | 52.7 | 1.69× / 0.92× | 1.72× / 1.05× | 48 → 61 | 157.5 | 4.6 |
| macos-arm64 | Int64 | 59.5 | 58.9 | 6.08× / 5.13× | 1.27× / 1.21× | 70 → 72 | 141.0 | 8.1 |
| macos-arm64 | Float32 | 190.5 | 54.3 | 2.11× / 1.94× | 1.31× / 1.58× | 52 → 66 | 158.9 | 4.8 |
| macos-arm64 | Float64 | 55.2 | 60.1 | 6.55× / 5.89× | 1.26× / 1.08× | 72 → 69 | 142.3 | 8.4 |
