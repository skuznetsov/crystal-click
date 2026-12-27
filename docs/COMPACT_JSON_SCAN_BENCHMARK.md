# Compact JSON scan benchmark

The fixture contains 8,192 rows per Compact part, with four positive marks of
2,048 rows and a terminal mark. It uses plain `.mrk4`, LZ4, root JSON v3, and
Advanced shared data with two buckets. `doc` has declared `UInt32`, `String`,
and `Nullable(UInt32)` paths and two dynamic paths. The fixture stays within
its dynamic path limit, so the shared buckets carry no overflow paths. The
complete storage schema also contains `events Array(Tuple(a UInt64, b String))` and
`attrs Map(String, Array(Nullable(UInt64)))`. The direct comparison selects
`id, doc`. Use `--shared-overflow` to generate the second fixture, in which
five extra paths cause three paths per row to use Advanced SharedData.

The fixture generator exports `id, toJSONString(doc) ORDER BY id FORMAT
RowBinary` from ClickHouse with checksumming enabled. All runners validate
every sample byte for byte against this oracle after measuring the read and
serialization stages. At each worker count, the driver flips a checksum byte
after each runner opens a disposable copy and requires the first scan to fail.

## Reproduction

Run from the repository root. Use a disposable directory on the external SSD
and six free loopback ports. `bench_ch` is the ClickHouse 26.10.1.1201 binary.
`bench_cpp` is the C++ `readRows` runner built at ClickHouse
`d9bcb5ab007f0f6299f7f973f2642245bab3d028` using the
[direct reader build instructions](PARALLEL_TYPED_SCAN_FRONTIER.md#direct-reader-comparison-contract).

```sh
bench_work=$(mktemp -d /opt/mldata_ssd/tmp/crystal-click-json.XXXXXXXX)
mkdir -p "$bench_work/tmp" "$bench_work/cache"

python3 -B scripts/parallel_scan_benchmark.py native-start \
  --root "$bench_work/server" --clickhouse-bin "$bench_ch" \
  --compact-port 37840 --wide-port 37843
python3 -B scripts/compact_json_scan_fixture.py \
  --port 37840 --output "$bench_work/fixture"
python3 -B scripts/parallel_scan_benchmark.py native-stop --root "$bench_work/server"

TMPDIR="$bench_work/tmp" CRYSTAL_CACHE_DIR="$bench_work/cache" \
  crystal build --release -Dpreview_mt -Dexecution_context \
    benchmarks/compact_json_scan_probe.cr -o "$bench_work/crystal-probe"

mkdir -p "$bench_work/baseline-src" "$bench_work/baseline-cache"
git archive 9b5e65a src benchmarks/compact_json_scan_probe.cr | \
  tar -x -C "$bench_work/baseline-src"
TMPDIR="$bench_work/tmp" CRYSTAL_CACHE_DIR="$bench_work/baseline-cache" \
  crystal build --release -Dpreview_mt -Dexecution_context \
    "$bench_work/baseline-src/benchmarks/compact_json_scan_probe.cr" \
    -o "$bench_work/crystal-baseline"

python3 -B scripts/compact_json_scan_benchmark.py \
  --part "$bench_work/fixture/0_1_1_0" \
  --oracle "$bench_work/fixture/0_1_1_0.rowbinary" \
  --crystal-bin "$bench_work/crystal-probe" --crystal-backend columnar \
  --baseline-crystal-bin "$bench_work/crystal-baseline" --baseline-crystal-backend columnar \
  --cpp-bin "$bench_cpp" \
  --scratch "$bench_work" --output "$bench_work/summary.json"
```

Repeat fixture generation against a fresh benchmark server with
`--shared-overflow` and `--output "$bench_work/overflow-fixture"` to
measure SharedData overflow. Use that directory's part and RowBinary in
the comparison. Run the comparison a second time with
`--native-read-allocations` and a separate report path for native allocation
counts on macOS with `ENABLE_LIBRARIES=OFF`.

For a Crystal-only comparison, supply `--baseline-crystal-bin` and omit
`--cpp-bin` and `--native-read-allocations`. Both binaries go through the
same schedule, RowBinary, and post-open checksum checks. Set the revision in
`git archive` to `76e0f24` for the scalar cursor and Bool payload comparison,
`04b421f` for the declared `Nullable(UInt32)` slice baseline, `05ee0c7` for
the Data String slice baseline, `e2571d1` for the Copy String slice baseline,
`2dee2ae` for the Dynamic binding baseline, or `86b3225` for the empty child
storage baseline.

The public callback and source-binding checks use both fixture directories.

```sh
CRYSTAL_CLICK_COLUMNAR_JSON_FIXTURE_ROOT="$bench_work" \
  TMPDIR="$bench_work/tmp" CRYSTAL_CACHE_DIR="$bench_work/cache" \
  crystal spec --release -Dpreview_mt -Dexecution_context \
    spec/compact_shared_advanced_json_columnar_spec.cr \
    spec/compact_shared_advanced_json_part_plan_spec.cr \
    spec/object_shared_advanced_direct_columns_w263_spec.cr \
    spec/binary_dynamic_bulk_values_w155_spec.cr \
    spec/binary_dynamic_bulk_shared_context_w155_spec.cr \
    spec/binary_bulk_w122_spec.cr
```

With one worker every runner reads `[0,1,2,3]`. With four workers each gets one
mark. All runners retain readers and worker threads within a process. Crystal
prepares one authenticated plan per read and shares it between workers.
The `shared` route retains owned `ObjectDocument` instances and copied IDs.
The `columnar` route retains one reusable path-column buffer and companion
column buffers per assigned mark. The probe warms these buffers before the
measured reads. It rechecks the source on the coordinator once per completed
mark batch in the read timer. The public columnar API uses the same decoder
and validates the source immediately before each ordered callback. The C++
runner calls `IMergeTreeReader::readRows` into reusable typed columns with synchronous
`pread` and no shared uncompressed, mark, or prefix caches. The comparison
driver rotates runner orders, verifies worker assignments, and hashes the
part files before and after the run. Worker and part startup are recorded
separately. The native workers construct their `IMergeTreeReader` instances
during preparation and reuse them for each timed read.

The read timer includes dispatch, decompression, and production of the retained
output. Serialization follows on the coordinator and has a separate timer.
Both runners clear the output before the next scan and time this reset
separately. The driver records
process-wide Boehm allocated-byte and collection deltas during the read, plus
separate deltas spanning both timed Crystal stages.
The optional native diagnostic counts successful system allocator requests
and their requested bytes in the read interval across the process. It
includes `realloc` requests and captures allocator traffic from all workers.
Boehm bytes and system requested bytes use their respective allocator
accounting. The timing run leaves the native observer disabled.

## Dynamic substream binding results

The bulk reader binds Dynamic discriminator, scalar arm and SharedVariant
String cursors to slices for the current mark. The arm record also holds the
canonical path, the actual type and the seed key for a recursive JSON leaf.
The reader charges the original path work at each use and checks that each
cursor consumed its complete slice. Composite arm values use the recursive
decoder.

Both `columnar` runners used Crystal 1.22.3 Release, LLVM 23.1.5 and Boehm
8.2.12 on an Apple M2 Max with macOS 26.6.2 and background activity. The
`2dee2ae` baseline and the candidate alternated within eight blocks of two
warmups and six timed scans per build, part and worker count. Both fixtures
matched the previous `data.bin`, `data.mrk4` and ordered RowBinary hashes.
The read timer includes the part plan, decoding and all of the source checks.
The combined timer adds coordinator serialization.

| Compact part | Workers | Read p50 / p95, ms before → after | Boehm read allocations p50 / p95, MiB before → after | Read + serialize p50 / p95, ms before → after |
| --- | ---: | ---: | ---: | ---: |
| No overflow | 1 | 9.709 / 10.211 → 9.608 / 10.150 | 21.410 / 21.424 → 21.408 / 21.423 | 15.624 / 17.301 → 16.915 / 17.867 |
| No overflow | 4 | 19.325 / 21.809 → 18.968 / 21.387 | 21.419 / 21.440 → 21.414 / 21.441 | 25.572 / 29.195 → 25.631 / 27.888 |
| SharedData overflow | 1 | 36.579 / 43.241 → 27.623 / 30.321 | 92.270 / 92.298 → 66.793 / 66.817 | 54.534 / 62.813 → 43.112 / 47.841 |
| SharedData overflow | 4 | 82.960 / 87.999 → 53.432 / 57.558 | 92.281 / 92.310 → 66.811 / 66.827 | 100.441 / 106.509 → 69.082 / 73.548 |

On overflow, all 48 paired reads were faster at each worker count. Read
p50 fell by 24.5% with one worker and 35.6% with four. Read allocation
p50 and p95 fell by 27.6% at both worker counts. The four-worker read
median was 1.93× the one-worker median after the change, down from 2.27×.

Without overflow, read allocation medians stayed near 21.4 MiB. A repeat
with the same 48-sample schedule put read p50 / p95 at 9.645 / 10.710 →
9.522 / 10.360 ms with one worker and 18.822 / 21.427 → 18.868 / 21.450 ms
with four. The initial one-worker combined median rose by 8.3%, mostly in
serialization. In the repeat it fell by 1.5%, from 16.613 to 16.366 ms.

All 384 primary timed scans, 128 warmups and the no-overflow repeat matched
ordered RowBinary and the selected marks. Both builds at both worker counts
rejected a post-open checksum mutation on each part. The overflow SharedData
Data frame mutation also failed with one and four workers, and the candidate
rejected a one-byte change in a RowBinary oracle of the original length.
The 79 targeted Release examples include between-batch source changes,
validly encoded Copy/Data mismatches, and an exact-budget regression that
rebinds repeated Dynamic arms across marks under both String profiles.

| Evidence | SHA-256 |
| --- | --- |
| `2dee2ae` columnar Release runner | `7713139325ab2cd3bce527c973a04531178fdeadf18e1178e5b8980a5df818ec` |
| Dynamic binding columnar Release runner | `b1793f05a3ad08199fe3ea9f403ff5a312b73cf2d0e3f2d861414777f06f4754` |

## Shared empty child storage results

`BinaryValue` reuses one private empty child array for values with no
children. It still takes ownership of scalar bytes and copies nonempty child
arrays. Calls to `elements` return detached arrays, including empty ones.
In a separate Release probe retaining 25,000 String values with four-byte
payloads and one shared type descriptor, Boehm allocated 64 fewer bytes per
retained value, from 248.04 to 184.04 bytes.

Both runners used the `columnar` backend on Crystal 1.22.3 Release with
LLVM 23.1.5 and Boehm 8.2.12 enabled. The Apple M2 Max and macOS 26.6.2
host had background activity. The `86b3225` baseline and the candidate
ran in alternating order with eight blocks, two warmups, and six timed
scans per block for each part and worker count. The part manifests and
RowBinary hashes matched the previous fixtures. All 384 timed scans and
128 warmups matched ordered RowBinary.
Both runners at both worker counts rejected a post-open checksum mutation
on each part. The driver also rejected an oracle with one changed byte and
the original length.

| Compact part | Workers | Baseline read p50 / p95, ms | Shared empty array read p50 / p95, ms | Read allocations p50, MiB before → after | Combined p50 / p95, ms before → after |
| --- | ---: | ---: | ---: | ---: | ---: |
| No overflow | 1 | 10.645 / 11.976 | 9.825 / 10.640 | 23.980 → 21.409 | 17.962 / 19.329 → 16.603 / 17.876 |
| No overflow | 4 | 21.784 / 26.607 | 19.486 / 23.921 | 23.992 → 21.417 | 29.433 / 34.584 → 25.990 / 31.790 |
| SharedData overflow | 1 | 40.673 / 43.236 | 36.553 / 39.789 | 98.845 → 92.275 | 57.488 / 65.644 → 54.624 / 60.969 |
| SharedData overflow | 4 | 87.850 / 96.692 | 80.576 / 86.224 | 98.860 → 92.288 | 104.091 / 114.093 → 98.737 / 105.022 |

Read p50 fell by 7.7–10.6% and p95 by 8.0–11.2%. The median paired read
time change was negative in 31 of 32 blocks. Median read collections
on the overflow part moved from three to two at one worker and stayed at
two at four workers. Overflow serialization p50 rose from 16.810 to 17.831
ms at one worker and from 16.219 to 18.513 ms at four workers. The combined
median fell by about 5% at both worker counts. Four workers still took 2.20×
the one-worker read median on that part. The ClickHouse measurements below
are from the earlier campaign.

The four targeted Release suites passed 40 examples, including ownership of
empty child arrays, the two fixture-backed scans, validly encoded Copy and
Data disagreements, and source changes between callbacks.

| Evidence | SHA-256 |
| --- | --- |
| `86b3225` columnar Release runner | `3dbf629fa6700c307967f581e2b638bd33d7e3262749370351a1da0b7e8efe28` |
| Shared empty child storage Release runner | `e44c352bcc79dd77693b4faf28e82b6e506c7b4be543aa5e0259a8afdf889185` |

## Direct SharedData columnar results

Both Crystal binaries use the `columnar` backend. The baseline is `9b5e65a`.
The direct decoder appends SharedData Copy values into sparse columns bound
by the chunk dictionary and verifies them against the independently decoded
per-path Data. It compares sparse presence and exact values before delivery.
Path records, substream events, and per-path decode results use value types.

Both readers verify the compressed frames they read. For this full-column
MRK4 read, ClickHouse uses the mark-seek callback to skip the per-path Data
and populates SharedData from Copy. The Crystal read timer includes the
per-path Data comparison, part plan construction, and the source rechecks at
mark boundaries. RowBinary equality is checked after the read timers. The
read latencies describe the work of each engine with its validation path.
[ClickHouse Compact reader](https://github.com/ClickHouse/ClickHouse/blob/d9bcb5ab007f0f6299f7f973f2642245bab3d028/src/Storages/MergeTree/MergeTreeReaderCompact.cpp#L258-L277),
[SharedData serializer](https://github.com/ClickHouse/ClickHouse/blob/d9bcb5ab007f0f6299f7f973f2642245bab3d028/src/DataTypes/Serializations/SerializationObjectSharedData.cpp#L1548-L1770).

The runs used an Apple M2 Max, macOS 26.6.2, Crystal 1.22.3 Release with
LLVM 23.1.5 and Boehm 8.2.12 enabled, and the pinned `readRows` built with
Clang 23.1.5 Release and the macOS system allocator. Each pass had 48 timed
scans per reader, part, and worker count, interleaved in eight blocks of
six scans on a workstation with background activity. Across both parts,
all 576 measurements and 192 warmups per pass matched the RowBinary bytes
in mark order. The twelve post-open checksum mutations per pass were
rejected. The `data.bin`, `.mrk4`, and RowBinary hashes matched the previous
fixtures. Combined latency takes percentiles of the sum of read and
serialization times for each native sample. Crystal measures the contiguous
interval from plan construction through serialization, which also includes
the post-read GC counter snapshots and mark ordering.

| Compact part | Reader | Workers | Read p50 / p95, ms | Serialize p50 / p95, ms | Combined p50 / p95, ms |
| --- | --- | ---: | ---: | ---: | ---: |
| No overflow | Crystal baseline | 1 | 11.364 / 12.973 | 6.908 / 8.749 | 18.138 / 20.988 |
| No overflow | Crystal direct | 1 | 11.124 / 12.444 | 6.810 / 8.490 | 18.001 / 19.559 |
| No overflow | ClickHouse `readRows` | 1 | 0.412 / 0.462 | 5.987 / 6.195 | 6.400 / 6.591 |
| No overflow | Crystal baseline | 4 | 25.725 / 37.350 | 6.499 / 7.642 | 32.451 / 44.136 |
| No overflow | Crystal direct | 4 | 24.161 / 33.197 | 7.786 / 9.636 | 31.689 / 41.847 |
| No overflow | ClickHouse `readRows` | 4 | 0.198 / 0.379 | 6.010 / 6.187 | 6.222 / 6.576 |
| SharedData overflow | Crystal baseline | 1 | 50.644 / 60.342 | 19.804 / 24.002 | 70.477 / 84.345 |
| SharedData overflow | Crystal direct | 1 | 41.082 / 45.492 | 17.248 / 20.080 | 58.544 / 62.993 |
| SharedData overflow | ClickHouse `readRows` | 1 | 0.857 / 0.917 | 61.228 / 62.576 | 62.093 / 63.861 |
| SharedData overflow | Crystal baseline | 4 | 105.793 / 112.103 | 20.232 / 26.879 | 126.013 / 133.548 |
| SharedData overflow | Crystal direct | 4 | 88.828 / 102.159 | 16.757 / 20.668 | 106.001 / 118.844 |
| SharedData overflow | ClickHouse `readRows` | 4 | 0.333 / 0.686 | 61.223 / 63.899 | 61.632 / 64.458 |

| Compact part | Workers | Boehm baseline, MiB | Boehm direct, MiB | ClickHouse requested, MiB | ClickHouse requests |
| --- | ---: | ---: | ---: | ---: | ---: |
| No overflow | 1 | 25.50 / 25.51 | 23.98 / 24.00 | 0.71 / 0.71 | 1066 / 1066 |
| No overflow | 4 | 25.51 / 25.53 | 23.99 / 24.02 | 0.71 / 0.71 | 1017 / 1035 |
| SharedData overflow | 1 | 109.37 / 109.39 | 98.84 / 98.87 | 1.77 / 1.77 | 1648 / 1648 |
| SharedData overflow | 4 | 109.39 / 109.40 | 98.86 / 98.89 | 1.77 / 1.77 | 1584 / 1610 |

The allocation table reports p50 / p95 for the read interval in the
separate diagnostic pass. On the overflow part, read p50 fell by 18.9% and
16.0%, and p95 fell by 24.6% and 8.9%, at one and four workers respectively.
Median Boehm bytes fell by 9.6%, and median read collections dropped from
three to two at both worker counts. Without overflow, median Boehm bytes
fell by 5.9% and both worker counts still had one median collection. These
changes measure the direct decoder and value-type records together.

At four workers, direct Crystal read p50 took about 2.17× its one-worker
time on both parts, while `readRows` sped up by 2.08× without overflow and
2.57× with overflow. Median Crystal plan construction took 2.58–2.59 ms
without overflow and 6.01–6.20 ms with overflow. On overflow at one worker,
the combined Crystal median was 58.544 ms versus 62.093 ms for `readRows`
with serialization. ClickHouse's RowBinary materialization took 61.228 ms
of that time at the median. For the read interval alone, the Crystal
median was 47.95× the `readRows` median on that part and worker count.

The targeted Release run passed 85 examples, including exact RowBinary on
both fixture parts, v2 and multi-chunk v3 with split callback windows, and
independent Copy and Data streams that disagree in value or presence. The
shared-data suite passed all 255 examples in Debug, including rejection of
a fresh decode budget before binding columns from a prepared source.

| Evidence | SHA-256 |
| --- | --- |
| Crystal columnar baseline Release runner | `c13b95480a2cedcd0faa61bdc0896816cc0fcdd8161c9c63b4e670f627509096` |
| Crystal direct SharedData Release runner | `99182c5f43fcee70f242caa064968697828944e7be096162921d8400b5678d87` |
| Pinned ClickHouse `readRows` Release runner | `ac6fe44953b7ce40f9c0cdf81f3fb821d4936cccfb333e504b311f2f9e41e3c1` |

## Previous columnar results

Apple M2 Max, macOS 26.6.2, Crystal 1.22.3 Release with LLVM 23.1.5 and
Boehm 8.2.12 enabled. ClickHouse `readRows` used Clang 23.1.5 Release and
the macOS system allocator. Each fixture, reader, and worker count used
eight fresh processes with two warmups and six measured scans each. Each
pass checked all 576 measured reads and 192 warmups against the ordered
RowBinary export and rejected the six post-open checksum mutations.

The `shared` and `columnar` modes used the same Crystal executable. The
times below come from the pass with the native allocation observer off.

| Compact part | Reader | Workers | Read p50 / p95, ms | Serialize p50 / p95, ms | Combined p50 / p95, ms |
| --- | --- | ---: | ---: | ---: | ---: |
| No overflow | Crystal shared | 1 | 17.508 / 23.624 | 10.481 / 15.607 | 27.867 / 36.542 |
| No overflow | Crystal columnar | 1 | 11.708 / 14.044 | 7.597 / 10.695 | 19.007 / 26.191 |
| No overflow | ClickHouse `readRows` | 1 | 0.426 / 0.508 | 6.042 / 8.804 | 6.474 / 9.631 |
| No overflow | Crystal shared | 4 | 36.569 / 41.564 | 10.566 / 14.964 | 47.857 / 63.108 |
| No overflow | Crystal columnar | 4 | 25.949 / 33.305 | 6.915 / 8.893 | 32.556 / 41.448 |
| No overflow | ClickHouse `readRows` | 4 | 0.250 / 0.655 | 6.035 / 6.481 | 6.283 / 7.065 |
| SharedData overflow | Crystal shared | 1 | 65.526 / 79.997 | 27.612 / 38.405 | 92.117 / 118.403 |
| SharedData overflow | Crystal columnar | 1 | 53.121 / 68.312 | 21.585 / 27.160 | 74.907 / 93.970 |
| SharedData overflow | ClickHouse `readRows` | 1 | 0.873 / 1.378 | 61.314 / 64.823 | 62.177 / 65.769 |
| SharedData overflow | Crystal shared | 4 | 131.891 / 146.965 | 28.485 / 32.760 | 161.129 / 174.984 |
| SharedData overflow | Crystal columnar | 4 | 109.682 / 125.752 | 20.474 / 22.702 | 130.074 / 148.391 |
| SharedData overflow | ClickHouse `readRows` | 4 | 0.343 / 0.606 | 61.312 / 62.501 | 61.678 / 62.965 |

The separate allocation pass measured the read interval with both runtimes
using their configured allocators. MiB and request counts are p50 / p95.

| Compact part | Workers | Boehm shared, MiB | Boehm columnar, MiB | ClickHouse requested, MiB | ClickHouse requests |
| --- | ---: | ---: | ---: | ---: | ---: |
| No overflow | 1 | 33.48 / 33.50 | 25.50 / 25.51 | 0.71 / 0.71 | 1066 / 1066 |
| No overflow | 4 | 33.48 / 33.53 | 25.51 / 25.53 | 0.71 / 0.71 | 1014 / 1033 |
| SharedData overflow | 1 | 123.73 / 123.75 | 109.37 / 109.40 | 1.77 / 1.77 | 1648 / 1648 |
| SharedData overflow | 4 | 124.25 / 124.27 | 109.39 / 109.42 | 1.77 / 1.77 | 1568 / 1614 |

Columnar read p50 fell by 17–33% and p95 by 14–41%. The median Boehm byte
count fell by 24% without overflow and by 12% with overflow. Median read
collections stayed at one without overflow and rose from two to three with
overflow. Columnar read p50 with four workers was 2.22× the one-worker
value without overflow and 2.06× with overflow. ClickHouse read p50 improved
by 1.71× and 2.55×, respectively. With serialization included, columnar
Crystal p50 was 2.94× and 5.18× the ClickHouse times without overflow, and
1.20× and 2.11× with overflow.

Median plan time inside the Crystal columnar read was 2.61–2.68 ms without
overflow and 6.07–6.09 ms with overflow. The `9b5e65a` baseline creates
`BinaryValue` leaves and temporary per-row SharedData entries during decoding.
The plans and rechecks are part of the timed Crystal
read. The figures apply to these warm, retained one-part scans.

The two fixtures matched the historical `data.bin` and RowBinary hashes below.
The no-overflow `data.mrk4` matched as well. Both fixture-backed public API
checks and the synthetic admission, source binding, and lifecycle checks passed
in the columnar and part-plan Release specs (18 examples).

| Evidence | SHA-256 |
| --- | --- |
| Crystal shared and columnar Release runner | `a80aff198b7e81cd661d937ced861199e85e48f082f0a7acaec13074369a6437` |
| Pinned native `readRows` runner | `373dde216e82b75d5ffe183e2dfbe16094ef4d24b20f92aa34d71e63336e4c17` |
| Overflow `data.mrk4` | `b5c2c2f6072c7c8c727cc1e73f191a55c16e5cdf0b2a6e4acaf4f1edf07ca27b` |

## Previous shared plan results

Warm reads on Apple M2 Max, macOS 26.6.2, Crystal 1.22.3 Release with LLVM
23.1.5 and Boehm 8.2.12 enabled. Each reader and worker count contributed 48
measured reads across eight fresh processes, with two warmups per process.
All 288 measured reads and 96 warmups returned exactly 848,918 oracle bytes
in mark order. The three post-open checksum corruption controls passed.

| Reader | Workers | Read p50 / p95, ms | Serialize p50 / p95, ms | Combined p50 / p95, ms | Boehm MiB / collections, median |
| --- | ---: | ---: | ---: | ---: | ---: |
| Crystal baseline `fac9472` | 1 | 28.986 / 31.506 | 9.341 / 10.563 | 38.267 / 41.399 | 73.54 / 3 |
| Crystal shared plan | 1 | 19.319 / 21.376 | 8.459 / 10.468 | 27.853 / 30.571 | 51.61 / 1 |
| ClickHouse `readRows` | 1 | 0.418 / 0.559 | 5.971 / 6.096 | 6.388 / 6.585 | — |
| Crystal baseline `fac9472` | 4 | 60.299 / 67.245 | 9.636 / 12.301 | 68.757 / 76.855 | 90.32 / 3 |
| Crystal shared plan | 4 | 38.135 / 44.777 | 9.185 / 10.904 | 46.687 / 53.338 | 51.63 / 1 |
| ClickHouse `readRows` | 4 | 0.197 / 0.277 | 6.008 / 6.236 | 6.225 / 6.439 | — |

The shared plan reduced Crystal read p50 by 33.4% at one worker and 36.8%
at four. Read p95 fell by 32.2% and 33.4%. Four workers still took 1.97× as
long as one at Crystal read p50, while ClickHouse read p50 was 2.12× faster.
Crystal read p50 was 46.2× and 193.7× the corresponding `readRows` latency.
With serialization included, the p50 ratios were 4.36× and 7.50×.

One plan was built inside each timed Crystal read, with a median of 2.531 ms
at one worker and 2.578 ms at four. Separate Crystal part/worker startup
medians were 1.440 and 1.604 ms. ClickHouse ATTACH medians were 13.052 and
13.091 ms, with reader/worker startup at 0.101 and 0.137 ms. ClickHouse
column reset medians were 0.015 and 0.016 ms.

A second v3 fixture used the same geometry and added five paths named
`overflow_0` through `overflow_4` to each source row. Their values were
`spill-{path_index}-{id % 43:02d}`. Three paths per row went into Advanced
SharedData. Both readers passed W1 and W4 bytewise checks on all 1,922,070
RowBinary bytes and rejected the post-open checksum mutation. The small
overflow run served as a correctness check.

| Evidence | SHA-256 |
| --- | --- |
| Crystal shared-plan release benchmark | `22206a6da4f7adbdcff6935b4629e661955690da664a27004708e978c9c718a8` |
| Crystal baseline release benchmark | `9c49d594b0e73a5cf2cd6f08d81529d857112c48dad5f9a9b5b367c517d0ad59` |
| Native uninstrumented runner | `4a820906c3dbdf9556b8bf1d5c7f3fb96cfe71b71c9e088b786069569746b2d8` |
| Overflow `data.bin` | `d99ddd6d2144615388982b267b20f14e4f56e4689f26faea922c2ab3fb5c82d5` |
| Overflow full ordered RowBinary | `3495978197741a4e241a2201bd92030afbb7590588bccb2ab3da107b1059d62b` |

The main fixture matches the `data.bin`, `data.mrk4`, and RowBinary hashes
below.

## Previous matched results

Warm single-part reads on an Apple M2 Max with macOS 26.6.2, Crystal 1.22.3
Release and Boehm 8.2.12 enabled. Each worker count used eight fresh pairs of
processes, two warmup scans and six measured scans per pair. All 192 timed
outputs, plus warmups, matched the 8,192-row ClickHouse RowBinary export.
The post-open corruption controls passed for both readers.

| Reader | Workers | Read p50 / p95, ms | Serialize p50 / p95, ms | Combined p50 / p95, ms | Boehm MiB / collections, median |
| --- | ---: | ---: | ---: | ---: | ---: |
| Crystal | 1 | 28.375 / 32.204 | 9.155 / 10.472 | 37.593 / 41.057 | 73.54 / 3 |
| Crystal | 4 | 55.733 / 68.221 | 9.616 / 11.604 | 66.410 / 77.732 | 90.32 / 3 |
| ClickHouse `readRows` | 1 | 0.415 / 0.500 | 6.014 / 6.176 | 6.403 / 6.621 | — |
| ClickHouse `readRows` | 4 | 0.193 / 0.369 | 6.033 / 6.220 | 6.225 / 6.570 | — |

The four-worker read median was 1.96× the one-worker median in Crystal and
0.47× in ClickHouse. Crystal's combined medians were 5.87× and 10.67× the
corresponding ClickHouse medians. The median Crystal worker/part preparation
was 1.425 ms at one worker and 4.054 ms at four. The native median ATTACH was
12.973/13.017 ms and reader/worker preparation was 0.091/0.151 ms. Native
output reset after serialization was 0.015/0.016 ms and is recorded separately.

| Evidence | SHA-256 |
| --- | --- |
| `data.bin` | `b1ec3b935fca8e6a3ae5c7878d5b66aadf7e108d32cf17650f638282d86d27c9` |
| `data.mrk4` | `1679893d60280a7708e6567298d244839a560922c2874d7829e40ace84785b6b` |
| Full ordered RowBinary | `23445f53dadbd87868504708018238132053838a0e0277a27254dac4c71a76b0` |
| Crystal release benchmark | `edf3e3c077305ef3adbf59b1bb780d581a4c1ce34142be11edd5e8904421ce11` |
| Native uninstrumented runner | `62d74642f949f49c811623a8fe59216cba3e42881c85b6746839189e7e0404e3` |
| Official ClickHouse fixture generator | `5bb43958f4c0806cc363b84b9858e7206e56ac80263a24acc704271322e531ae` |

## Crystal diagnostics

### Boehm and decoder stack samples

The uninstrumented `87bf8da` Release runner scanned the two hash-matched
fixtures with Boehm enabled. On macOS, `/usr/bin/sample PID 2 1 -file FILE`
sampled the retained runner three times per part and worker count. For each
file, a fresh interactive `columnar` runner completed two warmups and up to
24 `scan` commands while the sampler ran. Each scan passed the ordered
RowBinary check. The stack denominator is the number of sampled stacks in
`ObjectDocumentCodec.decode_core_with_budget` on the named JSON workers. It
excludes the idle workers, main thread, and Boehm marker threads. Fractions
are inclusive and can overlap. Blocked threads contribute to these counts.

| Compact part | Workers | JSON decode stacks | In Boehm | In a Boehm mutex wait | In a collection stack | Under `BinaryValue.new` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| No overflow | 1 | 444 | 45.9% | 3.4% | 16.4% | 31.1% |
| No overflow | 4 | 3,589 | 89.9% | 71.2% | 2.1% | 52.3% |
| SharedData overflow | 1 | 2,059 | 47.5% | 1.6% | 13.2% | 18.6% |
| SharedData overflow | 4 | 12,040 | 88.1% | 65.6% | 1.5% | 17.0% |

With four workers, 2,551 of 2,557 mutex-wait stacks without overflow and
7,881 of 7,900 with overflow lacked a collection frame. The no-overflow
stacks mostly waited in `GC_generic_malloc_many`, which refills per-thread
free lists. On overflow, `BinaryBulkDecoder.child_path` appeared in 23.7%
of the one-worker decode stacks and 49.9% of the four-worker decode stacks.
At four workers it was an ancestor of 4,399 mutex waits outside collection.
In that revision, the Dynamic bulk row loop rebuilt stream names and looked
up discriminator and arm cursors on each value. The stack fractions measure
sampled thread occupancy. Use elapsed measurements for collector pauses
and wall-time changes.

### What the ClickHouse reader does

The pinned native Compact reader installs a substream mark-seek callback. For
the entire Advanced SharedData column, it reads the per-chunk path dictionaries,
seeks past flattened per-path Data and its metadata, and reads Copy offsets,
path indexes, and serialized values directly into column buffers. Ordinary
declared and Dynamic paths also deserialize directly into their destination
columns, with one serializer call per path per granule. The native reader can
defer interpreting SharedData scalar payloads until a consumer needs them.
[Compact mark seeks](https://github.com/ClickHouse/ClickHouse/blob/d9bcb5ab007f0f6299f7f973f2642245bab3d028/src/Storages/MergeTree/MergeTreeReaderCompact.cpp#L256-L267),
[Advanced SharedData](https://github.com/ClickHouse/ClickHouse/blob/d9bcb5ab007f0f6299f7f973f2642245bab3d028/src/DataTypes/Serializations/SerializationObjectSharedData.cpp#L1550-L1766),
[ordinary JSON paths](https://github.com/ClickHouse/ClickHouse/blob/d9bcb5ab007f0f6299f7f973f2642245bab3d028/src/DataTypes/Serializations/SerializationObject.cpp#L1126-L1163).

The Copy storage route also serves full-document reads. For a named path,
Advanced SharedData can seek to the corresponding Data spans. At the query
plan level, eligible `LIMIT` queries carry row indexes through filtering or
sorting and fetch the deferred columns for the selected rows. The full
`id, doc` `readRows` schedule here retains every row.
[SharedData path selection](https://github.com/ClickHouse/ClickHouse/blob/d9bcb5ab007f0f6299f7f973f2642245bab3d028/src/DataTypes/Serializations/SerializationObjectSharedData.cpp#L1476-L1485),
[query-plan lazy materialization](https://github.com/ClickHouse/ClickHouse/blob/d9bcb5ab007f0f6299f7f973f2642245bab3d028/src/Processors/QueryPlan/Optimizations/optimizeLazyMaterialization.cpp#L748-L787).

At `87bf8da`, Crystal decoded each Copy value into a `BinaryValue`. The reader
independently decodes per-path Data into temporary Dynamic values and compares
exact types, values, and presence before yielding a batch. Ordinary typed and
Dynamic columns still construct per-value objects. The part plan reopens source
metadata and rehashes its authenticated frame set before delivering a batch. These
checks cover valid-checksum Copy/Data disagreements and in-place source
changes as well as failed compression checksums. Moving decode and comparison
to bound column buffers can reduce object churn while preserving these checks.
[Crystal Copy decoder](../src/crystal-click/internal/object_shared_copy_codec.cr#L190-L246),
[Copy/Data check](../src/crystal-click/internal/object_shared_advanced_chunk_codec.cr#L630-L697),
[source validation](../src/crystal-click/internal/compact_static_json_advanced_part_plan.cr#L259-L283).

### Native compressed-frame coverage

An isolated ClickHouse 26.10.1.1201 server attached the exact two fixtures.
With `checksum_on_read=1` it selected one part and four marks per query. Each
ordered `id, toJSONString(doc)` RowBinary result matched the reference bytes.
The SQL profile counters below are query-wide. A single data reader appeared
in the thread log with `max_threads=4`. The
[direct `readRows` results](#direct-shareddata-columnar-results) provide the
previous worker-matched timing comparison.

| Compact part | Crystal `data.bin` blocks | Crystal inflated bytes | Native query blocks | Native query inflated bytes |
| --- | ---: | ---: | ---: | ---: |
| No overflow | 8 | 471,803 | 12 | 475,459 |
| SharedData overflow | 16 | 1,557,142 | 16 | 1,265,710 |

The frame headers and MRK4 substream offsets account for the difference. Each
overflow mark contains one full 73,772-byte inflated frame entirely inside
`doc.object_shared_data.1.data`. The other frame containing the end of Data
also contains Copy. Excluding only the four Data-only frames gives 12 blocks
and 1,262,054 inflated bytes from `data.bin`, a reduction of 295,088 bytes.
The remaining query-wide counters add the same four blocks, 3,494 compressed
bytes and 3,656 inflated bytes on both parts. Skipping Data therefore saves
deserialization and also avoids inflating those four whole frames in this
layout. Substream placement determines the physical savings.

On a disposable overflow part after open, flipping the checksum byte at
`data.bin[30030]` in the first Data-only frame left the native RowBinary and
compressed counters identical. Flipping `data.bin[0]` in the first retained
ID frame raised native checksum error 40. Crystal rejected the Data-only
mutation at both worker counts. The controls restored the original part
hashes. The native counters measure decoding of compressed blocks. An OS
buffered read can still cover the bytes of a skipped block.

### Instrumented stage counters

Use an isolated source copy for the diagnostic hooks. The `columnar` backend
accepts one or four workers. `none`, `first`, and `all` select 0, 1, or 4
marks. The full-window read and initial source validation happen during
part plan preparation. The source recheck timer includes that validation
and each validation after worker output. Checksums and LZ4 are nested within
those stages. Path timers live in individual worker slots. Use the slowest
worker per scan for elapsed stage comparisons and the sum for aggregate worker
work. Run the stock binary alongside the instrumented binary to measure the
effect of instrumentation on elapsed time.

```sh
mkdir "$bench_work/diagnostic-src"
git archive HEAD src benchmarks/compact_json_scan_probe.cr | tar -x -C "$bench_work/diagnostic-src"
python3 -B scripts/instrument_compact_json_probe.py "$bench_work/diagnostic-src"
TMPDIR="$bench_work/tmp" CRYSTAL_CACHE_DIR="$bench_work/cache" \
  crystal build --release -Dpreview_mt -Dexecution_context \
    -Dcompact_json_scan_diagnostic \
    "$bench_work/diagnostic-src/benchmarks/compact_json_scan_probe.cr" \
    -o "$bench_work/diagnostic-probe"

for bench_fixture in fixture overflow-fixture; do
  bench_part="$bench_work/$bench_fixture/0_1_1_0"
  python3 -B scripts/compact_json_scan_benchmark.py \
    --part "$bench_part" --oracle "$bench_part.rowbinary" \
    --crystal-bin "$bench_work/diagnostic-probe" --crystal-backend columnar \
    --baseline-crystal-bin "$bench_work/crystal-probe" --baseline-crystal-backend columnar \
    --scratch "$bench_work" --output "$bench_work/$bench_fixture-phases.json"
  for bench_workers in 1 4; do
    for bench_selection in none first; do
      "$bench_work/diagnostic-probe" columnar "$bench_part" \
        "$bench_part.rowbinary" "$bench_workers" "$bench_selection" retained 1 7
    done
  done
done
```

An empty result in Crystal still runs the whole-grid JSON validation. An empty
native schedule issues no `readRows` calls. For nonempty schedules, both
readers authenticate the frames they decode. The shared Crystal plan verifies
the authenticated source before releasing each retained batch.

### Baseline stage measurements

Both Crystal binaries were built from `87bf8da` using Crystal 1.22.3
Release, LLVM 23.1.5 and Boehm 8.2.12 on an Apple M2 Max. The full selections
used eight alternating blocks of two warmups and six timed scans. All 384
timed reads and 128 warmups matched ordered RowBinary, the assigned marks,
and the retained worker IDs. Eight post-open first-frame mutations failed
with checksum errors. The diagnostic runner also rejected an oracle of the
original length with one changed byte. The `none` and `first` controls each
used seven timed scans after one warmup per part and requested worker count.
These controls matched the corresponding RowBinary prefix.

| Compact part | Workers | Stock read p50 / p95, ms | Stock read + RowBinary p50 / p95, ms | Boehm read MiB / collections, p50 |
| --- | ---: | ---: | ---: | ---: |
| No overflow | 1 | 9.901 / 10.659 | 16.936 / 18.146 | 21.411 / 1 |
| No overflow | 4 | 17.395 / 19.813 | 24.492 / 28.021 | 21.420 / 1 |
| SharedData overflow | 1 | 36.780 / 39.005 | 54.874 / 59.746 | 92.269 / 2 |
| SharedData overflow | 4 | 76.629 / 81.539 | 95.032 / 101.230 | 92.286 / 2 |

Instrumented read medians moved by −0.58% to +2.05% across the paired cells.
Use these instrumented medians for stage attribution. The coordinator wait
includes active worker work. Its difference from the slowest worker's elapsed
time was 0.013–0.020 ms when comparing the cell medians.

| Compact part | Workers | Shared plan | Source checks | CityHash | LZ4 | Dispatch | Wait for worker results |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| No overflow | 1 | 2.631 | 0.963 | 0.123 | 0.132 | 0.003 | 6.694 |
| No overflow | 4 | 2.640 | 1.004 | 0.123 | 0.133 | 0.008 | 14.283 |
| SharedData overflow | 1 | 6.017 | 1.015 | 0.148 | 0.187 | 0.003 | 30.364 |
| SharedData overflow | 4 | 6.107 | 1.064 | 0.149 | 0.185 | 0.010 | 69.297 |

Times above are p50 in milliseconds, and the stages overlap. The part plan
includes LZ4 and the first source check. CityHash includes the initial frame
checks and the hashes inside all later source checks. The full scan validates
the source five times and rehashes 40 or 80 frames by fixture. Every selection
inflates the full 8 or 16 frames once. The empty selection took 3.04–3.47 ms
without overflow and 7.77–8.22 ms with overflow, with no value decoding on
the workers.

| Compact part | Workers | Slowest worker | Ordinary path decode | SharedData Copy decode | SharedData Data decode | Copy/Data equality |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| No overflow | 1 | 6.681 | 5.806 | 0.110 | 0 | 0 |
| No overflow | 4 | 14.267 | 13.801 | 0.028 | 0 | 0 |
| SharedData overflow | 1 | 30.344 | 8.241 | 5.289 | 12.277 | 3.415 |
| SharedData overflow | 4 | 69.279 | 6.682 | 17.520 | 42.127 | 1.914 |

Times are p50 in milliseconds from the slowest worker in each sample. Ordinary
path decode times exclude appending the values to the output. The overflow
case decodes and compares 24,576 SharedData cells across the part. The `first`
case has one active worker for either requested worker count. On overflow its
Data decode takes 4.20–4.25 ms for one mark and rises to 42.13 ms on the slowest
worker when four workers decode one mark each. The allocation volume across
all marks barely changes by worker count. The wait stacks show where much
of this concurrency cost lands. See the follow-up
[Dynamic substream binding results](#dynamic-substream-binding-results).

| Evidence | SHA-256 |
| --- | --- |
| Stock `87bf8da` Release runner | `7bb7195263ebc64a3e54b00748f53c60e0c4663075a5f74c2b9aaed4baf155db` |
| Stage diagnostic Release runner | `7129028350b16d92edf2fc145d8103d7317c82454ae7a9234caf5d90df52363d` |

### Overflow profile after Dynamic binding

The follow-up profiled `d0f23a3` on the same 8,192-row overflow part, with
the same `data.bin`, `data.mrk4`, and ordered RowBinary SHA-256 values as
the [binding comparison](#dynamic-substream-binding-results). Both runners
used Crystal 1.22.3 Release, LLVM 23.1.5, and Boehm 8.2.12 on the shared
Apple M2 Max host. Eight alternating blocks gave 48 timed scans and 16
warmups per runner and worker count. The driver verified exact RowBinary,
mark assignments, retained worker IDs, and the original part hashes.

| Workers | Stock read p50 / p95, ms | Stock read + RowBinary p50 / p95, ms | Read allocation p50 / p95, MiB | Read collections p50 / p95 |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 28.627 / 33.902 | 44.875 / 50.866 | 66.794 / 66.809 | 1 / 2 |
| 4 | 49.806 / 53.880 | 66.387 / 71.413 | 66.805 / 66.833 | 1 / 2 |

| Workers | Diagnostic read | Slowest worker | Ordinary path decode | SharedData Copy decode | SharedData Data decode | Copy/Data equality |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 29.203 / 37.735 | 21.659 / 29.360 | 7.700 / 13.524 | 5.443 / 7.833 | 3.426 / 5.958 | 3.275 / 5.471 |
| 4 | 50.037 / 56.331 | 42.977 / 48.339 | 14.610 / 21.026 | 18.437 / 21.870 | 7.620 / 10.634 | 1.831 / 2.622 |

Times are p50 / p95 in milliseconds. Stage timers report elapsed time for
the slowest worker in each scan, including allocator waits. Diagnostic read
p50 was 2.0% and 0.5% higher than stock and p95 was 11.3% and 4.5% higher
at one and four workers, respectively. Each diagnostic scan inflated 16 LZ4
frames, rechecked those frames five times, and decoded and compared 24,576
path rows. The `first` control used one active worker for either request, one
warmup, and seven timed scans. Copy medians were 2.871 and 2.894 ms. On
the same mark with all four workers active, Copy took 17.738 ms and Data
took 6.400 ms compared with 1.727 ms for Data in the four-worker `first`
control.

Three fresh two-second `/usr/bin/sample PID 2 1` captures per worker count
sampled the stock binary. Each runner completed two warmups and 24 checked
scans. The denominator counts stacks in
`ObjectDocumentCodec.decode_core_with_budget` on `compact-json-worker-*`
threads. The wait count uses a
`__psynch_mutexwait` leaf under a Boehm frame and the pthread mutex path.

| Workers | Decode stacks | Boehm mutex waits by capture | Boehm mutex waits, pooled | In a collection stack, pooled |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 1,315 | 2/441, 1/433, 2/441 | 5/1,315 (0.4%) | 130/1,315 (9.9%) |
| 4 | 9,974 | 2,155/3,157, 2,360/3,481, 2,267/3,336 | 6,782/9,974 (68.0%) | 162/9,974 (1.6%) |

At four workers, 6,625 mutex samples were under `GC_generic_malloc_many`,
the thread-local free-list refill. Of the 6,782 wait samples, 6,767 had no
collection frame on that thread. The visible Copy value decode frame
accounted for 3,213 waits, and the per-path Data decode frame for 1,107.
The stack counts measure thread occupancy. The elapsed stage timers include
time spent waiting. Relative to the earlier `87bf8da` profile, Data fell
from 42.127 to 7.620 ms at four workers across runs, and Copy had the
largest stage median in the new four-worker profile.

Both runners at both worker counts rejected post-open checksum mutations at
`data.bin[0]` and `data.bin[30030]` and a one-byte change to the same-length
RowBinary oracle. Thirteen focused Release examples in
[`object_shared_advanced_direct_columns_w263_spec.cr`](../spec/object_shared_advanced_direct_columns_w263_spec.cr)
and [`compact_shared_advanced_json_part_plan_spec.cr`](../spec/compact_shared_advanced_json_part_plan_spec.cr)
passed, covering valid but disagreeing Data streams, missing Copy cells,
and source changes between callbacks.

| Evidence | SHA-256 |
| --- | --- |
| Stock Release runner | `41ae3224113d20d36cfc640818b37070cd3c7892496791942823e3a00561ea49` |
| Diagnostic Release runner | `d3cdbac6a51496c12d6dd007ecc3eb2a39af56ec24ab27d8fc1c5fffd4875dab` |
| Matched timing report | `1ce3affc98a012679581b8b09f1e4eafbbe623cce5304e1049f65ca8f6cd5f13` |

### SharedData Copy String slices

The columnar reader borrows top-level primitive `String` payloads from the
prepared Copy values lane. It bounds each length prefix and payload by the
declared envelope, then compares presence, type, length and bytes with
the per-path Data before delivery. Other Copy types use the recursive codec.
`with_cell_at` exposes read-only bytes during the callback. `value_at` and
`snapshot` give the caller owned values. The prepared lane accounts for
the borrowed payload and the column accounts for the inline cell slot.

Both `columnar` runners read the same 8,192-row overflow part used in the
preceding profile. The `e2571d1` baseline and the updated build used Crystal
1.22.3 Release with `-Dpreview_mt -Dexecution_context`, LLVM 23.1.5, and
Boehm 8.2.12 on the shared Apple M2 Max host. The read timer includes plan
preparation, decoding, Copy/Data comparison and source checks. The combined
timer adds ordered RowBinary serialization. The updated serializer escapes
borrowed String bytes directly with the Crystal JSON builder. Both runners
reuse their worker threads within a block and verify the ClickHouse
26.10.1.1201 oracle after every sample.

Eight interleaved blocks used two warmups and six timed scans per build and
worker count. Each of the 192 timed scans matched the 1,922,070-byte
RowBinary oracle and the same four positive marks. Times and allocated
bytes are per scan. The read allocation counters include all workers.

| Workers | Read p50 / p95, ms before → after | Read + serialize p50 / p95, ms before → after | Boehm read allocation p50 / p95, MiB before → after | Boehm read collections p50 / p95 before → after |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 28.219 / 31.084 → 21.424 / 22.813 | 43.731 / 48.406 → 35.436 / 38.152 | 66.791 / 66.811 → 50.294 / 50.314 | 1 / 2 → 2 / 2 |
| 4 | 53.429 / 58.486 → 39.418 / 46.385 | 70.274 / 76.586 → 54.457 / 61.033 | 66.807 / 66.836 → 50.310 / 50.336 | 1 / 3 → 2 / 4 |

All eight block read medians improved at each worker count. The updated
read was faster in 48 of 48 matched pairs with one worker and 47 of 48
with four. Read allocation p50 fell 24.7% at each worker count. Allocation
p50 through serialization fell from 99.804 to 82.556 MiB with one worker
and from 99.821 to 82.573 MiB with four. The four-worker read median was
1.84 times the one-worker median after the change. The median of the
slowest worker's elapsed decode interval was 31.890 ms at four workers,
compared with 14.281 ms for one worker decoding all four marks. This probe
measures retained worker dispatch and one result per worker. The public
callback scan acknowledges each batch window separately.

A two-block control on the no-overflow fixture gave 12 scans per build
and worker count. Read allocation medians stayed within 0.003 MiB of
baseline. Read p50 / p95 moved from 9.499 / 10.259 to 9.413 / 9.809 ms at
one worker and from 18.384 / 21.264 to 18.641 / 20.509 ms at four. Combined
p50 rose from 25.367 to 25.933 ms at four workers. The short control has
mixed paired latency results on the shared host. The inline cell adds
16 bytes per slot even for owned values, and the workspace bound charges
the actual slot width.

Both builds at both worker counts rejected post-open checksum mutations
at `data.bin[0]` and `data.bin[30030]` on the overflow part, plus a one-byte
change to the same-length RowBinary oracle. All 30 focused Release examples
passed, including both ClickHouse fixture cases through the public callback
API. The specs cover unusual String bytes, a VarUInt truncated at the
envelope boundary, byte budgets, validly encoded Copy/Data type and payload
disagreements, retention across batch reuse, and source checks between
callbacks.

| Evidence | SHA-256 |
| --- | --- |
| `e2571d1` Release runner | `3621af0c8ee86833824bc2f316a37d4d603fe382c230b0303fbaf479f878b529` |
| Copy String slices Release runner | `913532d9165e055cece07ac46e40faeb7649a61b202b0fa794dd6325eab70493` |
| Matched overflow report | `9dd98f0eda1c324735c921f257e3770eb14a2c0a84e7bc328f8ca0a5abf68973` |
| No-overflow control report | `4cf8a41aede33d6fa9a694f62cd194dc38d6a7605ab906b3e8c91800ad662018` |

### Overflow profile after Copy String slices

The stock and stage-diagnostic Release runners used `05ee0c7` on the same
8,192-row overflow part and four 2,048-row marks as the preceding profile.
ClickHouse 26.10.1.1201 regenerated matching `data.bin`, `data.mrk4`, and
ordered `id, toJSONString(doc)` RowBinary SHA-256 values. Both runners used
Crystal 1.22.3, LLVM 23.1.5, and Boehm 8.2.12 on Apple M2 Max with macOS
26.6.2 and `-Dpreview_mt -Dexecution_context`.

Eight interleaved blocks gave 48 timed scans and 16 warmups per runner and
worker count. All 192 timed outputs matched the 1,922,070-byte RowBinary
oracle byte for byte. Read time includes part preparation, columnar decode,
Copy/Data comparison and source checks. The combined timer also includes
ordered RowBinary serialization. Verification of the serialized bytes follows
each sample. The allocation counters cover the read interval across the
whole process.

| Workers | Stock read p50 / p95, ms | Stock read + RowBinary p50 / p95, ms | Read allocation p50 / p95, MiB | Read collections p50 / p95 |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 23.107 / 26.456 | 37.990 / 43.895 | 50.291 / 50.313 | 1 / 2 |
| 4 | 40.569 / 53.668 | 55.883 / 69.400 | 50.313 / 50.342 | 1.5 / 4 |

| Workers | Diagnostic read | Slowest worker | Ordinary path decode | Copy decode | Data decode | Copy/Data equality |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 23.772 / 27.305 | 15.592 / 17.524 | 8.160 / 9.775 | 1.323 / 1.572 | 3.950 / 6.138 | 0.708 / 0.968 |
| 4 | 40.832 / 46.512 | 32.734 / 37.431 | 18.111 / 24.137 | 0.306 / 0.705 | 13.168 / 15.978 | 0.334 / 0.599 |

Stage times are p50 / p95 in milliseconds for the slowest worker in
each scan and include time waiting on the allocator. Percentiles across
stages describe separate distributions. Diagnostic read p50 was 2.9% above
stock with one worker and 0.6% above with four. The four-worker diagnostic
p95 was 13.3% lower than stock in this shared-host run. Use the stock read
series for latency comparisons and the diagnostic series to locate work.
Each diagnostic scan inflated 16 LZ4 frames, checked their source five
times, and decoded and compared 24,576 SharedData path rows.

Copy decode p50 moved from 18.437 to 0.306 ms on the slowest of four
workers across the two profiles. Data verification and ordinary decode
now dominate the worker's measured phases. Data decode includes the
path cursor setup and value construction. Ordinary decode includes
declared typed and promoted Dynamic paths. At four workers, the largest
ordinary path medians were `dynamic_flag` at 4.973 ms and `rank` at
4.625 ms. These phases include allocator waits, and the profile does not
attribute allocated bytes to individual paths.

The one-mark `first` control used one active worker for either request
count and matched the first 479,497 bytes of the full oracle. With four
workers requested, seven control scans gave Copy, Data, and ordinary
decode medians of 0.296, 1.435, and 2.362 ms. Worker 0 processed the same
mark in the four-active-worker run at 0.304, 11.661, and 18.955 ms,
respectively. The control compares the same logical mark with one or four
workers active. It uses a separate timing series on the shared host.

Three fresh two-second `/usr/bin/sample PID 2 1 -file FILE` captures per
worker count sampled the stock binary. Each runner completed two warmups
and 24 checked scans. Counts use exclusive stack weights on named
`compact-json-worker-*` threads under
`ObjectDocumentCodec.decode_core_with_budget`. A Boehm wait is a
`__psynch_mutexwait` leaf with pthread mutex and libgc ancestors.

| Workers | Decode stacks | Boehm mutex waits by capture | Boehm mutex waits, pooled | In a collection stack, pooled |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 891 | 1/293, 3/288, 7/310 | 11/891 (1.2%) | 138/891 (15.5%) |
| 4 | 4,970 | 1,091/1,652, 1,032/1,505, 1,228/1,813 | 3,351/4,970 (67.4%) | 136/4,970 (2.7%) |

At four workers, 3,098 of the 3,351 waits were under
`GC_generic_malloc_many`, the thread-local free-list refill. One wait
included a collection frame. Visible Data decoder frames accounted for
1,568 waits, ordinary decode frames for 793, and Copy decoder frames for
two. Inlining leaves some stacks without a visible owning stage. These
percentages describe sampled worker occupancy. The stock read median and
p95 were 1.76 and 2.03 times the one-worker times.
[Boehm free-list refill](https://github.com/bdwgc/bdwgc/blob/v8.2.12/include/gc_inline.h#L87-L104).

Both runners at both worker counts rejected post-open checksum mutations
at `data.bin[0]` and at `data.bin[30030]` in a Data-only frame, and
rejected a one-byte change to the same-length RowBinary oracle. The
original part hashes were restored after each mutation. All 19 focused
Release examples passed, including validly encoded Copy/Data type and
payload disagreements, absent Copy cells, and source validation between
split-batch callbacks.
[Direct column checks](../spec/object_shared_advanced_direct_columns_w263_spec.cr),
[part plan checks](../spec/compact_shared_advanced_json_part_plan_spec.cr).

The first candidate to measure is a checked Data cursor for scalar
`String` arms. Consume discriminators and sizes in row order and compare
borrowed Data bytes with the existing Copy cells before delivery. This can
remove temporary Dynamic wrappers, child arrays, and String payload copies.
Keep exact presence, type, budget, and source validation and use the
recursive decoder for other layouts. If a path needs reusable scratch,
store row or type indexes, byte offsets, and lengths in a bounded
worker-local array of structs. Keep the prepared lane alive while borrowing
bytes from it.
[Data verification](../src/crystal-click/internal/object_shared_advanced_chunk_codec.cr#L630-L735),
[Data path decoder](../src/crystal-click/internal/object_shared_path_codec.cr#L241-L343).

Ordinary fields have the largest remaining phase on this fixture. Start
with the `Nullable(UInt32)` `rank` path and scalar arms of `dynamic_flag`.
Write primitive values, presence bits, and type tags into reusable column
buffers. The existing Copy cell already stores a struct inline, and
the field column already reuses its backing arrays. Removing the
per-occurrence `BinaryValue` and its owned payloads targets the remaining
allocation hot path. Measure allocated bytes and four-worker read p95
against the same marks and verification again after each change.
[Ordinary decode and column append](../src/crystal-click/internal/object_document_codec.cr#L1049-L1120),
[columnar cells](../src/crystal-click/internal/compact_json_columnar_cell.cr#L5-L16).

| Evidence | SHA-256 |
| --- | --- |
| Stock Release runner | `61160c1bc5b32bcc13b508c891de1a184b4563378bb510ba1f8cfabffd97b896` |
| Diagnostic Release runner | `86456a7e0370e3eb7bc681499f93d197ba4a5cbf27f4c8ca18ba34469121b773` |
| Matched timing report | `fbdb2dcc96929acdb217a712f216dca86de88b4785ee0f37dc67170fa581f9a6` |

### SharedData Data String slices

The columnar verifier reads exact Dynamic `String` values as read-only
slices of the normalized Data lanes. It compares presence, type, and bytes
with the retained Copy cells before the batch callback. For these values,
it constructs neither an owned String `BinaryValue` nor a Dynamic wrapper.
Both the ordinary String arm and exact String inside SharedVariant use
the existing tape reader, length checks, and codec accounting. All other
actuals keep the recursive value decoder. The comparison result holds its
lane owner until verification completes. It charges the actual size of
the temporary row slots to the columnar workspace budget.
[Data verifier](../src/crystal-click/internal/object_shared_advanced_chunk_codec.cr),
[Dynamic decoder](../src/crystal-click/internal/binary_bulk_decoder.cr).

The measured Compact part carries 8,192 rows across four positive marks.
The three overflow paths on each mark all use ordinary sized String
streams, for 24,576 values. The SharedVariant String branch is exercised
by a separate spec. The baseline `05ee0c7` has the same production code
as `1d9375e`. Both stock columnar runners use Crystal 1.22.3 Release,
LLVM 23.1.5, and Boehm 8.2.12 on Apple M2 Max with macOS 26.6.2.

In each cell the retained runners alternated within eight blocks, with
two warmups and six timed scans per build per block. The read includes
part-plan preparation, decode, and source checks. The combined measurement
adds RowBinary serialization. All 192 timed outputs matched the ordered
ClickHouse RowBinary export byte for byte. Background jobs remained active
on the host.

| Workers | Read p50 / p95, ms before → after | Boehm read allocations p50 / p95, MiB before → after | Read + serialize p50 / p95, ms before → after |
| ---: | ---: | ---: | ---: |
| 1 | 20.988 / 24.511 → 18.945 / 23.606 | 50.290 / 50.315 → 39.929 / 39.947 | 34.081 / 38.365 → 34.199 / 41.853 |
| 4 | 35.743 / 42.430 → 26.101 / 29.555 | 50.305 / 50.332 → 39.947 / 39.977 | 49.114 / 57.647 → 40.513 / 45.268 |

The candidate read faster in 42 of 48 pairs at one worker and in all
48 at four workers. Read allocations fell by 20.6% at both worker counts.
The median number of collections during the read was 2 → 3 at one worker
and 2 → 1 at four. The four-worker read median fell from 1.70× to 1.38×
the one-worker median. With serialization included, p95 rose 9.1% at
one worker and fell 21.5% at four workers.

Three separate `/usr/bin/sample PID 2 1 -file FILE` captures per build and
worker count used fresh retained runners. Each runner completed two warmups
before launching the sampler and issued 24 RowBinary-checked scans while
the sampler was alive. The denominator counts samples on named
`compact-json-worker-*` threads in
`ObjectDocumentCodec.decode_core_with_budget`. A mutex wait has a
`__psynch_mutexwait` leaf and both pthread mutex and Boehm frames.

| Workers | Boehm mutex waits / decode samples before → after | Waits in free-list refill before → after | Waits with a visible Data decoder frame before → after |
| ---: | ---: | ---: | ---: |
| 1 | 7/596 (1.2%) → 12/618 (1.9%) | 7 → 12 | 2 → 0 |
| 4 | 4,623/6,416 (72.1%) → 3,283/4,744 (69.2%) | 4,445 → 3,184 | 1,783 → 38 |

The percentages describe sampled worker occupancy. At four workers, 97.0%
of the remaining mutex samples include `GC_generic_malloc_many`, which
refills the thread-local free list. Four of the 3,283 remaining mutex
samples include a collection frame. Data attribution requires a visible
path decoder frame, so inlining can affect that count.

At both worker counts, both stock runners rejected post-open mutations
at `data.bin[0]` and `data.bin[30030]`, the latter in a Data-only frame.
They also rejected an otherwise identical RowBinary oracle with one
byte changed. The part and oracle used for measurement match their
original hashes.

The grouped Release run passed all 50 examples with both native
fixtures enabled. The direct SharedData checks reject valid Data whose
type or value disagrees with Copy, and reject nonminimal VarUInt and
trailing bytes in the SharedVariant String envelope. The mixed ordinary
String, UInt64, and absent rows match the baseline codec budget counters.
[Direct SharedData checks](../spec/object_shared_advanced_direct_columns_w263_spec.cr),
[callback checks](../spec/compact_shared_advanced_json_columnar_spec.cr).

| Evidence | SHA-256 |
| --- | --- |
| `05ee0c7` stock Release runner | `d9e327f5c2461aa6dcd22f5f60c526d052e2cddb1b1a3eaa9b21c6a13964804b` |
| Data slice stock Release runner | `bc42a9a62e54d95495cda992d9237ce802b76b2f9050546cb5c3a1ba0427190c` |
| Matched timing report | `b2815f8bbd17b6a02ef51aab9710076f751245e05b5bc750d6bbdce1c27aaebd` |
| Twelve raw stack profile checksums, sorted by capture path | `1d8e435f9aee30901da15fdb7f7bc08366871d8a53777264cbe3b41ce21dfa40` |
| Twelve rejection controls report | `78ea633a9d9cd1acf6e1da9fe078476532a5cc635b19eda3a6aea7983731c36c` |
| Ordered ClickHouse RowBinary export | `3495978197741a4e241a2201bd92030afbb7590588bccb2ab3da107b1059d62b` |

### Declared Nullable(UInt32) slices

The columnar scan decodes declared `Nullable(UInt32)` paths such as `rank`
into reusable `Slice(UInt32)` values and a byte-per-row NULL map. It consumes
the physical payload even where the map is `1`. The direct decoder uses the
same role and mark grid validation and charges the same nodes, elements, and
wire bytes as recursive Bulk decoding. Both slices expose the active callback
window. A snapshot copies that window into its own buffers, and callers can
still materialize individual cells through `value_at`.
[Direct decoder](../src/crystal-click/internal/binary_bulk_decoder.cr),
[callback API](COMPACT_TYPED_READER_FRONTIER.md#borrowed-columnar-json-batches).

The stock `04b421f` and slice runners use the same retained worker schedule on
the four-mark, 8,192-row SharedData overflow fixture. Both use Crystal 1.22.3
Release, LLVM 23.1.5 and Boehm 8.2.12 on an Apple M2 Max with macOS 26.6.2.
Each build and worker count contributed 48 timed scans across eight
interleaved blocks, with two warmups per build per block. The probe retains
one output arena per assigned mark for ordered serialization. Read time
includes the complete part plan and source checks. The combined measurement
adds RowBinary serialization, which reads `rank` through the new typed views
on the slice runner. All 192 timed results matched the ClickHouse
26.10.1.1201 RowBinary export byte for byte. Background jobs remained active
on the host.

| Workers | Read p50 / p95, ms before → after | Boehm read allocations p50 / p95, MiB before → after | Read + serialize p50 / p95, ms before → after |
| ---: | ---: | ---: | ---: |
| 1 | 19.616 / 22.059 → 16.627 / 19.340 | 39.927 / 39.949 → 35.600 / 35.621 | 35.341 / 42.840 → 30.693 / 36.419 |
| 4 | 26.659 / 29.984 → 21.934 / 25.546 | 39.945 / 39.977 → 35.614 / 35.641 | 42.207 / 48.111 → 36.432 / 42.390 |

The slice runner read faster in 45 of 48 pairs at one worker and in 44 of
48 at four. Median observed read allocation fell 4.33 MiB, or 10.8%, at
both worker counts. The four-worker read median was 1.32× the one-worker
median on this part.

Three fresh `/usr/bin/sample PID 2 1 -file FILE` captures per build and worker
count issued 24 RowBinary-checked scans each after two warmups. Count only
decode samples on named `compact-json-worker-*` threads with an
`ObjectDocumentCodec.decode_core_with_budget` frame. A Boehm mutex wait
has a kernel `__psynch_mutexwait` leaf with pthread mutex and Boehm frames.

| Workers | Boehm mutex waits / decode samples before → after | Waits in free-list refill before → after |
| ---: | ---: | ---: |
| 1 | 15/711 (2.1%) → 4/608 (0.7%) | 14 → 4 |
| 4 | 3,379/4,929 (68.6%) → 2,534/3,769 (67.2%) | 3,278 → 2,440 |

These proportions describe sampled worker occupancy. At four workers,
96.3% of the remaining Boehm mutex samples have a `GC_generic_malloc_many`
frame, which refills the thread-local free list.

Both builds rejected mutations at `data.bin[0]` and `data.bin[30030]`
after opening the part, including the Data-only frame at offset 30030.
Both also rejected a same-length RowBinary oracle with one byte changed.
These twelve rejection controls used disposable copies.

The grouped Release suite passed all 54 examples with both native fixtures.
The direct decoder matched recursive values and budget counters, including
consumption of a nonzero nested payload under NULL. The tests cover malformed
lanes, read-only split views, buffer reuse, detached snapshots, and rejection
of Copy/Data disagreements in value, type, and presence.
[Columnar scan and lane checks](../spec/compact_shared_advanced_json_columnar_spec.cr),
[Direct SharedData checks](../spec/object_shared_advanced_direct_columns_w263_spec.cr).

| Evidence | SHA-256 |
| --- | --- |
| `04b421f` stock Release runner | `92bf8899fdbe712cd990baf37321e000a499b7dc3d83a45f66aed018095281c8` |
| Declared `Nullable(UInt32)` slice runner | `b54ccef5679ac17ca1df3f2831835c05695cfa37ad32b99e0c0b84b7cbc71c95` |
| Matched timing report | `a828e1cd7f914c78b968affa18906fedf8338c7ccfbd51d106c421a5021e35e7` |
| Newline-separated raw stack profile checksums, sorted by capture path | `4487b1e6a7f481ba24bf919d12aa79960c28678dd170c30f62d28454bcd42d47` |
| Twelve rejection controls report | `6c5eacc0554d130263c33d2502738478575762884c77afbf678f210f5034f3ca` |
| Grouped Release spec output | `1aeee0eae56b4cc234baf45690a23ac1a4e2cce711d0c370d629ec77b3ab04d5` |
| Ordered ClickHouse RowBinary export | `3495978197741a4e241a2201bd92030afbb7590588bccb2ab3da107b1059d62b` |

### Ordinary scalar cursors and Bool storage

The bulk decoder binds each ordinary scalar root's data and optional
String sizes cursors once per nonempty mark. Decoded Bool values reuse
the validated type descriptor and the canonical read-only byte for
their value. Each cell keeps its own `BinaryValue` identity, and
`bytes` returns a detached copy. Stream extent checks and codec budget
receipts are preserved.
[Bulk decoder](../src/crystal-click/internal/binary_bulk_decoder.cr),
[scalar regression checks](../spec/binary_bulk_w122_spec.cr).

The matched Release comparison against `76e0f24` uses the same four
marks, 8,192 rows, and retained worker schedule on the SharedData overflow
part, with Crystal 1.22.3, LLVM 23.1.5, and Boehm 8.2.12 on an Apple M2
Max with macOS 26.6.2. The data, marks, and ordered RowBinary export match
the earlier overflow fixture hashes. Each build and worker count contributed
48 timed scans across eight interleaved blocks with two warmups per build
per block. Read time includes preparing the authenticated part plan and
validating source checksums between batches. All 192 timed scans matched
the ordered ClickHouse 26.10.1.1201 RowBinary export byte for byte.

| Workers | Read p50 / p95, ms before → after | Boehm read allocations p50 / p95, MiB before → after | Read + serialize p50 / p95, ms before → after |
| ---: | ---: | ---: | ---: |
| 1 | 16.030 / 17.447 → 13.462 / 14.659 | 35.598 / 35.623 → 29.973 / 29.991 | 29.431 / 32.595 → 26.120 / 28.349 |
| 4 | 23.505 / 32.474 → 15.957 / 19.882 | 35.616 / 35.638 → 29.987 / 30.025 | 36.952 / 45.886 → 29.004 / 34.313 |

Read time improved in all 48 pairs at both worker counts. Median Boehm
read allocation fell about 15.8%. The four-worker read median was 1.19×
the one-worker median on this part, compared with 1.47× before the change.
Median read collections stayed at one per scan at both worker counts.

The stack profile interleaves three fresh captures per build and worker
count. Each uses `sample PID 2 1` after two warmups and sends 24 scans
after the sampler announces startup. The retained readers check every
scan against RowBinary. Only `compact-json-worker-*` stacks under
`ObjectDocumentCodec.decode_core_with_budget` count toward decode samples.
Mutex samples have a kernel `__psynch_mutexwait` leaf below pthread
mutex and Boehm frames.

| Workers | Boehm mutex waits / decode samples before → after | Waits in free-list refill before → after |
| ---: | ---: | ---: |
| 1 | 14/534 (2.6%) → 4/380 (1.1%) | 14 → 4 |
| 4 | 2,633/3,892 (67.7%) → 1,315/2,001 (65.7%) | 2,523 → 1,191 |

At four workers, Bool descriptor construction accounted for 620 baseline
wait samples. The per-row String and scalar role interpolation helpers
accounted for 410. Both signatures fell to zero in the updated captures.
There were 972 remaining wait samples with a direct
`BinaryValue.new` caller in bulk decode and 179 under the validated
Bool factory. These counts describe sampled worker occupancy for equal
scan workloads. The timing comparison measures elapsed time separately.

Both builds rejected post-open checksum corruption at `data.bin[0]` and
at `data.bin[30030]`, which belongs to a Data-only frame. Both also rejected
a same-length RowBinary oracle with one changed byte at each worker count.
All twelve controls used disposable copies, and the measured part and
oracle still matched their original hashes.

All 60 grouped Release examples passed with both native fixtures enabled.
The suite checks Copy/Data disagreement in value, type, and presence, and
the new scalar tests cover exact budgets, selected mark windows, malformed
lanes, canonical Bool bytes, and detached byte access. On `76e0f24`, the
focused suite failed only at the new assertion for Bool descriptor reuse.

| Evidence | SHA-256 |
| --- | --- |
| `76e0f24` stock Release runner | `478a232e9dbbf4a47c7c58009169ee101f5d45c6434562515002dcbd17463862` |
| Bound scalar Release runner | `2d41aa08e9ee177f23d60c6f9462d6d8ae73ed352573cad2fd756f5385b8c858` |
| Matched timing report | `2dbd0ffc6e80275feccb32ec5f8034d91595f2f3737b5632753f564e17c9e28f` |
| Newline-separated raw stack profile checksums, sorted by capture path | `8e90a431108204af6e261cdca376af89159273423acb2394b6360cc8bdd1de08` |
| Twelve rejection controls report | `6e2c4603fcca661bd68859d48c0ec814f1234cf9bc74d522996a3a9c36c4adc0` |
| Grouped Release spec output | `58303ce8638124c6b893d2d0161cd70139fe48c2e3479605ecbb5266552df1f0` |
| Ordered ClickHouse RowBinary export | `3495978197741a4e241a2201bd92030afbb7590588bccb2ab3da107b1059d62b` |

### Filter-first Advanced root JSON scan

The eager route prepares and decodes all four marks and evaluates the
predicate on the decoded UInt64 companion. The filter-first route reads
that companion first, retains the matching offsets, and prepares and
decodes only the JSON marks with matches. Both decode a full JSON mark
whenever the route visits it. Both verify the frame checksums and compare
SharedData Copy and Data for the JSON they decode.

The main comparison returns 2,048 rows per scan under two predicates.
The range `2048 <= id < 4096` leaves one mark, while `id % 4 == 0`
leaves matches in all four marks. An empty result and an unfiltered
result also exercise the endpoints. The reference is the ordered native
RowBinary export filtered using the same UInt64 predicate.

The retained probe runs both routes on the same part reader in each block.
Both routes keep worker threads and output buffers warm and build a fresh
authenticated plan per scan. The read interval includes the predicate,
source capture and decoding, worker dispatch and collection, and the
source recheck before each mark is delivered. Measure RowBinary serialization
after the read interval and compare every result byte-for-byte with the
ClickHouse export. Each cell uses eight blocks of six measured pairs with two
warm-up pairs per block and alternating route order. Report the sample median
and nearest-rank p95. The latency build uses Crystal 1.22.3 and LLVM 23.1.5 in
Release with Boehm enabled on an Apple M2 Max running macOS 26.6.2.

| Predicate | Matching rows | Requested workers | JSON marks after filtering | Eager p50 / p95 (ms) | Filter-first p50 / p95 (ms) | LZ4 frames, eager → filter-first |
|---|---:|---:|---:|---:|---:|---:|
| Empty | 0 | 1 | 0 | 15.938 / 17.928 | 0.639 / 0.911 | 16 → 4 |
| Empty | 0 | 4 | 0 | 16.503 / 25.651 | 0.639 / 1.331 | 16 → 4 |
| One mark | 2,048 | 1 | 1 | 14.581 / 15.795 | 3.941 / 5.143 | 16 → 7 |
| One mark | 2,048 | 4 | 1 | 17.013 / 18.661 | 5.166 / 5.801 | 16 → 7 |
| Spread across marks | 2,048 | 1 | 4 | 14.549 / 19.171 | 14.749 / 16.511 | 16 → 16 |
| Spread across marks | 2,048 | 4 | 4 | 17.649 / 21.976 | 17.821 / 20.169 | 16 → 16 |
| All rows | 8,192 | 1 | 4 | 13.855 / 14.830 | 14.139 / 15.012 | 16 → 16 |
| All rows | 8,192 | 4 | 4 | 15.873 / 18.561 | 16.283 / 18.354 | 16 → 16 |

The one-mark case reduced read p95 by 67.4% and 68.9% and won all 48 pairs
at each worker count. It used one active JSON worker at both settings.
When every mark survived, the filter-first route raised the median by
1.0–2.6% on this part. The p95 difference for the spread predicate changed sign
between runs. Each of the four key frames is separate from the three JSON
frames per mark on this fixture. The separate diagnostic build counts
completed LZ4 calls across the read interval, including plan preparation.

Every timed pair matched the independently filtered ClickHouse 26.10.1.1201
RowBinary bytes. The native controls also rejected a touched frame with a bad
checksum and a Copy/Data disagreement with a newly valid checksum. Both
controls ran with one and four requested workers. The Copy/Data control
preserved the original MRK4 coordinates and rejected before the first batch.

| Evidence from this run | SHA-256 |
|---|---|
| Stock timing probe | `87b921037426955437eaa166b73ab80304847f13296477ba399ed574b613c85e` |
| LZ4 diagnostic probe | `cdb4f1960cef39425b3d855f162e78af55e307f0043550107aac8cd24592bca5` |
| Raw report with 768 timed samples and 16 diagnostic entries | `07667da5d3bee9189f83f31964a8c1c2eb707c8376d45089b71e0d5c28d3fdb0` |
| Grouped Release output | `59acebf49033143aff0cbf3d0e3836d359ce8d7687d768683981674522a201ed` |

Generate the `overflow-fixture` with the ClickHouse binary and
`--shared-overflow` from [Reproduction](#reproduction). The filter driver
pins the `data.bin`, `.mrk4`, and RowBinary hashes from that fixture. Build
the regular probe and a separate copy with the frame decode counter.

```sh
TMPDIR="$bench_work/tmp" CRYSTAL_CACHE_DIR="$bench_work/cache" \
  crystal build --release -Dpreview_mt -Dexecution_context \
    benchmarks/compact_json_filter_scan_probe.cr -o "$bench_work/filter-probe"

mkdir "$bench_work/filter-diagnostic-src" "$bench_work/filter-run"
git archive HEAD src benchmarks/compact_json_filter_scan_probe.cr \
  scripts/support/compact_physical_context_w259_fixture.cr | \
  tar -x -C "$bench_work/filter-diagnostic-src"
python3 -B scripts/instrument_compact_json_probe.py \
  "$bench_work/filter-diagnostic-src" --lz4-only
TMPDIR="$bench_work/tmp" CRYSTAL_CACHE_DIR="$bench_work/cache" \
  crystal build --release -Dpreview_mt -Dexecution_context \
    -Dcompact_json_scan_diagnostic \
    "$bench_work/filter-diagnostic-src/benchmarks/compact_json_filter_scan_probe.cr" \
    -o "$bench_work/filter-diagnostic-probe"

bench_part="$bench_work/overflow-fixture/0_1_1_0"
python3 -B scripts/compact_json_filter_scan_benchmark.py \
  --comparison eager-vs-mark \
  --part "$bench_part" --oracle "$bench_part.rowbinary" \
  --probe "$bench_work/filter-probe" \
  --diagnostic-probe "$bench_work/filter-diagnostic-probe" \
  --scratch "$bench_work/filter-run" --output "$bench_work/filter-report.json"
```

The grouped Release check also includes the prepared part-plan, physical
capture, and transport regression controls. Set `bench_work` to the fixture
root containing both `fixture` and `overflow-fixture`.

```sh
CRYSTAL_CLICK_COLUMNAR_JSON_FIXTURE_ROOT="$bench_work" \
  TMPDIR="$bench_work/tmp" CRYSTAL_CACHE_DIR="$bench_work/cache" \
  crystal spec --release -Dpreview_mt -Dexecution_context \
    spec/compact_shared_advanced_json_columnar_spec.cr \
    spec/compact_shared_advanced_json_part_plan_spec.cr \
    spec/compact_part_physical_window_capture_spec.cr \
    spec/compact_physical_context_w259_spec.cr \
    spec/compact_physical_context_w259_adversary_spec.cr \
    spec/object_shared_advanced_direct_columns_w263_spec.cr \
    spec/object_shared_advanced_inline_preparation_w263_spec.cr \
    spec/object_shared_advanced_chunk_w195_spec.cr \
    spec/object_shared_advanced_chunk_w195_adversary_spec.cr \
    spec/object_shared_copy_w192_spec.cr \
    spec/object_shared_copy_w192_adversary_spec.cr \
    spec/binary_dynamic_bulk_values_w155_spec.cr \
    spec/binary_dynamic_bulk_shared_context_w155_spec.cr \
    spec/binary_bulk_w122_spec.cr
```

### Row selection inside Advanced root JSON marks

The mark-only and masked routes evaluate the same UInt64 predicate and visit
the same authenticated JSON marks. The mark-only route produces a full batch
per visited mark. The masked route packs the matching rows before delivery.
The `id % 4 == 0` predicate produces four batches of 512 rows on the masked
route and four batches of 2,048 rows on the mark-only route. Both produce
the same 2,048 ordered RowBinary rows. The empty, one-mark, and all-row
predicates control for the effects of visiting no marks or fully selected
marks.

As in the filter-first comparison, the read interval includes authenticated
preparation, predicate evaluation, worker dispatch, JSON decoding, and the
source recheck before collecting each batch. The retained probe reuses its
workers and output arenas. RowBinary serialization and exact comparison are
outside the reported read interval. Timing is uninstrumented. A separate
LZ4-only build measures completed calls and bytes across that same read.

The final run used Crystal 1.22.3 with LLVM 23.1.5 in Release and Boehm
enabled on an M2 Max running macOS 26.6.2. Each cell uses 48 pairs across
eight processes and alternates route order. The shared host had background
load throughout the run. Its one-minute load average fell from 15.73 to 14.78.

| Predicate | JSON marks | Workers | Mark-only p50 / p95 (ms) | Masked p50 / p95 (ms) | LZ4 frames on either route |
|---|---:|---:|---:|---:|---:|
| Empty | 0 | 1 | 0.759 / 0.828 | 0.735 / 0.822 | 4 |
| Empty | 0 | 4 | 0.702 / 0.843 | 0.711 / 0.799 | 4 |
| One mark | 1 | 1 | 4.879 / 5.345 | 4.940 / 5.359 | 7 |
| One mark | 1 | 4 | 4.484 / 6.171 | 4.553 / 5.823 | 7 |
| Spread across marks | 4 | 1 | 15.226 / 17.958 | 16.202 / 17.654 | 16 |
| Spread across marks | 4 | 4 | 16.423 / 24.241 | 17.524 / 22.251 | 16 |
| All rows | 4 | 1 | 12.729 / 15.737 | 12.638 / 15.568 | 16 |
| All rows | 4 | 4 | 15.841 / 22.709 | 15.709 / 18.583 | 16 |

In the spread case, masked read p50 was 6.4% higher at one worker and 6.7%
higher at four. Masked p95 was 1.7% and 8.2% lower in this run. The median
paired read delta was +0.326 ms at one worker and +0.814 ms at four. The
masked route won 21 of 48 and 17 of 48 pairs, respectively. Median read
allocation stayed near 30.14 MiB on both routes. The masked route reuses its
Copy reference slab and retains fewer output rows. The scan still decodes and
compares Copy and Data across all rows in each selected mark.

Both routes inflated the same 138,576 payload bytes into 1,557,142 bytes on
the spread predicate at both worker counts. The one-shot instrumented LZ4
totals were 189/189 µs at one worker and 200/190 µs at four, in mark-only and
masked order. The empty and one-mark controls inflated 65,536 and 438,421
bytes, respectively.

Every timed scan matched the independently filtered ordered ClickHouse
26.10.1.1201 RowBinary export and physical row offsets. The spread output
was 482,839 bytes with SHA-256
`527ac21142b66b1a4c51095218c19eab1061fdc365e978f79f9354386aa74dbb`.
The grouped Release run passed 131 examples, including SharedData v2 and v3,
and the rejected-row Copy/Data mismatch control with valid checksums. The
benchmark also rejected checksum and Copy/Data corruption on both routes
with one and four requested workers.

| Evidence from this run | SHA-256 |
|---|---|
| Source snapshot before diagnostic instrumentation | `acae82dced6310f0086bf38317187477a8cfeca8121cd9a0396af26866c887a6` |
| Stock timing probe | `c208e31da463c7be05efa7ebc1d257824d3cd085ded6161685a75bb75c66d9a4` |
| LZ4 diagnostic probe | `9635aa90535c257ae912176f8f287a75ff0b7a07da3bc324ecbef45828a6ab0d` |
| Raw report with 768 timed samples and 16 diagnostic entries | `3ece3f7e23d76bb423617a26e95c9ee5bd606f05fcb02a1d28a2e96ac0998af2` |
| Grouped Release output | `c8a89c87c5f5d19ec3a71d7e9bb79dd7e76dbf46688e529c7190d616efab16e5` |

Use the Release and separate LZ4 diagnostic build commands from the
[filter-first comparison](#filter-first-advanced-root-json-scan), then run
the paired matrix with the same overflow fixture.

```sh
mkdir "$bench_work/row-mask-run"
bench_part="$bench_work/overflow-fixture/0_1_1_0"
python3 -B scripts/compact_json_filter_scan_benchmark.py \
  --comparison mark-vs-mask \
  --part "$bench_part" --oracle "$bench_part.rowbinary" \
  --probe "$bench_work/filter-probe" \
  --diagnostic-probe "$bench_work/filter-diagnostic-probe" \
  --scratch "$bench_work/row-mask-run" --output "$bench_work/row-mask-report.json"
```

### Stage costs of packing selected JSON rows

The follow-up used the same pinned overflow part and `id % 4 == 0`. Four
workers decode one mark each, and one worker decodes all four. Both routes
verify all 8,192 source rows and produce the same 2,048 ordered RowBinary
rows. The masked route retains only those rows in the borrowed batches.

Stock timing used source revision `b02c925` in Release with Boehm enabled.
Each row of the table represents 48 pairs from eight retained-worker
processes, with alternating route order and two warmup pairs per process.
Read time includes source checks and worker delivery. The probe compares
RowBinary bytes and source offsets after timing each sample.

| Workers | Mark-only read p50 / p95 (ms) | Masked read p50 / p95 (ms) | Paired masked minus mark-only p50 (ms) | Masked faster |
|---:|---:|---:|---:|---:|
| 1 | 15.866 / 20.370 | 16.671 / 20.319 | +0.405 | 17 / 48 |
| 4 | 17.171 / 22.500 | 18.191 / 24.089 | +1.344 | 10 / 48 |

The median paired delta was positive in six of eight one-worker blocks and
all eight four-worker blocks. With every row selected, both routes used the
full-mark decoder and the median paired deltas were -0.148 and -0.111 ms.
Median read allocations on the spread predicate stayed within 30.13–30.14
MiB. The shared M2 Max host ran other workloads, with one-minute load averages
of 17.47 before and 17.66 after the stock run. The four-worker p95 difference
changed sign since the preceding campaign.

An independent LZ4-only build confirmed 16 frames on either route and at
both worker counts, with 138,576 payload bytes and 1,557,142 output bytes.
One-shot LZ4 elapsed was 0.209 / 0.179 ms at one worker and 0.197 / 0.189 ms
at four, in mark-only and masked order.

#### Interleaved stage measurements

A second run interleaved the same stock executable with a separate stage
probe. Each of the four route and build orders ran 12 times per predicate
and worker count. The spread case used all four workers when requested.
The shared host's one-minute load average rose from 10.35 to 10.87.

| Workers | Stock mark-only p50 / p95 (ms) | Stock masked p50 / p95 (ms) | Paired stock delta p50 (ms) | Stage mark-only p50 / p95 (ms) | Stage masked p50 / p95 (ms) |
|---:|---:|---:|---:|---:|---:|
| 1 | 16.635 / 17.937 | 16.599 / 17.792 | +0.072 | 15.328 / 17.615 | 16.085 / 17.484 |
| 4 | 16.632 / 24.193 | 17.633 / 22.940 | +1.113 | 17.933 / 24.680 | 19.595 / 27.318 |

The four-worker p50 gap repeated in the clean timing series. The one-worker
gap was sensitive to the series. The paired median stage-build effect for
mark-only and masked was -0.064 and -0.102 ms at one worker and +1.612 and
+2.023 ms at four. Use the stock results for scan latency.

| Stage on `id % 4 == 0` | 1 worker, mark-only → masked p50 / p95 (ms) | 4 workers, mark-only → masked p50 / p95 (ms) |
|---|---:|---:|
| UInt64 predicate pass and matching indexes | 0.050 / 0.054 → 0.051 / 0.054 | 0.050 / 0.053 → 0.051 / 0.057 |
| Dense source-to-output row map, including reset | — → 0.007 / 0.008 | — → 0.009 / 0.012 |
| Copy dictionary metadata, index scan, materialization | 0.654 / 0.674 → 0.667 / 0.691 | 0.662 / 0.789 → 0.671 / 0.865 |
| Copy value framing and selected-route reference fill | — → 0.213 / 0.220 | — → 0.213 / 0.260 |
| Data parse and Copy/Data check, with estimated appends removed | 1.545 / 2.808 → 1.577 / 2.986 | 2.393 / 3.290 → 2.436 / 3.552 |
| Batch assembly outside SharedData appends | 0.685 / 0.759 → 0.423 / 0.520 | 1.086 / 1.781 → 0.742 / 0.953 |
| Batch assembly including estimated SharedData appends | 1.189 / 1.250 → 0.862 / 0.947 | 1.614 / 2.285 → 1.189 / 1.381 |
| Copy and Data spans combined, including SharedData appends | 2.828 / 4.063 → 2.901 / 4.314 | 3.680 / 4.805 → 3.773 / 5.158 |
| Maximum worker mark-decode elapsed per scan | 7.260 / 8.484 → 7.109 / 8.026 | 9.752 / 13.381 → 10.686 / 16.607 |

Stage times sum elapsed intervals across marks and worker threads before
the percentiles. Parallel intervals can overlap. The maximum worker row
uses the longest worker total per scan. The Copy fill visits 24,576 value
envelopes across 12 path lanes and writes their source rows, offsets, and
lengths to the ledger. Mark-only parses the same envelopes while decoding
Copy cells directly into the full batch. The combined Copy/Data row sums
dictionary work, the Copy value loop, and Data verification once per scan.

Assembly outside SharedData appends covers ordinary column appends, the
companion UInt64 fill, nullable packing, and explicit arena setup, reset,
finish, and validation. SharedData append estimates scale one timed call
per 32, rotating the sample phase by mark. They include timer cost and
serve as an approximate split inside the inclusive decode spans.

The dense row map and Copy reference fill take about 0.22 ms together at
p50. Batch assembly takes less time on the masked route, while Data parsing
shows similar median elapsed. On the slowest worker in each four-worker
scan, the elapsed interval outside the named
decode stages rose from 8.439 to 9.391 ms at p50. The paired median increase
in that remainder was 0.858 ms. It includes ordinary-path decoding, other
mark work, and off-CPU intervals. The stage timings alone leave those
contributors unresolved.

An additional 48-pair spread run interleaved the stock probe with a build
that brackets each mark-decode call with a monotonic clock and Darwin's
thread CPU clock. At four workers the stock read p50 was 16.709 → 17.396 ms
(mark-only → masked). Among paired clocked scans, the slowest worker's
elapsed decode rose by 1.147 ms at p50. For that same worker in each scan,
the paired median CPU increase was 0.200 ms and the paired median increase
in elapsed minus CPU was 0.626 ms. These medians are calculated separately.
The sum of CPU time over all four workers also rose by 2.150 ms at paired
p50. At one worker the paired CPU and elapsed-minus-CPU deltas were
-0.263 ms and +0.015 ms. The clocked build affects timing and elapsed minus
CPU includes both scheduling and blocking. The increase leaves the cause
of that off-CPU time open. All 384 samples matched the RowBinary oracle and
source offsets, and the clocked build passed the same corruption controls.

Each of the 768 stock samples, 768 instrumented samples, and 16 frame
diagnostics matched the ordered RowBinary bytes and physical source-row
offsets. Both builds rejected a changed checksum and a Copy/Data mismatch
with valid checksums on both routes at both requested worker counts. The
Copy/Data control rejected before publishing a callback. The LZ4 repeat
confirmed the same 16 frames and byte totals per spread scan.

| Evidence from this run | SHA-256 |
|---|---|
| Stock timing probe | `3d6c9b1b4bdea2481ec55d3b271b15a3335d60f5c96e1d31069d2166827da899` |
| Stock timing report with 768 samples | `ab2885c1e44801e2051716bbdf8c60544c2616cf906041e0c27a755b3a524e4d` |
| Stage probe | `5a57c75c709b40f2097497d67e1974f543133e88299af445cb23ebbf5b181e37` |
| Instrumented source snapshot | `41a5145c8b9ed614e26233d5c627c39a918103e1c008d2c84b3264ed5620c1a3` |
| Interleaved stock and stage report | `d2877689209f2ad6422cca4dc2e4d26fa59bf7787e25c457916e4b5eb5615e17` |
| Thread-clock probe | `38de079dfb74ee49d096ff12b0c953dbdebd66c304f71b0bc707c14897d99875` |
| Interleaved stock and thread-clock report | `945f4c8045bdf5881c92d7b275b5aa74761e8700f17587e25338558f819527b8` |
| LZ4 diagnostic probe | `b16d83cf96bb2ac2b16a087c299b517b467cb80e55ed88a6e5a3d60edec70bbf` |
| Independent LZ4 report with 16 samples | `f9e118b7809d58e0b56aa4aadc1c727191db7c9acd81cdf6605bf47abf32464f` |

Generate the same `overflow-fixture` and build stock and LZ4-only probes
from `b02c925` as in the preceding comparisons. Install the stage hooks
in a second disposable source copy. The timing hooks leave the checkout
out of the build and are specific to this source revision.

```sh
mkdir "$bench_work/filter-stage-src" "$bench_work/filter-stage-run"
git archive b02c925 src benchmarks/compact_json_filter_scan_probe.cr \
  scripts/support/compact_physical_context_w259_fixture.cr | \
  tar -x -C "$bench_work/filter-stage-src"
cp scripts/support/compact_json_filter_stage_counters.cr \
  "$bench_work/filter-stage-src/scripts/support/"
python3 -B scripts/instrument_compact_json_probe.py \
  "$bench_work/filter-stage-src" --filter-stages
TMPDIR="$bench_work/tmp" CRYSTAL_CACHE_DIR="$bench_work/cache" \
  crystal build --release -Dpreview_mt -Dexecution_context \
    -Dcompact_json_filter_stage_diagnostic \
    "$bench_work/filter-stage-src/benchmarks/compact_json_filter_scan_probe.cr" \
    -o "$bench_work/filter-stage-probe"

bench_part="$bench_work/overflow-fixture/0_1_1_0"
python3 -B scripts/compact_json_filter_scan_benchmark.py \
  --comparison mark-vs-mask \
  --part "$bench_part" --oracle "$bench_part.rowbinary" \
  --probe "$bench_work/filter-probe" \
  --diagnostic-probe "$bench_work/filter-diagnostic-probe" \
  --stage-probe "$bench_work/filter-stage-probe" \
  --scratch "$bench_work/filter-stage-run" --output "$bench_work/filter-stage-report.json"
```

### GC and worker scheduling during row selection

The follow-up used source `168760c`, Crystal 1.22.3 in Release with
`-Dpreview_mt -Dexecution_context`, and Boehm 8.2.12 on an M2 Max running
macOS 26.6.2. ClickHouse 26.10.1.1201 reproduced the same pinned `data.bin`,
`data.mrk4`, and RowBinary hashes. `id % 4 == 0` kept all four marks and
2,048 of the 8,192 rows. Mark-only decodes all rows in those marks before
filtering. The masked route builds a smaller batch and verifies Copy/Data
for every source row. The read interval includes mark selection, worker
dispatch and delivery, and source authentication. RowBinary serialization
and comparison run after that interval. Paired deltas throughout this
section take masked minus mark-only within each alternating-order pair
before calculating the median. p95 uses nearest rank.

The uninstrumented run measured 48 alternating-order pairs at each worker
count across eight processes, with two warmup pairs per process. The
one-minute host load average was 11.09 before the run and 11.13 after it.

| Workers | Mark-only read p50 / p95 (ms) | Masked read p50 / p95 (ms) | Paired delta p50 (ms) | Collections p50, mark-only → masked |
|---:|---:|---:|---:|---:|
| 1 | 16.124 / 19.516 | 16.909 / 18.387 | -0.028 | 2 → 3 |
| 4 | 16.581 / 24.433 | 17.753 / 25.856 | +1.095 | 1 → 1 |

The all-rows control selects the full-mark decoder on both routes. Its
paired median delta was +0.020 ms at one worker and -0.308 ms at four.
All 384 timings matched the ClickHouse RowBinary and physical row offsets.
Both routes rejected a post-open checksum change and a SharedData Copy/Data
mismatch with valid checksums, at both worker counts.

The diagnostic runner records Boehm stop and resume callbacks against the
same monotonic clock as the read and mark boundaries. The full pause spans
`POST_STOP_WORLD` to `PRE_START_WORLD`. The stop/resume interval also
includes the work of suspending and restarting threads. Darwin emits the
per-thread callbacks with a Mach port, which the probe maps to the same
native thread recorded by System Trace. [Boehm collection callbacks](https://github.com/bdwgc/bdwgc/blob/v8.2.12/alloc.c#L764),
[Darwin thread callbacks](https://github.com/bdwgc/bdwgc/blob/v8.2.12/darwin_stop_world.c#L583).

The untraced callback run interleaved a separate diagnostic build and the
stock binary for 48 pairs per build and worker count. The diagnostic ring
dropped zero records and its in-read full-stop count matched `GC.prof_stats`
in every measured scan. Read markers agreed with the probe's elapsed read
timer within 2.4 µs. The shared host's one-minute load average rose from
18.47 to 26.13.

| Workers | Metric | Mark-only p50 / p95 (ms) | Masked p50 / p95 (ms) | Paired delta p50 (ms) |
|---:|---|---:|---:|---:|
| 1 | Diagnostic read | 16.857 / 20.347 | 16.625 / 21.679 | -0.422 |
| 1 | Full GC pause | 2.348 / 4.854 | 2.274 / 4.849 | -0.012 |
| 1 | GC stop/resume interval | 2.375 / 4.873 | 2.292 / 4.869 | 0.000 |
| 4 | Diagnostic read | 19.877 / 25.008 | 20.660 / 28.012 | +1.549 |
| 4 | Full GC pause | 2.202 / 4.619 | 2.941 / 4.710 | +0.302 |
| 4 | GC stop/resume interval | 2.228 / 4.692 | 2.983 / 4.759 | +0.291 |

The four-worker diagnostic build added +1.920 ms (mark-only) and +2.359 ms
(masked) to the paired read medians versus stock. Within that build, the
four-worker read time outside full stops still rose by +0.636 ms. The
reduction subtracts the GC pauses from each read marker's duration before
taking paired differences. Both builds passed the same corruption controls
and matched RowBinary and source offsets on all 384 timings in the
interleaved run.

#### System Trace

System Trace recorded native thread states and syscalls for the same
callback build. The scheduler reduction uses 16 complete AB/BA pairs at
each worker count after two warmup pairs. It joins the `read` and `mark`
signposts to native worker thread IDs and clips state intervals to the
read. `Runnable` counts time ready to run before dispatch. `Preempted`
counts time displaced from the CPU. [Apple thread scheduling states](https://developer.apple.com/videos/play/wwdc2026/268/?time=759).

The Boehm row counts `Blocked` intervals inside `BSC_psynch_mutexwait`
on the mutex used by `GC_alloc_lock`. The pinned arm64 `libgc` disassembly
locates it at image base plus `0x20158`. Both the syscall address and
allocator stacks were checked. There were 2 matching worker syscalls in
the measured reads with one worker and 5,612 with four.
The syscall and scheduling rows sum thread time over decode workers, so
intervals can overlap in wall time and can coincide with a GC pause.

| Workers | Metric | Mark-only p50 / p95 (ms) | Masked p50 / p95 (ms) | Paired delta p50 (ms) |
|---:|---|---:|---:|---:|
| 1 | Traced read | 19.410 / 55.577 | 19.579 / 37.856 | -0.287 |
| 1 | Runnable | 0.337 / 2.937 | 0.454 / 7.117 | +0.163 |
| 1 | Preempted | 0.081 / 6.355 | 0.109 / 8.810 | +0.003 |
| 1 | Boehm allocator mutex blocked | 0.000 / 0.000 | 0.000 / 0.000 | 0.000 |
| 4 | Traced read | 35.271 / 122.826 | 41.556 / 106.950 | +9.857 |
| 4 | Runnable | 12.118 / 35.000 | 16.113 / 81.411 | +4.258 |
| 4 | Preempted | 3.279 / 19.799 | 2.701 / 23.526 | -0.490 |
| 4 | Boehm allocator mutex blocked | 10.769 / 19.006 | 9.201 / 65.363 | +1.671 |

The four-worker mark-decode worker with the longest elapsed interval in
each scan gained +1.801 ms runnable and lost 1.275 ms blocked at the
allocator mutex at paired p50. The all-worker mutex p95 is sensitive to
one sample per arm at this sample count. System Trace raised four-worker
read medians to 1.8–2.0 times those of the untraced callback run. These
measurements establish where threads wait under tracing. The stock
regression still has an unresolved breakdown. The scheduler tables above
use System Trace, since the callback stderr stream was incomplete on the
four-worker trace. A later one-worker scan exhausted the retained reader's
decoded-byte budget, after the 16 complete pairs used here.

All 64 reduced trace samples matched RowBinary and source offsets. Worker
state coverage had zero gaps, overlaps, or unknown states inside the
selected windows. The read signpost durations and Crystal's timer agreed
within 28 µs.

#### Allocator call time without System Trace

A separate run inserted a local interposer for `pthread_mutex_lock` with
the pinned Boehm mutex address. It timed calls on the same Mach clock as
the callback probe and kept only calls on decode workers inside the read
window. A forced allocator-lock control recorded a 41.8 ms acquisition.
The ordinary-mutex control recorded allocator calls under 0.2 µs while
holding the ordinary mutex. All 16 interposer processes dumped their full
record buffers. All 384 samples matched RowBinary and source offsets.
Both builds passed the checksum and Copy/Data corruption controls.

Call duration includes uncontended acquisitions and any scheduling or GC
delays that overlap the call. These totals sum elapsed time over worker
threads. The second four-worker row removes each call's overlap with the
GC stop/resume interval.

| Workers | Metric | Mark-only p50 / p95 (ms) | Masked p50 / p95 (ms) | Paired delta p50 (ms) |
|---:|---|---:|---:|---:|
| 1 | Allocator call time | 0.036 / 0.047 | 0.038 / 0.058 | +0.002 |
| 4 | Allocator call time | 14.948 / 26.353 | 15.966 / 27.595 | +3.781 |
| 4 | Allocator call time outside GC stop/resume | 13.125 / 21.265 | 15.461 / 25.799 | +4.240 |

At four workers, the interposer added +1.139 ms (mark-only) and +0.015 ms
(masked) to the paired read medians versus stock. At one worker it shifted
them by -2.547 ms and -2.115 ms. The matched stock read delta for four
workers was +1.305 ms. This run corroborates additional time inside
allocator calls at four workers. System Trace separately found increased
runnable time on the slowest decode worker and a shorter interval blocked
at the allocator mutex. How much each contributes to the stock regression
remains open.

| Evidence from this run | SHA-256 |
|---|---|
| Source archive | `a4eaaf24be1267a379c35c49ae512b74a7e8ea81a7ba369e9d62f5bc7adcad2f` |
| Stock probe | `f41e2965d4d3d08b138aac45c4f3b507b1364dbadf6287038f1c7d050b1fd16c` |
| Stock report | `e75ff23be34ee8483c9b07a2922d02dc11d112ad46e9013a55c6e8af372b6d2f` |
| Boehm arm64 dylib | `5f74d1a03ba7a27860463522d16a9b4cbc6a648e93a5bb915c79652584443073` |
| Callback probe | `6432346705e779d94862b7669a8491b9622ca2a21d22d12eb957bdd5365dd58d` |
| Interleaved callback and stock report | `b0429527f743aede8682944b92b27bed8168577070d8adfb9775d7822fff98cb` |
| Callback GC pause reduction | `2203927a08b034868c2115f0746680cecf518e316eba10645b63868dadd21a47` |
| One-worker System Trace reduction | `d334f82571e1b03306ca1a3c09ab61f90eb5efb166fabac3f9a5f261b1b58f2e` |
| Four-worker System Trace reduction | `c6926873530013399226033dd77f244077f1b6890bb51f443d90da40120745bc` |
| Pinned allocator call interposer | `16380a5df5c5afc6b0a8fc874448b2f3c2daa8e9d51677b5784a739bbfa4c59f` |
| Interleaved interposer and stock report | `e02d24f71f000f901b12f8ba8af1a8d0dd7d9acafa9a6c548a26254d3563e338` |

#### Reproduce the GC and scheduling measurements

Generate the pinned `overflow-fixture` in an SSD scratch directory using
the fixture commands above. Use an absolute path for `bench_work`. Build
the stock probe from `168760c` before adding callback hooks to that
disposable source copy. The stock benchmark also writes the filtered
oracle used by the callback probe.

```sh
mkdir -p "$bench_work/gc-src" "$bench_work/gc-tmp" "$bench_work/gc-cache" \
  "$bench_work/gc-stock-cache" "$bench_work/gc-stock-run"
git archive 168760c src benchmarks/compact_json_filter_scan_probe.cr \
  scripts/support/compact_physical_context_w259_fixture.cr | \
  tar -x -C "$bench_work/gc-src"
bench_part="$bench_work/overflow-fixture/0_1_1_0"
TMPDIR="$bench_work/gc-tmp" CRYSTAL_CACHE_DIR="$bench_work/gc-stock-cache" \
  crystal build --release -Dpreview_mt -Dexecution_context \
    "$bench_work/gc-src/benchmarks/compact_json_filter_scan_probe.cr" \
    -o "$bench_work/gc-stock-probe"
python3 -B scripts/compact_json_filter_scan_benchmark.py \
  --comparison mark-vs-mask --timing-only \
  --part "$bench_part" --oracle "$bench_part.rowbinary" \
  --probe "$bench_work/gc-stock-probe" \
  --scratch "$bench_work/gc-stock-run" --output "$bench_work/gc-stock-report.json"

python3 -B scripts/instrument_compact_json_gc_probe.py --root "$bench_work/gc-src"
clang -std=c11 -O2 -Wall -Wextra -DGC_THREADS -I"$(brew --prefix bdw-gc)/include" \
  -c scripts/compact_json_gc_probe.c -o "$bench_work/gc-probe.o"
TMPDIR="$bench_work/gc-tmp" CRYSTAL_CACHE_DIR="$bench_work/gc-cache" \
  crystal build --release -Dpreview_mt -Dexecution_context \
    "$bench_work/gc-src/benchmarks/compact_json_filter_scan_probe.cr" \
    --link-flags "$bench_work/gc-probe.o" -o "$bench_work/gc-probe"
TMPDIR="$bench_work/gc-tmp" \
  "$bench_work/gc-probe" "$bench_part" "$bench_part.rowbinary" \
    "$bench_work/gc-stock-run/oracle-spread.rowbinary" 4 spread --stdin 2>"$bench_work/gc-w4.tsv"
```

Pass `scan mark_only` and `scan masked` in alternating order after
`READY`. Read and validate each JSON response before issuing the next
command. Use two warmup pairs and six measured pairs per process for the
untraced campaign. `quit` writes the callback ring after the workers join.
For tracing, attach `xcrun xctrace record --template "System Trace"` to the
ready process before sending scans and record up to 16 measured pairs per
process. Export `OSSignpostIntervals`, `thread-info`, `thread-state`, and
`syscall` using `xcrun xctrace export --xpath`. Match phase intervals by
scan ID and mark intervals by scan ID, worker slot, and mark, then use
the recorded thread IDs to join native state and syscall intervals.
For new `libgc` binaries, resolve the allocator mutex address from that
binary and its own loaded image base.

### Declared String slices in filtered scans

The Compact Advanced root JSON columnar decoder reads each declared `String`
path through Bulk's existing lane cursors into a `Slice(Bytes)`. It checks
every source row of a selected mark and exact lane consumption before appending
read-only spans to the batch. The prepared mark owns the bytes through delivery.
Taking a snapshot materializes owned cell values. The decoder accounts for
the slice slots in the mark workspace and charges assembly elements for every
source row, including rows omitted from packed output.

The pinned SharedData overflow part has 8,192 declared `title String` cells
across four 2,048-row marks. Both routes select the same four marks with
`id % 4 == 0` and emit the same 2,048 rows. Mark-only retains the full mark
batches and applies the filter while serializing. Masked packs the selected
rows during the read. Both routes verify SharedData Copy against Data for
all rows of those marks.

The comparison pairs stock `2408af5` with the declared String slice build.
Both use Crystal 1.22.3, LLVM 23.1.5, `--release -Dpreview_mt
-Dexecution_context`, and Boehm 8.2.12 on an Apple M2 Max with macOS 26.6.2.
Each run uses eight blocks at each worker count. Each block opens both
probes with retained workers and arenas, performs two warmup cycles, then
measures six cycles. A cycle issues one scan per route and build, waiting
for each reply. The four combinations of route order and build order each
occur 12 times per worker count. The read interval includes authenticated
preparation, predicate evaluation, worker dispatch, decoding, and the
source recheck of each output mark. Serialization is timed separately.

The table uses the second run, which started after the Release test build
exited. Other jobs were active on the host. Its one-minute load average
went from 9.75 to 11.57. There are 48 samples per build, route, and worker
count. Allocation is the median process-wide Boehm byte delta in the
read interval. The p95 is the nearest-rank sample.

| Workers | Route | Read p50 / p95, ms before → after | Read + serialize p50 / p95, ms before → after | Boehm read allocation p50, MiB before → after |
|---:|---|---:|---:|---:|
| 1 | Mark-only | 15.514 / 18.074 → 13.898 / 16.859 | 19.909 / 22.882 → 18.392 / 21.228 | 30.135 → 28.821 |
| 1 | Masked | 16.431 / 17.972 → 14.316 / 16.600 | 20.017 / 22.001 → 18.043 / 20.669 | 30.133 → 28.820 |
| 4 | Mark-only | 15.843 / 18.134 → 15.912 / 18.932 | 20.175 / 23.639 → 19.593 / 22.015 | 30.138 → 28.829 |
| 4 | Masked | 17.345 / 21.280 → 16.459 / 20.567 | 21.553 / 27.858 → 19.830 / 23.701 | 30.135 → 28.825 |

Read allocations fell in every matched pair across both runs. The median
paired reduction was 1.31 MiB per scan in each cell, about 4.4%. Masked
read p50 and p95 fell at both worker counts in both runs. In the second
run the median paired read delta for the masked route was −1.103 ms at
one worker and −1.005 ms at four. Mark-only latency at four workers
varied across runs. Its read p95 fell from 21.333 to 19.537 ms in the
first run and rose from 18.134 to 18.932 ms in the second. The four-worker
masked median remains above the one-worker median on this part. Boehm
collection counts varied between runs. The allocator-wait breakdown
remains open.

All 768 timed outputs matched the independently filtered ClickHouse
26.10.1.1201 RowBinary export and the original row offsets. For each build,
route, and worker count, the probe rejected post-open checksum mutations
at `data.bin[0]` and `data.bin[30030]`, plus a valid-checksum Copy/Data
mismatch in a rejected row before any callback. Each run exercised 24
rejection controls. The six-file [Release fixture suite](#reproduction)
passed 72 examples, including both native fixture directories and the new
SharedData v2/v3 regression for exact String bytes, filtered row positions,
and snapshot ownership after batch reuse.

To repeat, build the filter probe at `2408af5` and at the slice revision
using the [filter-first build flags](#filter-first-advanced-root-json-scan).
Open both with the same overflow part and filtered `spread` oracle as in
the [callback probe commands](#reproduce-the-gc-and-scheduling-measurements).
Run the block schedule above with `scan mark_only` and `scan masked`. Use
`read_wall_ns`, `scan_and_serialize_ns`, and
`gc_read_allocated_bytes_delta` from each reply.

| Evidence from the paired runs | SHA-256 |
|---|---|
| Stock source archive | `b21b5cc83af8bd8e58e91a7202109c8b242c60ed54d5b2b5e5c428895cf93e6b` |
| Slice source archive | `88cd9832a9759e7224352137888ac9113a5d78e6071965bf28fad54474a707ea` |
| Stock probe | `b9f245290c58cb6a7d6adc0964654c1d2b141cfa20ef484c3100eced3d603419` |
| Slice probe | `b7aabbd8be5861b75da65c6ef3f609dcb7c13d3a989e3d9e00730eeef10340d8` |
| First timing and controls report | `f0d1941e56d90a9662cbcdbc91a87cee349791c965d7587bea7a9bead7270ec6` |
| Repeat timing and controls report | `627b8d215af8b0febd05827f6616f555dfc78dcde07583e87956ba9cdf145b7c` |

### Filtered RowBinary comparison with ClickHouse Server

Report both engines' p50 and p95 and the Crystal / ClickHouse latency ratio
for each comparable interval and worker count. Include the workload, check
coverage, and ClickHouse entry point. Give earlier reference results with
their measured revision and workload.

Crystal `6857a63` and ClickHouse Server 26.10.1.1201 used byte-identical
copies of the same overflow part. Both selected four marks and returned
the same ordered 2,048 rows and 482,839 RowBinary bytes for `id % 4 = 0`.
The SQL used `SELECT id, toJSONString(doc) ... PREWHERE id % 4 = 0 ORDER BY id`
with `checksum_on_read=1`, `max_block_size=2048`, query, condition, uncompressed,
and prefix caches disabled, read-in-order optimization disabled, concurrent
read thresholds zero, and `merge_tree_min_read_task_size=1`. Query and thread
logs confirmed one reader for `max_threads=1` and four readers with one
2,048-row mark each for `max_threads=4` in three untimed trials per pass.

Crystal uses the `scan_and_serialize_ns` interval from the filter probe.
ClickHouse uses `X-ClickHouse-Summary.elapsed_ns` before sending the buffered
RowBinary response (`wait_end_of_query=1`, `buffer_size=2097152`). This server
interval includes SQL planning and pipeline execution. Two passes rotated
all six orders of the server and two Crystal routes in eight blocks with
two warmups and six timed cycles per block. The table pools 96 timed scans
per cell on the same M2 Max, where one-minute system load ranged from 15.6
to 19.1. Crystal ran with Boehm enabled. Every warmup and sample matched the
pinned oracle.

| Readers | Crystal route | Crystal p50 / p95, ms | ClickHouse p50 / p95, ms | Crystal / ClickHouse p50 / p95 |
|---:|---|---:|---:|---:|
| 1 | Mark-only | 21.885 / 25.664 | 18.995 / 27.589 | 1.15 / 0.93 |
| 1 | Masked | 20.526 / 27.510 | 18.995 / 27.589 | 1.08 / 1.00 |
| 4 | Mark-only | 23.518 / 34.229 | 18.685 / 21.036 | 1.26 / 1.63 |
| 4 | Masked | 22.918 / 27.752 | 18.685 / 21.036 | 1.23 / 1.32 |

At one reader, ClickHouse p95 moved from 33.467 to 19.605 ms across the
two passes. The pooled p95 is sensitive to that variation. Both readers
rejected a checksum mutation at byte zero. Crystal also rejected a checksum
mutation in the Data-only frame at offset 30,030 and a valid-checksum
Copy/Data disagreement before delivery. The server returned the original
output with the Data-only frame's checksum changed. The earlier direct
[`readRows` comparison](#direct-shareddata-columnar-results) covers the
unfiltered 8,192-row workload. Its native read skips per-path Data, too.
The server ratios above apply to producing filtered RowBinary through the
two public paths.

#### Matched storage measurement for filtered JSON

The [direct fixed-width benchmark](PARALLEL_TYPED_SCAN_FRONTIER.md#direct-reader-comparison-contract)
compares the two storage readers at the same output and checksum boundary.
To extend it to filtered JSON, run the Crystal filter probe against the C++
`IMergeTreeReader::readRows` harness with a native filter and validation
adapter. Use the same overflow part, marks 0–3, `id % 4 = 0`, and one or
four workers. Each scan evaluates the predicate on 8,192 keys and produces
the same ordered 2,048 `id, doc` rows with their original row positions.

Time from the start of the key pass through delivery of the ordered columnar
batches, including mask construction, checks, and worker dispatch and waits.
At that boundary, a consumer can access the same typed path values and
presence in both batches. Charge any deferred decoding needed to reach that
boundary. Time part and worker startup separately, and include any
data-dependent preparation in the scan. Measure RowBinary serialization in
its own interval and compare the bytes and physical row positions afterward.

For the checked scan, both runners verify frame checksums, compare SharedData
Copy and Data for path presence, exact type, and value across the selected
marks, and revalidate the source at batch delivery. In Crystal this is
`verify_copy_data: true`. At each worker count,
require both runners to reject a touched-frame checksum mutation, a
Data-only checksum mutation, and a valid-checksum Copy/Data mismatch in a
filtered-out row before delivering a batch. A mutation after decoding and
before delivery also exercises the source recheck. A paired run with
these checks is needed for a filtered JSON storage p50/p95 ratio.

For a Copy-based comparison, both runners should read only the frames
required to produce full JSON values from Copy, and reject corruption in
those frames. Confirm the skipped Data-only frames with separate corruption
controls and report the cost of any additional metadata or source checks.

### Inline Dynamic Bool cells in filtered Compact JSON

The ordinary Dynamic decoder can reuse two immutable internal values for
a Bool-only path with zero SharedVariant rows in the selected mark window.
Bulk decoding still consumes every source Bool byte and checks the mark
extent and codec budget. Columnar assembly stores these Bool scalars inline.
Reading a public `BinaryValue` or taking a snapshot materializes independent
owned values. The filter probe serializes inline scalars directly to JSON.

The comparison pairs Crystal `a272c34` and the inline Bool build with
ClickHouse 26.10.1.1201 on the pinned overflow part. The `masked` route
and server query use `id % 4 = 0` and produce 482,839 ordered RowBinary
bytes from 2,048 of the 8,192 source rows. All four 2,048-row marks are
selected. Crystal uses the same Release flags and Boehm configuration as
the [declared String comparison](#declared-string-slices-in-filtered-scans).
The server uses the same query and clocks as the
[filtered RowBinary comparison](#filtered-rowbinary-comparison-with-clickhouse-server).

Two passes at each worker count ran eight blocks of six timed cycles each.
Each block reopened the two Crystal probes within the default consumptive
transport budget, retained the workers and buffers, then ran two warmup
cycles. A cycle ran all three arms in sequence, with all six arm orders
used once per timed block. The host one-minute load average went from
15.45 to 18.05. The table pools 96 timed scans per arm and worker count
using the sample median and nearest-rank p95.

| Workers | Crystal read p50 / p95, ms before → after | Boehm read allocation p50, MiB before → after | Read GC collections p50 before → after |
|---:|---:|---:|---:|
| 1 | 18.588 / 21.784 → 16.128 / 19.811 | 28.822 → 27.572 | 9 → 6 |
| 4 | 17.598 / 22.428 → 16.910 / 20.418 | 28.826 → 27.579 | 4 → 5 |

The paired median read deltas were −1.971 ms with one worker and −0.767 ms
with four. Allocations fell in all 192 pairs by a paired median of about
1.25 MiB at each worker count. Four-worker read p95 fell in both passes.
One-worker read p95 fell from 21.993 to 19.811 ms in the first pass and
rose from 19.572 to 19.754 ms in the second pass.

| Workers | Crystal read + RowBinary p50 / p95, ms before → after | ClickHouse Server p50 / p95, ms | Updated Crystal / ClickHouse Server p50 / p95 |
|---:|---:|---:|---:|
| 1 | 22.914 / 26.849 → 20.533 / 24.490 | 18.580 / 19.357 | 1.105 / 1.265 |
| 4 | 22.073 / 26.781 → 20.949 / 25.017 | 18.335 / 19.625 | 1.143 / 1.275 |

All 576 timed samples and 192 warmups produced the exact filtered RowBinary
export. Crystal also verified the original part offsets on every sample.
Three untimed query-log and thread-log trials per pass and worker count
confirmed four selected marks, with one reader returning all 8,192 source
rows or four readers returning 2,048 source rows each. The server clock
includes SQL execution and ends before the buffered response is sent.
The Crystal clock includes Copy/Data validation and source rechecks.
An equivalent checked `readRows` comparator for this workload remains open.

Both Crystal builds rejected the touched-frame and Data-only checksum
mutations at both worker counts. A mismatch in a rejected row with valid
frame checksums stopped all four Copy/Data control runs before the first
callback. The grouped suite passed 81 examples, including callback source
rechecks and the two native JSON layouts used for these fixtures.

To repeat, build the filter probe at `a272c34` and at the inline Bool
revision with the [filter-first flags](#filter-first-advanced-root-json-scan).
Use the pinned `spread` oracle and `scan masked` per cycle with each probe,
alongside the [server query and settings](#filtered-rowbinary-comparison-with-clickhouse-server).
Collect `read_wall_ns`, `scan_and_serialize_ns`,
`gc_read_allocated_bytes_delta`, and `gc_read_collections` from both probes
and `X-ClickHouse-Summary.elapsed_ns` from the server.

| Evidence | SHA-256 |
|---|---|
| `a272c34` Release probe | `ba3e4b7e8f48b887ed1c270d951e72b71adfb637e07ade112867c011ab5ea564` |
| Inline Bool Release probe | `17b6c9efcdb8c8f5e0d6265836e8e5cabfba487aec0db59c4265e06fe66b0961` |
| Interleaved timing and worker receipts | `c691924cfd29da1de553e00ca46c60280aa4f91d51ee3be899018c238b36710f` |
| Grouped spec output | `36aae7b365f870001dbcde6b11ff42f19ea8025c71a02d12b3f724d62d16149d` |
| Checksum and Copy/Data rejection controls | `e94c18dd3f3b581a99a41046dd706a03589a362c1b66f8f5034e6ab277bceaae` |

### Ordinary Dynamic String slices in filtered Compact JSON

An exact one-mark ordinary Dynamic path with a single `String` arm and
zero SharedVariant values borrows read-only spans from the prepared mark.
The decoder consumes both String stream profiles through the existing Bulk
role cursors, validates the empty SharedVariant lane, and maps the complete
String lane to source rows before emitting cells. The assembly budget counts
all decoded strings, including rejected rows. A missing path stays distinct
from an empty String, and snapshots detach from the prepared mark. Mixed arms
and populated SharedVariant lanes keep the generic decoder.

The pinned overflow part carries two such paths, `overflow_0` and
`overflow_1`, with 16,384 ordinary String values across four marks. The
benchmark pairs `48b1c12` with the borrowed String build and ClickHouse
26.10.1.1201. It uses the same Release flags, enabled Boehm, `id % 4 = 0`,
and four 2,048-row marks as the
[inline Bool comparison](#inline-dynamic-bool-cells-in-filtered-compact-json).
The three arms ran in sequence with all six order permutations per block.
Each pass ran eight blocks of six timed cycles and two warmup cycles per
block. The first run used two passes per worker count and the confirmation
used four. The one-minute host load averages moved from 19.96 to 19.10 in
the first run and from 16.70 to 19.80 in the confirmation.

| Run | Workers | Samples per arm | Crystal read p50 / p95, ms before → after | Boehm read allocation p50, MiB before → after |
| --- | ---: | ---: | ---: | ---: |
| First | 1 | 96 | 18.016 / 24.517 → 15.431 / 21.477 | 27.570 → 24.883 |
| First | 4 | 96 | 16.266 / 22.193 → 14.405 / 18.445 | 27.576 → 24.886 |
| Confirmation | 1 | 192 | 17.756 / 21.643 → 14.899 / 20.139 | 27.570 → 24.883 |
| Confirmation | 4 | 192 | 17.120 / 27.814 → 14.597 / 32.444 | 27.579 → 24.888 |

Across both runs the paired median read time fell by 2.409 ms and 2.312 ms
with one and four workers respectively. Read allocation fell in all 576
pairs by a paired median of about 2.69 MiB at each worker count. In the
confirmation the median number of read GC collections moved from 8 to 5
with one worker and from 5 to 6 with four.

| Run | Workers | Crystal read + RowBinary p50 / p95, ms before → after | ClickHouse Server p50 / p95, ms | Updated Crystal / ClickHouse Server p50 / p95 |
| --- | ---: | ---: | ---: | ---: |
| First | 1 | 22.581 / 29.371 → 19.525 / 38.501 | 18.659 / 22.375 | 1.046 / 1.721 |
| First | 4 | 20.489 / 27.706 → 18.131 / 22.275 | 18.269 / 20.144 | 0.992 / 1.106 |
| Confirmation | 1 | 22.211 / 29.253 → 18.801 / 24.643 | 18.592 / 21.704 | 1.011 / 1.135 |
| Confirmation | 4 | 21.314 / 35.729 → 18.766 / 37.160 | 18.329 / 29.933 | 1.024 / 1.241 |

The four-worker median lead in the first run reversed in the confirmation.
The combined wall clock includes both reading and serialization. The
interstage interval with the Boehm statistics calls stayed below 0.002 ms
in every timed sample of the first run. The slowest one-worker samples
included spikes in both measured stages. Four-worker tail latency also
varied across passes. The last confirmation pass reached 73.332 ms p95
for Crystal and 92.640 ms p95 for ClickHouse Server.

All 1,728 timed samples and 576 warmups matched the exact 482,839 RowBinary
bytes for the same 2,048 source rows. Crystal also checked the original part
offsets for every sample. The 36 untimed log witnesses showed one ClickHouse
reader scanning 8,192 rows or four readers scanning 2,048 rows each, with
four marks selected. The server clock includes the SQL pipeline through
buffered RowBinary, and the Crystal scan verifies Copy/Data and rechecks its
source before delivery. The
[checked `readRows` interval](#matched-storage-measurement-for-filtered-json)
requires an equivalent native validation path before a storage-only ratio
can be measured.

The final Release build rejected four frame-checksum mutations and two
valid-checksum Copy/Data mismatches in rejected rows at the tested worker
counts. The latter failed before the first callback. The grouped suite
passed 97 examples, covering both native JSON layouts, detached overflow
snapshots, the complete-lane workspace bound, and both String profiles.
Repeat with the two filter probes and the same
[server query, settings and output oracle](#filtered-rowbinary-comparison-with-clickhouse-server).

| Evidence | SHA-256 |
| --- | --- |
| `48b1c12` Release probe | `17b6c9efcdb8c8f5e0d6265836e8e5cabfba487aec0db59c4265e06fe66b0961` |
| Borrowed Dynamic String Release probe | `5f7a82b3d3e6aa2160e89066fd406ca62ab3b98b921377a8d9b5e9541f3348a4` |
| First interleaved run | `b8db283b59ac96b31f1d4d8f7b5e9355732bf62618fbdcb959fc3134b9b90b76` |
| Four-pass confirmation | `b1f1a77063d305404778e6f706f89d9c4ed6c17e6b408b1d48058efc8192b86a` |
| Grouped spec output | `2594093216179b0d60c07ab63479f2257d1d178f49966881c8c2be5d91145934` |
| Final checksum and Copy/Data rejection controls | `9ba4a9b15143060a1ee7de176618a6807218764c2f1f15cd268261a858a3e80c` |

### Filtered overflow baseline at `51ce410`

The Release Crystal probe at `51ce410` and the official ClickHouse Server
26.10.1.1201 binary read byte-identical copies of the pinned Compact
Advanced SharedData overflow part. Both paths selected marks 0–3 and
returned 2,048 ordered rows (482,839 RowBinary bytes) from 8,192 rows with
`id % 4 = 0`. The [server query and clocks](#filtered-rowbinary-comparison-with-clickhouse-server)
match the earlier comparison. Crystal 1.22.3 used Boehm 8.2.12 and the
`masked` route.

Four passes alternated which worker count ran first. Each pass reopened
the Crystal probe in eight blocks per worker count, with two warmups and
six timed cycles per block. The two engines ran sequentially in alternating
order. The table uses 192 samples per engine and worker count on the same
Apple M2 Max. Its one-minute load average went from 8.50 to 7.58. All 768
timed queries and scans and all 256 warmups matched the exact RowBinary
oracle. Each Crystal sample also checked the original physical row offsets.
Twenty-four untimed ClickHouse log witnesses confirmed four selected marks
and either one reader of 8,192 rows or four readers of 2,048 rows each.

| Workers | Crystal read p50 / p95, ms | Crystal serialize p50 / p95, ms | Crystal read + RowBinary p50 / p95, ms | ClickHouse Server p50 / p95, ms | Crystal combined / ClickHouse Server p50 / p95 |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 15.141 / 17.650 | 4.041 / 4.892 | 19.215 / 22.200 | 18.482 / 19.108 | 1.040 / 1.162 |
| 4 | 13.935 / 16.402 | 4.076 / 4.797 | 17.780 / 20.985 | 17.939 / 18.524 | 0.991 / 1.133 |

Four workers improved Crystal read p50 by 1.09× and read p95 by 1.08×.
Boehm allocated 24.88 and 24.89 MiB at median per read with one and four
workers, respectively, with six collections at median. The four-worker
combined median was below the server in two passes and above it in two.
Its p95 was higher in all four.

The server clock includes SQL planning and execution through buffered
RowBinary. Crystal's read clock includes the key pass, plan preparation,
full selected-mark Copy/Data comparison, and source rechecks before delivery.
The server logged 12 compressed read blocks per witness. The two clocks
support an output-latency comparison. The
[matched checked storage interval](#matched-storage-measurement-for-filtered-json)
still requires a runnable `readRows` adapter that performs equivalent
validation.

The [filter stage probe](#stage-costs-of-packing-selected-json-rows)
ran on the same part and `masked` route. Eight blocks alternated the stage
and stock builds with two warmups and six timed cycles per block. All 192
timed scans and 64 warmups matched both the RowBinary bytes and the physical
row offsets. The paired median read overhead from the hooks was 0.281 ms
at one worker and 0.164 ms at four.

| Stage | One worker p50 / p95, ms | Four workers p50 / p95, ms |
| --- | ---: | ---: |
| Predicate and mask on the coordinator | 0.050 / 0.056 | 0.050 / 0.056 |
| Mark decode | 5.436 / 6.406 | 3.932 / 5.548 |
| SharedData Copy index scan | 0.708 / 0.737 | 0.325 / 0.411 |
| SharedData Copy/Data comparison and append | 2.081 / 2.630 | 0.900 / 1.741 |
| Data parse inside that comparison | 1.270 / 1.801 | 0.686 / 1.532 |
| Ordinary batch assembly | 0.152 / 0.174 | 0.057 / 0.089 |

For each worker stage, take the maximum over worker slots in each scan
before computing percentiles. Worker stages can overlap and some stages
are nested. Use the stock read time for the engine comparison.

A separate single-worker run sampled `GC.stats.total_bytes` at the stage
boundaries. All 48 stock scans and 48 instrumented scans matched RowBinary
and the physical row offsets. The paired median instrumentation delta was
13,584 allocated bytes. The measurements are cumulative allocation per
read, with nested spans shown separately.

| Stage | Median allocated MiB per read |
| --- | ---: |
| Complete read with allocation hooks | 24.90 |
| Coordinator preparation | 18.72 |
| Selected JSON capture within preparation | 5.97 |
| `ensure_prepared!` within preparation | 12.13 |
| Root Dynamic output paths | 3.09 |
| Typed paths | 1.58 |
| SharedData Copy/Data comparison and append | 1.37 |

Preparation accounted for a median 75.2% of allocated bytes. The
[object site framer](../src/crystal-click/internal/compact_json_object_site_framer.cr)
requests an owned snapshot from `shard.bytes` to retain the event and a
second snapshot just to compute its length. The expanded `doc` intervals
in marks 0–3 sum to 1,491,606 bytes (1.42 MiB) for that second copy. The
first candidate is to take the length from the retained snapshot and keep
the existing ownership and validation. See the
[single-snapshot results](#single-snapshot-mrk4-object-framing). The
[sparse capture](../src/crystal-click/internal/compact_part_physical_window_capture.cr)
also deep-copied the freshly returned granules into its private mark map.
See the [granule map results](#reuse-the-sparse-compact-json-granule-map)
for the effect of retaining the map directly.

With one and four workers, the stock probe rejected post-open checksum
mutations at offsets 0 and 30,030 in `data.bin`. The second mutation
covered a Data-only frame. A Copy/Data disagreement with valid checksums
was rejected before the first public callback at either worker count.
The grouped Release specs above passed 73 examples with both native
fixtures, including source mutation between callbacks and Copy/Data
disagreement in a filtered-out row.

| Evidence | SHA-256 |
| --- | --- |
| `51ce410` Release filter probe | `a6e5bad1b5f8ac9b476713907d69ec00c1a888f57d06b9f1a689a6f8d51384dc` |
| Interleaved timing and worker receipts | `30d74265b23ebd14465c936d36be7ef5b11e57a72a805dddc1bd25b845600134` |
| Filter stage probe | `348b6e451b8c2a06aa484280565301d7634d302fbde3f1cf07fe280f1d02834a` |
| Paired stock and filter stage report | `d5f5ce1ca9679499f156dbf765d46b2eae06df0e6fb3028adaeba7ca27adfcc6` |
| Single-worker allocation probe | `8cf6fcbd6da86fec861fbfbb4b8d0af3f7a44ca9e9557abe3789bf2470cd857e` |
| Paired stock and allocation report | `0bcfdf3e81806010f867863bedb3ebe062bf2efa43c3f26dfc8f7d5154d4b2de` |
| Stock probe corruption controls | `e18365fb423a31406b382382447e9641fd1709073ce70a1b5d982434bb6a24d7` |
| Grouped Release spec output | `3af287a6a1919d8c81bc7d11e53449e671ea13680f09ab0a1a335d2acff3dc60` |

### Single-snapshot MRK4 object framing

The MRK4 framer now accounts for tape length from the detached payload it
retains for each event. Previously it requested a second detached payload
to obtain that length. The framer retains the same event, callback and
wire-budget checks. In this fixture the four expanded `doc` mark ranges
sum to 1,491,606 bytes of avoided copying per scan.

The stock and optimized Crystal Release probes start from `8fe517e` and
differ only in the framer change. Both use Boehm GC and read an isolated
copy with all 13 part files byte-identical to the official ClickHouse
26.10.1.1201 server's live part. The filter, marks, RowBinary oracle and
clock boundaries match the [baseline](#filtered-overflow-baseline-at-51ce410).
The server clock includes its SQL pipeline. Crystal also checks the original
row offsets and compares SharedData Copy and Data before delivery.

Each campaign alternates the worker order across four passes and opens
fresh Crystal probes for each of eight blocks per pass and worker count.
Each block runs two warmup triples and six timed triples, with all six
engine orders present in the timed triples. The campaigns each provide
192 timed samples per engine and worker count. Every timed and warmup
sample matched the exact RowBinary oracle. The one-minute host load fell
from 19.47 to 17.92 during the first campaign and from 9.88 to 9.22 during
the repeat. Four untimed query and thread log witnesses confirmed four
selected marks and one 8,192-row reader or four 2,048-row readers.

| Campaign | Workers | Crystal read stock → optimized p50 / p95, ms | Crystal stock through RowBinary p50 / p95, ms | Crystal optimized through RowBinary p50 / p95, ms | ClickHouse Server through RowBinary p50 / p95, ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| First | 1 | 14.980 / 17.211 → 14.189 / 16.692 | 18.881 / 21.546 | 18.231 / 21.249 | 18.638 / 19.192 |
| First | 4 | 14.659 / 17.504 → 12.995 / 16.964 | 18.809 / 22.192 | 16.849 / 21.813 | 18.184 / 19.085 |
| Repeat | 1 | 14.611 / 17.655 → 13.797 / 17.586 | 18.532 / 22.337 | 17.637 / 22.018 | 18.405 / 19.868 |
| Repeat | 4 | 13.464 / 16.304 → 13.081 / 16.373 | 17.143 / 20.606 | 17.137 / 20.461 | 17.942 / 18.708 |

Allocated bytes decreased in all 768 timed Crystal pairs. Paired median
savings were 1.42 MiB at both worker counts in both campaigns, about 5.7%
of read allocations. In the repeat, the median allocation fell from 24.88
to 23.46 MiB at one worker and 24.89 to 23.47 MiB at four. Median Boehm
collections fell from 5 to 4 and from 6 to 5, respectively.

The one-worker read median improved by 5.3% and 5.6% across campaigns.
The four-worker median improved by 11.4% in the first campaign and 2.8%
in the repeat. Four-worker read p95 fell 3.1% in the first campaign and
rose 0.4% in the repeat. Several passes had a higher candidate median and
the four-worker combined median was nearly tied in the repeat, with a
paired median difference of +0.120 ms. These latencies are specific to
this workload and shared host. In the repeat the optimized combined p50
was 4.2% and 4.5% below the server at one and four workers. The
corresponding p95 was 10.8% and 9.4% above it.

The grouped Release suite passed 91 examples, including both native
fixtures and the MRK3, MRK4 and physical window capture specs. The optimized
probe rejected the post-open frame checksum mutations at offsets 0 and
30,030 and a valid-checksum Copy/Data disagreement at both worker counts.
The disagreement produced zero delivery callbacks.

| Evidence | SHA-256 |
| --- | --- |
| `8fe517e` Release filter probe | `761ef87e3fddaadb4aca11b465f6c959c2c55130615ffe2b02b50cf206bb75be` |
| Single-snapshot Release filter probe | `d330c1fea9a1c25ab64a6ed69e76387a8b213c08ab72111c6784c8cedd8ae46d` |
| First interleaved report | `a344548f2db35a656c0fa5d5fcd3413adaba10a047e48ec07259c7b2cf69fae3` |
| Repeat interleaved report | `c39b9da6de3c7608a96bee4c802843eb9febf2fe1c12c980975bf8d0c0941896` |
| ClickHouse query and thread log witnesses | `81488f32f2761718d78caaa9ed2b1013cdeee2199fc60bcc6c5c631598f12bb7` |
| Optimized probe corruption controls | `31cb2cbcbaedf04f3674688281d81d954253f7997a1ae59a7cfd276f0df45fda` |
| Grouped Release spec output | `904168940a0cc9b6024f0d2e338437c3b19c00b36da2e06d532fe2b6ebd95b85` |

### Reuse the sparse Compact JSON granule map

The sparse capture takes ownership of the freshly authenticated map via
`read_selected_column` after validating the mark keys. The private map
retains 1,491,606 bytes of decoded `doc` payload across the four selected
marks. The prior constructor copied those bytes into a second map. Public
accessors return detached snapshots.

The Crystal probes start from `0ab3fad` and differ only in sparse capture
ownership. Both use Crystal 1.22.3 Release and Boehm GC. This run uses the
official ClickHouse 26.9.22.1 server. The 13 files of its live
overflow part match the Crystal fixture byte for byte, including the pinned
`data.bin` and `data.mrk4` hashes. All three arms read marks 0–3, filter on
`id % 4 = 0`, and return 2,048 rows and 482,839 RowBinary bytes with the
[pinned digest](../scripts/compact_json_filter_scan_benchmark.py). Every
Crystal sample also checks the original row offsets and uses the masked route.

The [server SQL and clock boundaries](#filtered-rowbinary-comparison-with-clickhouse-server)
apply here. The server clock includes the SQL pipeline through buffered
RowBinary output. Crystal validates SharedData Copy and Data and rechecks
the source before batch delivery. The Crystal read-only clock ends before
serialization. The [matched storage contract](#matched-storage-measurement-for-filtered-json)
defines equivalent checks for a direct `readRows` comparison.

Four passes alternate one and four workers on the M2 Max. Each pass and
worker count has eight blocks with two warmup triples and six timed triples,
one per engine order. The p50 is the median and the p95 uses nearest rank
over 192 timed samples per arm and worker count. One-minute load sampled at
block boundaries ranged from 8.45 to 8.76. Untimed ClickHouse query and
thread logs recorded four selected marks and one 8,192-row reader or four
2,048-row readers, respectively.

| Workers | Crystal read p50 / p95, ms before → after | Crystal through RowBinary p50 / p95, ms before → after | ClickHouse through RowBinary p50 / p95, ms | Crystal after vs ClickHouse p50 / p95 |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 14.265 / 17.685 → 13.603 / 17.749 | 18.267 / 22.015 → 17.567 / 22.338 | 18.825 / 21.008 | −6.7% / +6.3% |
| 4 | 13.731 / 16.520 → 12.729 / 15.686 | 17.665 / 21.256 → 16.755 / 20.013 | 18.330 / 19.808 | −8.6% / +1.0% |

| Workers | Median Boehm allocation per read, MiB before → after | Median paired bytes saved | Median collections per read before → after |
| ---: | ---: | ---: | ---: |
| 1 | 23.458 → 22.008 | 1,520,240 | 4 → 3 |
| 4 | 23.462 → 22.013 | 1,522,528 | 5 → 4 |

Every timed Crystal pair allocated fewer bytes, with median savings of 6.2%
at either worker count. The read p50 fell 4.6% at one worker and 7.3% at four.
The pooled read p95 rose 0.4% at one and fell 5% at four. Per-pass read
p95 deltas changed sign at both worker counts on the shared host.

Untimed diagnostics recorded 16 LZ4 frame decodes per scan in both
builds at both worker counts. Both builds rejected post-open checksum
mutations at offsets 0 and 30,030 in `data.bin`, including the Data-only
frame, and a valid-checksum Copy/Data disagreement with zero callbacks.
The grouped Release suite passed 61 examples with both native fixtures.
It exercises detached sparse snapshots, a Copy/Data disagreement in a
filtered-out row, and source revalidation between callbacks.

| Evidence | SHA-256 |
| --- | --- |
| `0ab3fad` Release filter probe | `3427b8f84fce07b0069dcdf40fd3b76190ab7a44e6d77e378fe29b9c52ba1c` |
| Granule map Release filter probe | `e1376d111d9e5874ed07ec69b1c1ad3ee248eaf7a4f5037664607fb8eebef095` |
| Official ClickHouse 26.9.22.1 binary | `88f17f9235c8a0f65b84a05f0ac2f7d70983d4f2b7f9c4def854ae3163422288` |
| Interleaved timing report | `6cc115ac4766eb74cc8a1bc9c4a3e755ce88fdea238d1bc65e81b42284f1fc37` |
| Timed and warmup records | `e797d666fad2f1de9ac0b55a693a966b008c2da39a5f0e9292c5a5f9c657f523` |
| ClickHouse query and thread log witnesses | `c4565f172b06b8c2d1e853f0466c6632111f04aca7cc4e7e831bf72ee6929526` |
| Native corruption and frame-count controls | `bc7cbf096b1767c6bd66dafd88308a3acbe5aeedd58cbb7d165513bd4e984e42` |

### Filtered overflow on ClickHouse 26.11

On November 20, 2026, `chctl local install 26.11` selected official macOS
ARM64 build `26.11.1.2919` (`f18618f`). The comparison interleaved that build,
official `26.9.22.1` (`163bf6a`), and Crystal `2ddf536` on an M2 Max. The
Crystal probe used 1.22.3 Release with `-Dpreview_mt -Dexecution_context`
and Boehm GC enabled.

Both servers attached copies of the pinned overflow part and preserved
all 13 original files. Both generated identical attachment metadata for
`_block_offset` and `_block_number`. The
[server SQL and clock boundaries](#filtered-rowbinary-comparison-with-clickhouse-server)
apply here. Each sample evaluated `id % 4 = 0` across 8,192 rows and returned
the same 2,048 rows and 482,839 RowBinary bytes. Crystal also verified the
source offsets and checked SharedData Copy against Data. Each server used
`checksum_on_read=1`. Untimed Crystal controls rejected a post-open
checksum mutation and a valid-checksum Copy/Data disagreement.

Four passes alternated one and four requested readers. Each pass and
reader count used eight blocks with two warmup triples and six timed
triples, one per engine order. There are 192 timed samples per engine and
reader count. p50 is the median and p95 uses nearest rank.

| Requested readers | CH 26.9 p50 / p95, ms | CH 26.11 p50 / p95, ms | Crystal p50 / p95, ms | CH 26.11 vs 26.9 p50 / p95 | Crystal / CH 26.11 p50 / p95 |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 24.461 / 88.961 | 10.228 / 33.966 | 26.566 / 64.178 | −58.2% / −61.8% | 2.60 / 1.89 |
| 4 | 23.877 / 63.166 | 10.364 / 25.378 | 26.153 / 57.586 | −56.6% / −59.8% | 2.52 / 2.27 |

Crystal read-only p50 / p95 was 19.577 / 45.623 ms at one worker and
19.124 / 46.341 ms at four, with median Boehm allocations of 22.012 and
22.015 MiB per read. One-minute host load ranged from 20.18 to 27.34.
Both ClickHouse percentiles improved in every pass. Crystal's p50 was
higher than 26.11 in every pass, and the one-worker p95 ordering reversed
in one pass.

Untimed logs for both server builds show four selected marks, 8,192
selected rows, 136,154 compressed bytes, and 12 compressed blocks.
`max_threads=1` used one physical reader. At `max_threads=4`, the smoke
and diagnostic queries used two to four physical readers across the two
builds. Crystal assigned one mark to each of its four workers.

In this query, `toJSONString(doc)` reaches the SharedData text path in
[#128339](https://github.com/ClickHouse/ClickHouse/pull/128339). That path
serializes the encoded value without constructing a temporary Dynamic
column for each shared value. The
[Compact file-order backport](https://github.com/ClickHouse/ClickHouse/pull/133221)
also ships in this build. The fixture already reads `id` then `doc` in
physical order. The timing compares whole builds through buffered
RowBinary and includes the server SQL pipeline.

The 26.11 binary SHA-256 is
`f997931c73eba6b8af5e2215b0d58655f0c990efe6da551ed359bf3599ea6514`.
The interleaved report SHA-256 is
`5b7a03ba64a3d6d5842d69d425d2ca0b5dab09e1c554173d694c1113d9104f7b`.

### Reusable columnar RowBinary writer

[`CompactJsonColumnarRowBinaryWriter`](../src/crystal-click/internal/compact_json_columnar_rowbinary_writer.cr)
reuses one JSON builder and row buffer for an ordered columnar scan. It
writes borrowed SharedData String slices through the existing JSON byte
escaper while the batch owns them. Keys and numeric values also use the
reused builder. The same writer serves filtered and full columnar output.

The interleaved comparison used stock `763c04e`, its writer-only variant,
and official ClickHouse `26.11.1.2919` on the same M2 Max. Both Crystal
probes used Crystal 1.22.3 Release, `-Dpreview_mt -Dexecution_context`,
and Boehm GC. They read the pinned overflow part using the masked
`id % 4 = 0` route on marks 0–3. All 13 original files matched the
server's attached copy before and after the run. The
[server SQL and clock boundaries](#filtered-rowbinary-comparison-with-clickhouse-server)
apply here. Crystal's interval includes Copy/Data verification. The
ClickHouse interval includes the SQL pipeline through buffered RowBinary.

Four passes alternated one and four workers. Each worker count and pass
used eight blocks with two warmup triples and all six engine orders as
timed triples. All 1,152 timed samples and 384 warmups produced 2,048
ordered rows and 482,839 bytes matching the pinned RowBinary SHA-256.
Crystal also checked the original row offsets and worker assignments.
p50 is the median and p95 uses nearest rank over 192 timed samples per
arm and worker count. One-minute host load was 8.82 at start and 9.41 at
finish.

| Workers | Stock p50 / p95, ms | Reused writer p50 / p95, ms | CH 26.11 p50 / p95, ms | Reused vs stock p50 / p95 | Reused / CH p50 / p95 |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 19.098 / 23.612 | 16.553 / 21.326 | 7.282 / 9.665 | −13.3% / −9.7% | 2.27 / 2.21 |
| 4 | 16.267 / 20.777 | 15.151 / 17.314 | 6.914 / 8.095 | −6.9% / −16.7% | 2.19 / 2.14 |

| Workers | Serialization p50 / p95, ms before → after | Median serialization allocations, MiB | Median scan and serialization allocations, MiB | Median collections during serialization |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 4.190 / 5.228 → 1.506 / 2.556 | 8.084 → 1.063 | 30.092 → 23.073 | 2 → 0 |
| 4 | 3.880 / 5.115 → 1.565 / 2.214 | 8.084 → 1.063 | 30.097 → 23.075 | 2 → 0 |

Both probes took the same additional `GC.stats.total_bytes` and
`GC.prof_stats.gc_no` snapshots after the serialization and combined
clocks stopped. The new writer saved 7,361,320 and 7,361,976 bytes in the
median paired serialization at one and four workers, respectively.
Reading still allocated about 22 MiB per scan. Read-only p50 / p95 moved
from 14.915 / 18.430 to 15.018 / 19.508 ms at one worker and from
12.510 / 15.922 to 13.346 / 15.717 ms at four. Combined p50 and p95
improved in all four passes at each worker count.

Six untimed ClickHouse query and thread logs showed four selected marks,
8,192 selected rows, 136,154 compressed bytes, and 12 compressed blocks.
They recorded one and four threads with positive read rows for the
respective worker settings. Both Crystal builds rejected post-open
checksum mutations at offsets 0 and 30,030 and a valid-checksum Copy/Data
disagreement before any callback at each worker count. The full columnar
probe matched the 8,192-row unfiltered oracle with the reused writer at
both worker counts. ClickHouse reported `CHECKSUM_DOESNT_MATCH` when
reading an isolated copy with the first checksum byte flipped.

| Evidence | SHA-256 |
| --- | --- |
| Stock Release filter probe | `6495c5c14166457949593658c50a6c183e81114e3895cd108b54b25607eac167` |
| Reused writer Release filter probe | `8132f3bbdb4a0624be6f00ff928613c752ff356f63a81ecfc170a3a040dc24b9` |
| Interleaved timing report | `af36d548f595ebc7666526b0026ed98652e8882110d19fdcf999fe53266670b5` |
| Timed and warmup records | `bf9eea1d1a22ec27f814e91f810f9e73a77eba11db91fe3c9f90fd47f0d95acb` |
| ClickHouse query and thread log witnesses | `37baf4dc08551c666bb9d3cdc8a8398cd3a358b74845cb4fb6c09e8dc18c91d1` |
| Crystal corruption controls | `119e1ed498cbab8100ac8f567779467252f46f5d2b95e3adfde535989ed28e92` |
| ClickHouse corruption control | `edfcf854f675d37ed64d455685881c3f75b230ec1ab9a07610c3119cc898d8c8` |

### Reuse authenticated sparse JSON shards

The allocation probe starts from `ecd419e` with Crystal 1.22.3 Release,
`-Dpreview_mt -Dexecution_context`, and Boehm enabled. It samples
`GC.stats.total_bytes` at stage boundaries in a disposable build. The
table partitions one measured single-worker read after two warmups on
the pinned overflow part. The instrumented scan allocated 23,080,720
bytes, within 0.05% of its uninstrumented counterpart. Both matched the
RowBinary oracle and physical row offsets.

| Read stage | Allocated MiB |
| --- | ---: |
| Selected JSON capture | 4.52 |
| Sparse granule and shard roster detachment | 2.89 |
| Framer event and cursor snapshots | 2.93 |
| Remaining per-mark parsing and preparation | 4.85 |
| Other coordinator preparation | 0.67 |
| Worker mark decode | 6.07 |
| Other read work | 0.08 |
| Total | 22.01 |

Coordinator preparation accounted for 15.86 MiB across the first five
rows. The sparse granule lookup allocated 1,510,928 bytes and the shard
getter allocated 1,517,168 bytes. Each preserved another copy of the
same 1,491,606 bytes of selected JSON substreams.

Sparse preparation now takes the capture-owned granule and a private
copy of its shard reference array through namespace-protected accessors.
The coordinate context retains the original shard owners for its byte
and mark checks. The framer still detaches its parser inputs. Public
granule, shard, and byte accessors continue to return detached snapshots.

#### Interleaved Release comparison

Stock `ecd419e`, the sparse-shard change, and official ClickHouse
`26.11.1.2919` ran on the same M2 Max. All 13 original files in the
overflow part matched the server's attached copy before and after the
run. The masked `id % 4 = 0` scan selected marks 0–3 and returned 2,048
ordered rows and 482,839 RowBinary bytes in every sample. Crystal also
verified physical row offsets and worker assignments. Six untimed query
log witnesses confirmed four selected marks and one or four active
ClickHouse readers for the two worker settings.

Four passes alternated worker counts. Each pass used eight blocks per
count, with two warmup triples and all six engine orders as timed
triples. The table uses the median and nearest-rank p95 over 192 timed
samples per arm and worker count. The shared host's one-minute load
averages at pass boundaries ranged from 12.01 to 13.08.

The [server SQL and clock boundaries](#filtered-rowbinary-comparison-with-clickhouse-server)
apply. The two clocks end at buffered RowBinary. ClickHouse includes the
SQL pipeline with `checksum_on_read=1`. Crystal includes source
revalidation and Copy/Data checks across all rows of the selected marks.

| Workers | Stock p50 / p95, ms | Reused shards p50 / p95, ms | CH 26.11 p50 / p95, ms | Reused shards / CH p50 / p95 |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 15.904 / 17.499 | 15.325 / 16.458 | 7.043 / 7.439 | 2.18 / 2.21 |
| 4 | 14.357 / 16.701 | 14.387 / 16.271 | 6.668 / 7.153 | 2.16 / 2.27 |

| Workers | Crystal read p50 / p95, ms before → after | Median Boehm allocation per read, MiB before → after | Median collections per read before → after |
| ---: | ---: | ---: | ---: |
| 1 | 14.435 / 16.084 → 13.823 / 14.933 | 22.011 → 19.111 | 5 → 5 |
| 4 | 12.742 / 14.678 → 12.641 / 14.794 | 22.017 → 19.114 | 5 → 4 |

Every timed Crystal pair saved allocations. The median paired savings
were 3,040,624 and 3,038,472 bytes at one and four workers, respectively.
Time through RowBinary improved by 3.6% at p50 and 6.0% at p95 with one
worker, with improvements in all four passes. At four workers the
pooled p50 moved by +0.2%, the pooled p95 by −2.6%, and both per-pass
deltas changed sign.

Untimed corruption checks on the candidate rejected bad compressed
checksums at offsets 0 and 30,030 and valid-checksum Copy/Data
disagreements with zero callbacks at one and four workers. The grouped
Release suite passed all 79 examples with the regular and overflow
native fixtures. It covered detached sparse snapshots, filtered-out
Copy/Data corruption, and source revalidation between callbacks.

| Evidence | SHA-256 |
| --- | --- |
| Stock Release filter probe | `08b931f3ad97fdf9a9d9a13c93c66d3d4c8cf061ed12fafb14ab5168616cccd8` |
| Sparse-shard Release filter probe | `11babaa1258d1a920e9ec26c3e8cb325fc48fe97048e9be4c7b0603909e19430` |
| Allocation stage samples | `9673d9b782610610b5f500caae754b4bd35e505175056a3d1c53bc61aa530fa1` |
| Interleaved timing report | `acf6b34c2267dc03ca9405b5e031117a308552d62e850bc7d6da17b72f328cf2` |
| Timed and warmup records | `1252ff9b35dcc0fbe14c1ce7f1d5a829443e8157d8a057aa71def4520427dca5` |
| ClickHouse query and thread log witnesses | `861fe3747ab34d027ee4bd91dc0f441ebb1b1ee0f35d2d1dcbfdcfbb04f9a98b` |
| Candidate corruption controls | `03d5dee887de2c1359200c046489240af2d568bbf708bc8ff56fcfffd5abf9b1` |
| Candidate four-worker checksum controls | `a0bf07eabce9b32da2d7cdd6522c73a508ad67ca1d5e453caed83b5eac365bf2` |
| ClickHouse byte-zero checksum control | `96e277d375e974569be0ddba0328643d201a1623cb5bf053a18180d8f5895415` |
| ClickHouse Data-only checksum control | `f7bd70d49fdd57d49f4a17620969d9b35267e15628cb06924712c54fa1459638` |
| Crystal LZ4 frame diagnostics | `5c45405f9578679512331fab82e93e1aa14a3c60bc5dd13beb6d7e6824e7d45f` |

#### Differences from ClickHouse 26.11 on this part

Untimed Crystal diagnostics recorded 16 LZ4 frames and 1,557,142 decoded
bytes in both builds at either worker count. The MRK4 offsets and frame
headers place `id` in four frames and `doc` in twelve. Four of the twelve
carry only `doc.object_shared_data.1.data`, one 73,772-byte decoded
interval per mark. Crystal captures those intervals to check SharedData
Copy against Data across each selected mark. ClickHouse logs twelve
total compressed blocks for the same query. Its
[Compact reader](https://github.com/ClickHouse/ClickHouse/blob/f18618f778f11bee55b37e189a40e2f62cf29d7e/src/Storages/MergeTree/MergeTreeReaderCompact.cpp#L283-L295)
supplies a substream mark seek callback, so its
[SharedData reader](https://github.com/ClickHouse/ClickHouse/blob/f18618f778f11bee55b37e189a40e2f62cf29d7e/src/DataTypes/Serializations/SerializationObjectSharedData.cpp#L1585-L1651)
can skip flattened per-path Data on a full-column read. It loads
[Copy values in bulk](https://github.com/ClickHouse/ClickHouse/blob/f18618f778f11bee55b37e189a40e2f62cf29d7e/src/DataTypes/Serializations/SerializationObjectSharedData.cpp#L1744-L1802)
into the output String column. With a flipped checksum byte at offset
0 in a separate attached part, ClickHouse returned `CHECKSUM_DOESNT_MATCH`.
With only byte 30,030 flipped, it returned the exact RowBinary oracle at
both worker counts. That byte belongs to the Data-only frame at mark 0.
The end-to-end ratio also includes different preparation, validation,
filtering, and serialization work.

An internal framer and cursor could share the scan's authenticated
slices while keeping detached public snapshots. Capture also builds
fresh ranges, shard owners, and then detached granules. Transferring
ownership from range decoding into a scan-local allocation could avoid
copies at these boundaries. A separate worker-side target is the array
of decoded comparison values built for each SharedData path. A streaming
comparison or worker-owned buffer can preserve presence, type, and value
checks for all rows and append only selected cells. Measure these changes
independently before moving data-dependent mark preparation off the
coordinator. Parallel preparation must still authenticate the entire
selected grid before delivery. The physical `id` and `doc` frame sets
are disjoint on this fixture. A shared decompression workspace could
reuse buffers across these two reads.

### Transfer sparse JSON buffers and reuse comparison storage

Sparse MRK4 capture takes ownership of freshly decoded ranges. The framer
and bulk cursor share the authenticated shard payloads. Public snapshots
and escaping parser extents keep their own storage. The key and JSON
captures share one decode workspace. A complete LZ4 or ZSTD frame with one
destination decodes directly into that destination. An overlapping or
partial frame uses the workspace and copies each requested intersection
into an independent result.

Each columnar arena retains one SharedData path comparison buffer. It
charges its capacity together with the live path bindings and clears
value references after every comparison, including exceptions. Prepared
marks record their checked retained workspace once. Copy/Data verification
still covers rejected rows inside every selected mark. The coordinator
authenticates the complete selected mark grid before the first JSON
callback and rechecks the source at delivery.

#### Interleaved Release results

Crystal `c5bba4a`, this change, and official ClickHouse `26.11.1.2919`
used the same Compact JSON overflow part on an M2 Max. All 13 original
part files matched between the local and attached copies before and after
timing. Both Crystal builds used Crystal 1.22.3 Release,
`-Dpreview_mt -Dexecution_context`, and Boehm GC. Each run evaluated
`id % 4 = 0` on the 8,192 rows in marks 0–3 and returned the same 2,048
ordered rows and 482,839 bytes. Every sample matched the RowBinary
oracle `527ac21142b66b1a4c51095218c19eab1061fdc365e978f79f9354386aa74dbb`.
Crystal also checked the source offsets and verified that the workers
covered each mark exactly once. Untimed ClickHouse logs confirmed four
marks and one or four readers.

Four passes alternated the worker count. Each pass used eight blocks
per count, with two warmup triples and all six engine orders as timed
triples per block. Each cell has 192 timed samples. The one-minute
system load across blocks ranged from 9.52 to 12.34. Both clocks end at
buffered RowBinary. ClickHouse includes the SQL pipeline and verifies
checksums on read. Crystal also revalidates the source at delivery and
compares Copy and Data throughout each selected mark. See the
[server query and clocks](#filtered-rowbinary-comparison-with-clickhouse-server)
and the [difference in checks](#differences-from-clickhouse-2611-on-this-part).

| Workers | Stock p50 / p95, ms | Candidate p50 / p95, ms | CH 26.11 p50 / p95, ms | Candidate / CH p50 / p95 |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 15.695 / 17.380 | 11.280 / 12.578 | 7.382 / 8.316 | 1.53 / 1.51 |
| 4 | 14.623 / 16.977 | 10.562 / 12.244 | 6.976 / 8.132 | 1.51 / 1.51 |

| Workers | Crystal read p50 / p95, ms before → after | Boehm allocation p50, MiB before → after | GC collections p50 before → after |
| ---: | ---: | ---: | ---: |
| 1 | 14.086 / 15.702 → 9.733 / 11.060 | 19.112 → 13.218 | 5 → 2 |
| 4 | 13.034 / 15.266 → 8.995 / 10.514 | 19.117 → 13.224 | 5 → 3 |

Time through RowBinary fell by 28.1% at p50 and 27.6% at p95 with one
worker, and by 27.8% and 27.9% with four. Both quantiles fell in each
pass at both worker counts. Every timed pair saved allocations. The
candidate's one-to-four worker speedup was 1.07× at p50 and 1.03× at
p95 on this four-mark part.

ClickHouse `CHECK TABLE` passed on the attached part. Both Crystal
worker counts rejected checksum changes at offsets 0 and 30,030, and
a valid-checksum Copy/Data mismatch, before delivering a JSON batch.
The integrated Release suite passed 167 examples with the native JSON
fixtures, including output ownership, workspace limits, and retry after
a failed comparison.

| Evidence | SHA-256 |
| --- | --- |
| Stock Release filter probe | `443be08a968422bce50e9ecc3998bd3dca7b972518e5dc7e6ca1be78a7b7597e` |
| Candidate Release filter probe | `d094b4eaf46abce7b360ec6fc91512329452f0fe0a9c4512be525724c32b72af` |
| Official ClickHouse binary | `f997931c73eba6b8af5e2215b0d58655f0c990efe6da551ed359bf3599ea6514` |
| Timed and warmup records | `d630b4e792f6c5a726e71f3ef66164d059b1ae6ed5660960c70e0c7ee08fdc6d` |
| Timing summary | `d5850aec844fcdde0d8acd577d4462efbabc07b634de14cc9b24da463ded98be` |
| ClickHouse query and thread log witnesses | `3bce74180932514c08b0ac229bd48b67ef3f0616384a5f08108d9ebbe60afdc4` |
| Post-run part and source integrity | `4e3c30b240e4ea23ebf6e759385b4341aae7498577d1a1a2e966c50598f114f9` |
| Candidate corruption controls | `0162774d79fbc9a1e0a15d39976f2531dd699ae6cc50c775dc739106cef8ce1f` |
| Integrated Release spec output | `d445bf5682ee1c2d2b0ac4534694036333b547fde38a528d4a2827677f86bb74` |
| Matched allocation stage samples | `471eec64696fb4eeabebbe8a3ca8317513e3a1652fc2e49be628d61ecf9b02a8` |

#### Allocation by read stage

An instrumented Release pair recorded twelve warmed samples per build and
worker count. Each sample checked the same RowBinary and source offsets.
Allocation is the process-wide Boehm allocation delta in MiB. Sparse
capture and mark preparation are both included in the coordinator interval.

| Workers | Sparse capture before → after | Mark preparation before → after | Whole coordinator before → after | After coordinator before → after |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 4.52 → 1.65 | 7.81 → 5.43 | 12.96 → 7.63 | 6.15 → 5.59 |
| 4 | 4.52 → 1.65 | 7.81 → 5.43 | 12.96 → 7.63 | 6.15 → 5.59 |

Both builds still decode 16 LZ4 frames and 1,557,142 bytes at both worker
counts. Candidate LZ4 time is about 0.18 ms in these diagnostics. The
sequential mark preparation stage takes 2.58 ms with one worker and
2.92 ms with four. The instrumented timings locate costs within Crystal.

Mark preparation still shares an aggregate codec budget and checks that
the layout, typed schema, and callback schedule agree across selected
marks. To prepare marks in parallel, workers would need to reserve their
share of the budget before decoding and jointly satisfy the workspace
bound. The ordered preflight must still pass before publishing any batch.

#### Copy-based filtered JSON reads

The filtered MRK4 Advanced root reads build SharedData from `Copy`.
Per-path `Data` remains available for explicit `verify_copy_data: true`
scans. See the [filtered read policy](COMPACT_JSON_READER_FRONTIER.md#copy-based-reads-of-filtered-compact-json)
for the layout, source validation, and borrowing contract.

Both Crystal builds and ClickHouse Server 26.11.1.2919 used the same
8,192-row overflow part at marks 0–3. The predicate `id % 4 = 0`
returns 2,048 rows and 482,839 identical RowBinary bytes. The stock
Crystal build is `6090e6e`. Crystal runs in Release with Boehm enabled.
ClickHouse uses `checksum_on_read=1`. Its query and thread logs
confirmed four selected marks with one or four physical readers.

| Predicate | Stock or strict LZ4 frames | Copy-based LZ4 frames |
| --- | ---: | ---: |
| Empty | 4 | 4 |
| One mark | 7 | 6 |
| Spread across four marks | 16 | 12 |
| All rows | 16 | 12 |

On the spread predicate, LZ4 output dropped from 1,557,142 to 1,262,054
bytes at both worker counts. ClickHouse also reported 12 decompressed
blocks and 1,262,054 bytes with the same predicate. The instrumented
Crystal build reported zero per-path Data decodes in both filtered
APIs. The probe accepts `--verify-copy-data` before `--stdin` for the
strict interval. Use the [separate LZ4 counter build](#filter-first-advanced-root-json-scan)
to reproduce these counts.

Native controls corrupted one frame at a time after reader admission.
At offsets 30,030 and 8,218 the frames respectively contain only Data
and required JSON bytes. At one and four workers the Copy-based scan
returned the original RowBinary after the first mutation and rejected
the second before any batch. Strict mode rejected both mutations and
a Copy/Data value disagreement with valid frame checksums.

The spread comparison interleaved stock, Copy-based, and server samples
in all six orders. Four passes at each worker count used eight blocks
with two warmup triples and six timed triples per block. All 1,536
outputs matched the pinned RowBinary, including 192 timed samples per
build and worker count. Both Crystal builds also verified physical row
offsets. One-minute host load ranged from 9.30 to 9.64.

The [server SQL and clock boundaries](#filtered-rowbinary-comparison-with-clickhouse-server)
apply here. Crystal times plan preparation, filtering, ordered delivery
with source rechecks, and RowBinary serialization. ClickHouse uses the
server elapsed time through buffered RowBinary and includes its SQL
pipeline. The figures describe those output paths. A storage-only
comparison requires a matched filtered `readRows` measurement.

| Workers | Stock p50 / p95, ms | Copy-based p50 / p95, ms | ClickHouse p50 / p95, ms | Copy-based / ClickHouse p50 / p95 |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 10.729 / 11.695 | 8.790 / 9.681 | 6.996 / 7.462 | 1.26 / 1.30 |
| 4 | 9.979 / 11.021 | 9.134 / 10.364 | 6.600 / 7.077 | 1.38 / 1.46 |

| Workers | Crystal read p50 / p95, ms, stock → Copy-based | Read allocation p50, MiB, stock → Copy-based | Read collections per sample p50 / p95, stock → Copy-based |
| ---: | ---: | ---: | ---: |
| 1 | 9.167 / 10.170 → 7.275 / 8.105 | 13.22 → 10.76 | 2 / 4 → 2 / 3 |
| 4 | 8.474 / 9.496 → 7.599 / 8.898 | 13.22 → 10.77 | 3 / 4 → 2 / 3 |

Copy-based p50 and p95 improved against stock in every pass, and both
percentiles remained above the server's in every pass. Pooled Copy-based
p50 fell 18.1% at one worker and 8.5% at four. Moving from one to four
workers raised Copy-based p50 by 3.9% and p95 by 7.1%. The server gained
1.06× at p50 and 1.05× at p95 over the same worker counts. Allocation and
collection counters cover the Crystal read interval up to serialization.

The timed report SHA-256 is
`0c6be2b276a1947e93a95535a522b1e6db07164381a03ac03a041922763a35e4`.
The candidate probe SHA-256 is
`2486998ad0c78a719e954344049311547bd8455f6d36f12eb8fe5f41877843d7`.

#### Worker scaling after Copy-based reads

The Copy-based baseline is `ce89601`. A new stock repeat on the same
part gave four workers a modest lead. The diagnostic below used the
same Crystal 1.22.3 Release build flags and Boehm allocator, with phase
timers in a disposable copy of the filter probe.
Every scan matched the filtered RowBinary and source offsets.

| Phase | 1 worker p50 / p95, ms | 4 workers p50 / p95, ms |
| --- | ---: | ---: |
| Prepare selection and JSON plan | 3.39 / 4.74 | 3.24 / 4.55 |
| Dispatch jobs | 0.003 / 0.008 | 0.010 / 0.014 |
| Wait for last worker result | 4.10 / 5.50 | 3.49 / 4.26 |
| Recheck source before delivery | 0.94 / 1.44 | 0.96 / 2.13 |
| Scan and serialize | 10.62 / 13.17 | 9.94 / 12.26 |

At four workers the median sum of the four decode windows was about
13.2 ms, with a 3.45 ms slowest worker window. At one worker the serial
decode window was 4.04 ms. These are elapsed thread intervals. The
coordinator allocated about 5.96 MiB in preparation and Boehm recorded
another 4.73 MiB while the workers decoded. The probe's transport mutex
switch gave mixed p50 and p95 results. The one-worker control, where
the switch has no effect on the transport, also varied across runs.

A separate four-worker stack sample found `BinaryBulkDecoder` creating
`BinaryValue` objects on all decode workers while Boehm refill calls
waited on the allocator mutex. Symbolized call sites include the typed
`tenant_id UInt32` decode and the Dynamic decode. The fraction of the
previous regression attributable to this contention remains open. The
serial plan preparation and delivery rechecks also limit the available
speedup.

The typed `UInt32` lane now decodes directly into a native slice and
publishes inline cells. The decoder accounts for every source row and
checks the complete stream extent before delivery. RowBinary consumes
the inline value directly. Public value access and snapshots still
materialize an owned `BinaryValue`.

The comparison uses the same `id % 4 = 0` predicate, ordered RowBinary
query, and [timing boundaries](#filtered-rowbinary-comparison-with-clickhouse-server)
above. Crystal runs in `--release -Dpreview_mt -Dexecution_context` with
Boehm enabled. ClickHouse uses `checksum_on_read=1`, a 2,048-row block
size, concurrent-read thresholds of zero, and a minimum read task of
one mark. Query, condition, and uncompressed caches and read-in-order
optimizations are disabled. Each timed server query logs its actual
reader count. The log join runs after timing. Every logged query must
read 8,192 rows across four marks and decompress 12 blocks totaling
1,262,054 bytes. Every Crystal scan also checks the mark assignments
and physical row offsets. Both engines produce the exact 482,839-byte
RowBinary result.

Each campaign rotated the three engines through all six orders, with
192 timed samples per engine at each worker setting. At four requested
readers, the engine can finish all four marks using fewer distinct
threads. The exact-four row retains each complete timing triple whose
ClickHouse sample used four physical readers.

| Campaign and readers | Samples per engine | Stock p50 / p95, ms | Inline UInt32 p50 / p95, ms | ClickHouse p50 / p95, ms | Inline / ClickHouse |
| --- | ---: | ---: | ---: | ---: | ---: |
| First, 1 | 192 | 12.792 / 36.512 | 12.772 / 33.636 | 9.669 / 30.004 | 1.32 / 1.12 |
| First, 4 requested | 192 | 14.196 / 30.068 | 12.225 / 31.855 | 9.741 / 22.331 | 1.26 / 1.43 |
| First, 4 physical | 133 | 13.475 / 28.775 | 11.484 / 31.408 | 9.067 / 18.424 | 1.27 / 1.70 |
| Repeat, 1 | 192 | 10.103 / 16.814 | 9.819 / 16.500 | 7.603 / 11.800 | 1.29 / 1.40 |
| Repeat, 4 requested | 192 | 9.728 / 14.684 | 8.391 / 11.333 | 7.261 / 9.688 | 1.16 / 1.17 |
| Repeat, 4 physical | 179 | 9.727 / 14.091 | 8.335 / 11.829 | 7.232 / 9.688 | 1.15 / 1.22 |

At four workers, combined p50 improved by 13.9% in the first campaign
and 13.7% in the repeat. The median improved in all eight passes. The
pooled combined p95 rose 5.9% in the first campaign and fell 22.8% in
the repeat. Six of the eight passes had a lower p95. Four-worker read
p50 / p95 fell from 11.847 / 26.666 to 9.759 / 25.239 ms in the first
campaign, and from 7.876 / 13.076 to 6.679 / 9.375 ms in the repeat.
The one-minute host load was 23.31–32.75 and 16.23–18.55, respectively.
On the repeat, moving from one to four Crystal workers gave 1.17× at
p50 and 1.46× at p95 for scan and serialization.

Read allocations fell in all 768 stock/candidate pairs. At four
workers the median went from about 10.77 to 9.36 MiB in both campaigns.
Boehm recorded one collection at p50 and two at p95 in both
four-worker builds. That counter covers the read before serialization.
The p95 of the combined output path remains sensitive to the run.

The Release fixture suite passed 192 examples. At each worker count
the candidate rejected mutations in the key and required JSON frames,
returned exact RowBinary in lazy mode with a mutated Data-only frame,
and rejected that frame in strict mode. Strict mode also rejected a
valid-checksum Copy/Data disagreement with zero callbacks. Positive
strict masked runs matched the RowBinary and source offsets.

| Evidence | SHA-256 |
| --- | --- |
| Phase timing report | `28d685a3aae542633d89a6f8f0e4be9e37b4b8c5f0bc5e34afed56353b9a5f48` |
| Four-worker stack sample | `7e57555c8e1e35e067e73d1fe41bbb35c29cef459027231b4a0262d56541f9e8` |
| Stock probe | `9cce69c8a8a4f5508930c60b0b975d8ca4e438419c8b723f5c3aebe468a6b460` |
| Inline UInt32 probe | `36d20451e8ab783679b6b5f5331219010a6139f7caf8a773306f73c5eb08b627` |
| ClickHouse 26.11.1.2919 | `f997931c73eba6b8af5e2215b0d58655f0c990efe6da551ed359bf3599ea6514` |
| First timing report | `73509e57d0dff9cab5ad2ad5094d01cecce5647282fe6d63b1137a2ad9557811` |
| Repeat timing report | `f694ff2c620c34b2889396fb56e39dee08c3c7c7e528c37bb02ee7fe130410f1` |
| Mutation controls | `68ad44480b76ab1bb8dbbc0a6dae1068afab1604cdb31954a1688182af404de4` |
| Strict masked controls | `73f63bd9f32951400515ed5febafb27f8c306a470849b6dc8269d1946d790e50` |

### Sequential Compact JSON preparation

This diagnostic starts from `51011a9` on the same overflow part, with
the same `id % 4 = 0` predicate, Boehm enabled, and Crystal 1.22.3
Release flags. Timers in a disposable build split the coordinator's
preparation interval. Two blocks per worker count ran in `1, 4, 4, 1`
order, with two warmups and ten timed scans in each block. Every scan
matched the 482,839-byte RowBinary and its physical row offsets. The
table reports the median and nearest-rank p95 over 20 scans per count.

| Preparation phase | 1 worker p50 / p95, ms | 4 workers p50 / p95, ms |
| --- | ---: | ---: |
| Admission fingerprints and filter preflight | 0.195 / 0.373 | 0.195 / 0.398 |
| Capture and authenticate filter keys | 0.095 / 0.142 | 0.093 / 0.165 |
| Evaluate predicate and build row selection | 0.054 / 0.068 | 0.053 / 0.060 |
| Recheck filter key source | 0.181 / 0.280 | 0.181 / 0.241 |
| Capture and authenticate selected JSON | 0.298 / 0.391 | 0.298 / 0.407 |
| Prepare the four selected marks | 1.650 / 2.747 | 1.848 / 3.336 |
| Assemble the part plan | 0.017 / 0.027 | 0.018 / 0.049 |
| Recheck plan source | 0.233 / 0.355 | 0.238 / 0.426 |
| Entire filtered plan preparation | 2.827 / 4.063 | 3.284 / 4.826 |

Within mark preparation, the callback schedule phase took 0.435 and
0.447 ms at p50. Ordinary stream materialization took 0.273 and 0.281 ms,
and SharedData Copy layout took 0.125 and 0.128 ms. Across the full
preparation interval, the sampled workspace observer cost was about
0.03 ms over its 2,065 calls. Phase percentiles can come from different
scans.

For a single Object owner, preparation now builds its callback events
from the owner-local prefix and body pairs. Those pairs already match
the parsed prefix roster and the physical body lane bindings. This
eliminates repeated descriptor traversals and owner lookups for each
phase. The reader validates the combined event roster, compares
it with the physical callback order, and authenticates the required
source frames. Plans with child Object owners use the recursive
schedule. The regression spec compares both event phases against that
schedule on root-only Advanced/MRK4 and MAP/MRK3 parts.

The paired diagnostic alternated the two builds in opposite orders at
each worker count, with 20 timed scans per build and count. One-minute
host load was 38.65–40.45. The callback schedule improved in every
block pair at p50. Entire preparation varied more at four workers.

| Phase | Workers | Baseline p50 / p95, ms | Single-owner reuse p50 / p95, ms |
| --- | ---: | ---: | ---: |
| Callback schedules across four marks | 1 | 0.460 / 0.633 | 0.266 / 0.354 |
| Callback schedules across four marks | 4 | 0.429 / 0.526 | 0.258 / 0.333 |
| Entire filtered plan preparation | 1 | 3.345 / 4.628 | 3.036 / 4.414 |
| Entire filtered plan preparation | 4 | 2.904 / 3.928 | 3.110 / 4.061 |

The read interval allocated 9.37 → 9.01 MiB at p50 with one worker and
9.38 → 9.01 MiB with four. This interval ends before RowBinary
serialization. Both builds authenticated four key frames and eight
selected JSON frames in preparation. Each of the 96 scans, including
warmups, matched RowBinary and physical row offsets.

A finer diagnostic retained both processes and alternated the order
within each of 48 scan pairs per worker count. The schedule's median
paired difference was −0.197 ms at one worker and −0.180 ms at four.
At four, the schedule was faster in all 48 pairs. Entire preparation
had median paired differences of −0.245 and +0.323 ms. The four-worker
offset was concentrated in the phase that materializes the prepared
mark owner, whose p50 went from 0.785 to 1.438 ms. Its SharedData Copy
layout decode went from 0.123 to 0.809 ms. In the candidate's four-worker
samples, Copy-layout p50 was 0.120 ms across seven scans with zero Boehm
collections and 0.820 ms across 41 scans with one collection. Collection
counts cover the entire read interval, so the timing of pauses within
preparation remains open.

The stock Release comparison used the same attached Compact overflow
part, query, and [timing boundaries](#filtered-rowbinary-comparison-with-clickhouse-server)
as the previous campaign. It rotated stock `51011a9`, single-owner
reuse, and ClickHouse 26.11.1.2919 through all six orders with four
passes, eight blocks per pass, two warmup triples and six timed triples
per block. Crystal ran with Boehm. ClickHouse used `checksum_on_read=1`.
The part's 13 files matched before and after timing. Each sample
returned 2,048 rows and 482,839 exact RowBinary bytes from 8,192 rows
in four marks. The server logs confirmed 12 compressed blocks and
1,262,054 uncompressed bytes per logged query. The exact-four summary
uses matching triples selected by the server's per-thread read logs.

| Readers | Samples per engine | Baseline p50 / p95, ms | Single-owner reuse p50 / p95, ms | ClickHouse p50 / p95, ms | Reuse / ClickHouse p50 / p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 | 192 | 8.709 / 16.343 | 8.372 / 15.580 | 7.286 / 10.576 | 1.15 / 1.47 |
| 4 requested | 192 | 8.343 / 10.998 | 7.914 / 10.041 | 6.885 / 8.091 | 1.15 / 1.24 |
| 4 physical | 189 | 8.350 / 10.998 | 7.914 / 10.041 | 6.883 / 7.781 | 1.15 / 1.29 |

The pooled Crystal p50 fell by 3.9% and 5.1% at one and four requested
workers. It fell in all eight passes. The pooled p95 fell by 4.7% and
8.7%, with a lower p95 in four of the eight individual passes. The
Crystal read interval allocated 9.36 → 8.99 MiB at p50 with one worker
and 9.36 → 9.00 MiB with four. Median read collections fell from two
to one at both worker counts. The server clock includes the SQL
pipeline through buffered RowBinary. Crystal's clock includes plan
preparation, the scan, source rechecks, and RowBinary serialization.

At both worker counts the candidate rejected post-admission mutations
of the key frame and a required JSON frame. The Data-only mutation
produced exact RowBinary and source offsets in lazy mode and failed
checksum validation in strict mode. Strict mode rejected a valid-checksum
Copy/Data mismatch. Positive strict masked controls passed with exact
RowBinary and offsets.

With `CRYSTAL_CLICK_COLUMNAR_JSON_FIXTURE_ROOT` pointing to the fixture
directory containing `fixture` and `overflow-fixture`,
`crystal spec --release -Dpreview_mt -Dexecution_context spec/compact_shared_advanced_json_columnar_spec.cr`
passed 33 examples. These include the synthetic callback-order check and
the native regular and overflow read checks.

| Evidence | SHA-256 |
| --- | --- |
| Initial phase breakdown | `136c5d03c2a3c532961fe2aeeb7639b6cb46bf255944eadd61cabd401adecba4` |
| Paired phase diagnostic | `0150feb568c7fd51bf8858fc8daccf268520a1f08b2f3624fada4ab7a30c7dd3` |
| Retained-process phase diagnostic | `d93377ffcbd7c3d42cd2b17f6cddde0c5028d8585a20748e55cea232d6856f85` |
| Stock timing report | `19afd4546a4d53b640997fd0fa5f1854af86eea97a764d810ea0c8c55467d78e` |
| Stock Crystal probe | `65a3e3351e3afa8c31f619958517b6ef56a16e9073bbaebc0ae3271990b6d650` |
| Single-owner reuse probe | `98ca2e9ff8cc8b7370ff489de39633ae9036975b6158d37977a829a986df685b` |
| Key and strict Copy/Data controls | `c3ca8b3301c3d7c076c0ba0555f33f90b8dd1a98fca670db46f4d40724783827` |
| JSON and Data-only frame controls | `84e5c586af3acde70546246c9bce6323aa88a3f23c0134a95fa4fa69225402cb` |

### SharedData Copy ownership and Boehm pauses

The `a63e641` baseline materialized each authenticated inline Copy role in a
detached buffer, then copied each checked chunk extent into its final owner.
The reader now lets a sole chunk retain a detached allocation when its extent
covers the entire nonempty role. Partial extents and multi-chunk layouts keep
independent chunk buffers. Extent validation and decode budget charges still
cover the same logical work.

Each of the four marks in the pinned overflow part has one chunk. Its three
Copy roles occupy 16,384 bytes for sizes, 6,144 for indexes, and 79,872 for
values. Retaining the three buffers removes 409,600 bytes of copying per scan.
The chunk owner's `Slice` keeps each detached GC allocation live after the
local lane reader goes away.

Boehm 8.2.12 collection callbacks recorded collector events and thread IDs
in a preallocated native buffer. A separate instrumented Release build
recorded the Copy layout, role materialization, extent scan, chunk snapshot,
and per-worker Copy decode intervals. The pause window uses
`GC_EVENT_PRE_STOP_WORLD` through `GC_EVENT_POST_START_WORLD`. Scans ran the
masked `id % 4 = 0` path with normal collections enabled and verified the
ordered RowBinary output and physical row offsets.

In the baseline trace, with 48 timed scans per worker count, zero one-worker
scans overlapped a pause in Copy layout preparation. At four workers, 22 scans
overlapped. Across those 22 scans the median pause overlap summed across
marks was 0.805 ms. Copy layout p50 was 1.122 ms with overlap and 0.130 ms
without overlap. The preparation thread completed 24 collections inside
role materialization and 11 inside chunk snapshots. The later worker Copy
decode spans overlapped a pause in one of the 48 four-worker scans.

The paired diagnostic re-ran the baseline and the updated reader, with
48 timed scans per build and worker count. The table sums each phase across
the four marks before computing percentiles. The snapshot interval includes
construction of the chunk owner.

| Workers | Copy layout p50 / p95, ms before → after | Chunk snapshots p50 / p95, ms before → after | Collections inside role materialization | Collections inside chunk snapshots |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 0.134 / 0.179 → 0.116 / 0.154 | 0.0164 / 0.0307 → 0.0006 / 0.0008 | 0 → 1 | 0 → 0 |
| 4 | 0.155 / 1.312 → 0.327 / 0.971 | 0.0191 / 0.6736 → 0.0006 / 0.0010 | 13 → 24 | 14 → 0 |

Four-worker Copy layout pauses overlapped 19 of 48 scans before the change
and 24 after. All 24 candidate overlaps occurred during role materialization.
The initial snapshot keeps the prepared chunks independent of mutable callback
buffers. Across the whole four-worker read interval, the instrumented runs
recorded 93 → 127 collections. The eliminated snapshot allocations reduced
Copy layout p95 in the trace while collections continued elsewhere.

The stock builds used Crystal 1.22.3 in Release with `-Dpreview_mt`,
`-Dexecution_context`, and Boehm 8.2.12 on an Apple M2 Max. ClickHouse
26.11.1.2919 used the same [SQL and output timing boundaries](#filtered-rowbinary-comparison-with-clickhouse-server)
with `checksum_on_read=1` and query, query-condition, uncompressed, and
deserialization-prefix caches disabled. All three arms used byte-identical
copies of the 13 part files and selected marks 0–3. Each scan checked the
2,048 ordered rows and 482,839 bytes of RowBinary. Each Crystal scan also
checked the original row offsets. Query and thread logs confirmed 8,192
source rows, four marks, 12 compressed blocks and 1,262,054 uncompressed
bytes per server query.

Each campaign ran four passes of eight blocks with two warmup triples and
six timed triples per block. Within a triple the three arms ran sequentially,
and each block used all six timing orders. Both Crystal readers started
fresh for each block and retained their workers and arenas across its eight
scans, within the default consumptive transport budget. The table uses the
median and nearest-rank p95. The rows for four physical readers use matching
triples where the server's thread log showed four positive readers, one mark
each.

| Campaign | Readers | Timed triples | Baseline p50 / p95, ms | Full-lane reuse p50 / p95, ms | ClickHouse p50 / p95, ms | Reuse / ClickHouse p50 / p95 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| First | 1 | 192 | 10.051 / 18.224 | 10.432 / 19.349 | 8.702 / 14.046 | 1.20 / 1.38 |
| First | 4 requested | 192 | 9.535 / 18.235 | 9.430 / 18.672 | 8.510 / 11.231 | 1.11 / 1.66 |
| First | 4 physical | 158 | 9.377 / 18.202 | 9.096 / 17.222 | 8.320 / 11.068 | 1.09 / 1.56 |
| Repeat | 1 | 192 | 8.854 / 12.123 | 9.096 / 12.480 | 7.777 / 9.468 | 1.17 / 1.32 |
| Repeat | 4 requested | 192 | 8.576 / 16.009 | 8.456 / 15.162 | 7.767 / 11.274 | 1.09 / 1.34 |
| Repeat | 4 physical | 174 | 8.488 / 13.281 | 8.340 / 15.832 | 7.714 / 10.728 | 1.08 / 1.48 |

Median Boehm allocations in the stock read interval fell by about 400 KiB
at both worker counts in both campaigns. Allocation sampling ends before
RowBinary serialization. Four physical readers gained 3.0% and 1.7% at p50.
Their p95 fell 5.4% in the first campaign and rose 19.2% in the repeat.
The one-worker p50 rose 3.8% and 2.7%, and p95 rose 6.2% and 3.0%.
The one-minute host load ranged from 19.70 to 21.77 in the first campaign
and 18.92 to 21.06 in the repeat.

The grouped [Release checks](#filter-first-advanced-root-json-scan)
passed 143 examples with both native fixture roots enabled. At one and
four workers, the candidate rejected post-admission mutations in the key
and required JSON frames. A mutation in the omitted Data-only frame left
lazy RowBinary and source offsets exact and failed checksum validation in
strict mode. Strict mode also rejected a valid-checksum Copy/Data mismatch
before delivery. The positive strict controls matched RowBinary and offsets.

| Evidence | SHA-256 |
| --- | --- |
| Baseline-only diagnostic samples | `894e364581bcc40f3322235a849b8b6ccc72a40ee50c7eb5e703ab8e2a91b2d7` |
| Paired diagnostic samples | `7649ad16726e13fa09a1a470aced453b85337e7442496c827560e2bff6e0e943` |
| Paired four-worker baseline events | `4ba9104445a1e8d8935493dbb0f41e109b4aae6c04cd958713350fc5dcd647ad` |
| Paired four-worker reuse events | `e5d42ad502b231c2cd9321fd0ac2c6fefc3fa39ae654a748b15011fbf6c521d6` |
| First stock campaign and server log witnesses | `be8d2efb435bc921ac4b11fca45ec02cf1c36486ba5779ae4a6ad7c3e35aab26` |
| Repeat stock campaign and server log witnesses | `d42ddd3bbe4eb5b4391cec1c7c9442900d16006778ed792ea3ac3f3be6357ad9` |
| Checksum, Copy/Data, and strict RowBinary controls | `72be4ee2467182b80bdb994fcacce7746f9fc583e6235944925a225d7f601286` |

### SharedData Copy materialization slab

Filtered Compact JSON scans lease one process-wide Copy workspace. Its lazy
512 KiB slab provides disjoint slices for the first detached snapshots of the
`sizes`, `indexes`, and `values` roles. Each role still copies the authenticated
callback bytes. The existing full-lane path keeps the slice through decode and
callback consumption. The scan returns the workspace after delivery ends and
parallel workers have stopped. Overlapping scans and lanes beyond the
remaining slab capacity use private detached buffers. The cache has a
separate fixed bound and the reader still charges logical bytes to the
existing decode and materialization limits.

The retained-worker probe uses the workspace when built with
`-Dcompact_json_scan_copy_workspace`. Build the same probe source against
`0fd101d` without that flag for the baseline. Both arms time the filter and
preparation, decode, per-batch source checks, and ordered RowBinary output.
The candidate also times workspace acquisition. Exact oracle comparison,
source-offset verification, and lease return follow the timing boundary.
The ClickHouse server interval uses `X-ClickHouse-Summary.elapsed_ns` and
includes SQL execution and RowBinary formatting. Both clocks exclude client
startup and HTTP transfer.

The two campaigns used Crystal 1.22.3 Release with `-Dpreview_mt` and
`-Dexecution_context`, Boehm 8.2.12, and ClickHouse 26.11.1.2919 on the same
M2 Max. Each used byte-identical copies of all 13 files in overflow part
`0_1_1_0`. The masked route scanned marks 0–3 with `id % 4 = 0` and
returned 2,048 ordered rows and 482,839 RowBinary bytes. The server used
the [same SQL, checksum and cache settings](#filtered-rowbinary-comparison-with-clickhouse-server).
Its query logs reported 8,192 source rows, four marks, 12 compressed blocks,
and 1,262,054 decompressed bytes for every query. The output and original
Crystal row offsets matched the pinned oracles on every sample.

Each campaign used four passes of eight blocks per worker count. Both
Crystal processes retained their workers and arenas across two warmups and
six timed scans per block. The three arms ran sequentially in all six
orders within each block. The table uses medians and nearest-rank p95.
Four-reader rows use matched triples whose server thread logs showed four
positive readers with one mark each. In the repeat every requested
four-reader query used four readers.

| Campaign | Readers | Timed triples | Baseline p50 / p95, ms | Slab p50 / p95, ms | ClickHouse p50 / p95, ms | Slab / ClickHouse p50 / p95 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| First | 1 | 192 | 8.468 / 9.702 | 8.395 / 9.644 | 7.414 / 8.316 | 1.13 / 1.16 |
| First | 4 requested | 192 | 8.084 / 9.518 | 8.222 / 10.470 | 6.995 / 8.138 | 1.18 / 1.29 |
| First | 4 physical | 184 | 8.078 / 9.466 | 8.236 / 10.470 | 6.980 / 7.945 | 1.18 / 1.32 |
| Repeat | 1 | 192 | 8.652 / 12.657 | 8.778 / 13.299 | 7.451 / 11.006 | 1.18 / 1.21 |
| Repeat | 4 physical | 192 | 8.197 / 10.089 | 8.497 / 10.101 | 7.003 / 8.549 | 1.21 / 1.18 |

Allocations and collections below cover the read interval before RowBinary
serialization. The median allocation reduction was 399–403 KiB per warm
scan (4.5–4.6%). The process also retains up to 512 KiB for the slab.

| Campaign | Physical readers | Median allocated bytes before → after | Total Boehm collections before → after |
| --- | ---: | ---: | ---: |
| First | 1 | 9,018,296 → 8,605,992 | 253 → 186 |
| First | 4 | 9,024,456 → 8,615,400 | 273 → 343 |
| Repeat | 1 | 9,017,856 → 8,606,976 | 257 → 213 |
| Repeat | 4 | 9,024,272 → 8,614,160 | 270 → 388 |

At four physical readers, p50 rose by 2.0% and 3.7%. The p95 rose by
10.6% in the first campaign and by 0.1% in the repeat. At one reader, p50
changed by −0.9% and +1.5%, and p95 changed by −0.6% and +5.1%. The higher
four-reader collection counts were observed alongside the allocation
reduction in both campaigns. The host's one-minute load average ranged
from 16.62 to 17.29 in the first and 23.28 to 26.32 in the repeat.

Within the Crystal read interval at four readers, p50/p95 moved from
6.459/7.939 to 6.637/8.912 ms, then from 6.581/8.125 to 6.820/8.360 ms.
RowBinary serialization p50 moved from 1.452 to 1.439 ms and from 1.457 to
1.434 ms in those cohorts.

The grouped [Release checks](#filter-first-advanced-root-json-scan)
passed 145 examples with both native fixture roots enabled. They cover
reuse across worker counts, nested and aborted scans, Copy snapshot
ownership, and the fallback when a role exceeds the remaining slab space.

At one and four workers the candidate rejected post-admission checksum
mutations in the key frame and a required JSON frame. A checksum mutation
in the Data-only frame preserved exact lazy RowBinary and row offsets and
failed the strict scan. Positive strict scans produced the same RowBinary,
and a valid-checksum Copy/Data mismatch failed before delivery. All 12
controls used the timed candidate binary.

| Evidence | SHA-256 |
| --- | --- |
| Baseline Crystal probe | `857e13ce8e00c749712f96ba332cee54d0206586100cef51702cc39811d9f30d` |
| Slab Crystal probe | `0f2f3e8650ae978e9aa61e8dc9cd2c053ee9a17721b8d1e769d8f5dc6b763495` |
| ClickHouse binary | `f997931c73eba6b8af5e2215b0d58655f0c990efe6da551ed359bf3599ea6514` |
| First campaign samples joined with reader witnesses | `d46f96f969b7906d4dad56134bf8a8554accacb15ab9227d4d07b1b6c2c95f69` |
| Repeat campaign samples joined with reader witnesses | `a4cd9484a9d69c53153d0fa61b82fd85fb4026157d3735e92ce302cdf4de562b` |
| Checksum, Copy/Data, and strict RowBinary controls | `6e1add913862e41296425d8674b194e510f335aca0ac7b78490b38582923037d` |

#### Boehm pauses and mutex wait with the Copy slab

Both Crystal Release arms use `67dc933` and differ by
`-Dcompact_json_scan_copy_workspace`. The runs reuse the same overflow part,
filter, checksum and RowBinary settings described above, with Crystal 1.22.3,
Boehm 8.2.12, and ClickHouse Server 26.11.1.2919 on the M2 Max. The stock
timings include reading and RowBinary serialization, including the SQL
pipeline on the server.

Two initial attempts used a four-mark server read task and the logs showed
one physical reader at `max_threads=4`. The comparison below uses the
corrected runs with `merge_tree_min_read_task_size=1`. Each run had 192
timed triples per requested worker count in balanced order. The four-reader
subset retains only triples whose server thread log shows four distinct
2,048-row readers. All 768 queries read 8,192 rows from one part and four
marks, with 12 compressed blocks. All outputs matched the 2,048-row,
482,839-byte RowBinary oracle and both Crystal arms matched the original
row offsets. The 12 separate strict controls also passed, including
post-open checksum rejection and valid-checksum Copy/Data mismatch rejection.

| Run | Physical readers | Triples | Baseline p50 / p95, ms | Slab p50 / p95, ms | ClickHouse p50 / p95, ms | Slab / ClickHouse p50 / p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First | 1 | 192 | 8.568 / 10.029 | 8.490 / 9.611 | 7.337 / 8.037 | 1.16 / 1.20 |
| First | 4 | 186 | 8.332 / 11.257 | 8.380 / 10.191 | 7.050 / 8.000 | 1.19 / 1.27 |
| Repeat | 1 | 192 | 8.570 / 9.725 | 8.515 / 9.521 | 7.337 / 8.082 | 1.16 / 1.18 |
| Repeat | 4 | 187 | 8.113 / 9.704 | 8.086 / 10.033 | 6.947 / 7.552 | 1.16 / 1.33 |
| Pooled | 1 | 384 | 8.569 / 9.887 | 8.505 / 9.602 | 7.337 / 8.041 | 1.16 / 1.19 |
| Pooled | 4 | 373 | 8.209 / 10.583 | 8.259 / 10.071 | 7.011 / 7.863 | 1.18 / 1.28 |

At four readers, the slab reduced median read allocations by 401 KiB per
scan, and pooled read collections rose from 611 to 671. The difference in
end-to-end p50 changed sign (+0.049 and −0.027 ms). Median paired deltas were
+0.112 and −0.020 ms. Both corrected runs stayed within 0.6% at p50.

The callback runs restarted both probes for each of eight blocks with two
warmup and six timed pairs. The 48 timed samples per arm and worker count
had exact RowBinary and offsets and zero dropped events. Full-stop time is
the overlap of the read interval with `POST_STOP_WORLD` through
`PRE_START_WORLD`. The stop/resume envelope uses `PRE_STOP_WORLD` through
`POST_START_WORLD`. Both metrics sum overlap per scan before computing
percentiles.

| Workers | Read-clipped full stop p50 / p95, ms before → slab | Stop/resume envelope p50 / p95, ms before → slab | Read collections before → slab |
| ---: | ---: | ---: | ---: |
| 1 | 0.364 / 0.914 → 0.000 / 0.899 | 0.372 / 0.939 → 0.000 / 0.911 | 42 → 19 |
| 4 | 0.763 / 1.472 → 0.604 / 1.382 | 0.777 / 1.514 → 0.622 / 1.407 | 81 → 71 |

At four workers the callback runs had a median paired read delta of
−0.054 ms and a median paired delta of −0.130 ms after removing each
scan's full-stop time. Workspace acquisition p50/p95 was 0.4/0.6 µs.

Separate System Trace captures measured actual scheduler `Blocked` time
during `BSC_psynch_mutexwait` on the lock used by `_GC_alloc_lock`. The lock
address is the loaded `libgc` base plus `0x20158` for the pinned arm64
8.2.12 dylib. The separate Boehm marking mutex is at `0x20088`. The
reduction joins the waits by process, native worker thread, and mark interval.
It covers four scans per arm at one worker and two eight-scan blocks per
arm at four workers, in baseline/slab/slab/baseline order. Waiting in user
space is outside this measurement.

| Workers | Allocator wait summed across workers p50 / p95, ms before → slab | Allocator wait on the last mark's worker p50 / p95, ms before → slab |
| ---: | ---: | ---: |
| 1 | 0.000 / 0.000 → 0.000 / 0.002 | 0.000 / 0.000 → 0.000 / 0.002 |
| 4 | 0.316 / 3.574 → 1.807 / 3.707 | 0.040 / 1.106 → 0.490 / 1.078 |

The four-worker wait increase occurred during mark decoding in both slab
blocks. The last worker's median allocator wait was 0.428–0.515 ms across
the slab blocks and 0.012–0.118 ms across the baseline blocks. The sum
across workers is thread time. In the same traces the last worker's median
runnable or preempted time across the read fell from 0.826 to 0.423 ms, and
traced read p50 fell from 7.037 to 6.872 ms. Aligning the Boehm callbacks
with the System Trace read signposts gives a full-stop p50 of 0.411 → 0.772 ms,
in the opposite direction from the separate callback campaign. The earlier
untraced p50 increase remains unattributed.

| Evidence | SHA-256 |
| --- | --- |
| Stock builds, fixture, controls, and reader-log index | `385274dca490f3ad918be4336c9c53e8097b1d424063dba3fa329030f1a653b1` |
| Corrected triples joined with reader logs | `573b916cddaa4cdd00efe15d2353cf1fb5ceda9af42ba4d15a60ab355b9e5f39` |
| Callback events and reduction index | `f39e83251196ef0e4c5cbddfed6f0ec110ff42b4e813669b998c21606774ffbc` |
| System Trace exports and reducer index | `126ba6538bb190359afd955a3930982daf9887898fc15690c70d0f2c2b639eaa` |

### Compact JSON mixed Dynamic scalar lanes

For a complete Compact JSON mark with ordinary `String` and `Int64` arms
and an empty SharedVariant lane, the columnar decoder borrows read-only
String spans from the prepared input and stores signed integers inline.
It consumes both physical lanes through the bulk codec and checks all
source ranks before emitting cells in row order. The workspace budget
covers both temporary slices. Public value access and detached snapshots
materialize owned values. The generic decoder handles the other Dynamic
layouts, including populated SharedVariant lanes and bound JSON children.

Both Release probes use `-Dpreview_mt`, `-Dexecution_context`, and
`-Dcompact_json_scan_copy_workspace` with Boehm 8.2.12. The baseline is
`427f6d6`. The masked scan evaluates `id % 4 = 0` on the four marks of
the pinned Compact overflow part. Crystal times preparation, reading,
delivery checks and buffered RowBinary serialization. The ClickHouse
26.11.1.2919 clock covers SQL execution and buffered RowBinary output.
The server uses `checksum_on_read=1` and
`merge_tree_min_read_task_size=1`. [SQL and cache settings](#filtered-rowbinary-comparison-with-clickhouse-server)

The comparison requires four selected marks and twelve compressed blocks in
`system.query_log`, plus one physical reader of 8,192 rows or four readers of
2,048 rows each in `system.query_thread_log`. Every timed arm is checked against
the same 2,048-row, 482,839-byte RowBinary oracle. Both Crystal arms also
check the original source-row offsets of all four batches.

The Crystal probes use the `spread` predicate and `scan masked` command.
Each timing block restarts both probes, runs two warmup triples, and measures
six triples. The order cycles through the six permutations of the three
arms. A triple enters the matched cohort when its ClickHouse reader count
and part counters pass the checks above. The p50 is the median and the p95
uses nearest rank.

| Campaign | Physical readers | Matched triples | Crystal before p50 / p95, ms | Crystal after p50 / p95, ms | ClickHouse p50 / p95, ms | Crystal after / ClickHouse p50 / p95 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| First | 1 | 192 | 11.482 / 23.961 | 10.297 / 27.254 | 9.444 / 25.149 | 1.09 / 1.08 |
| First | 4 | 176 | 8.767 / 16.370 | 7.088 / 10.433 | 7.449 / 11.209 | 0.95 / 0.93 |
| Repeat | 1 | 192 | 8.393 / 9.516 | 7.856 / 9.044 | 7.378 / 7.848 | 1.06 / 1.15 |
| Repeat | 4 | 188 | 8.417 / 10.864 | 6.647 / 8.232 | 7.037 / 7.814 | 0.94 / 1.05 |
| Pooled | 1 | 384 | 9.038 / 20.193 | 8.399 / 19.902 | 7.686 / 17.807 | 1.09 / 1.12 |
| Pooled | 4 | 364 | 8.545 / 12.860 | 6.854 / 9.708 | 7.219 / 9.157 | 0.95 / 1.06 |

The one-minute host load at timing block boundaries ranged from 30.0 to
50.0. At four readers the candidate median was below ClickHouse in both
campaigns. The p95 difference against ClickHouse changed sign. Candidate
latency was below the baseline in 345 of 364 matched four-reader triples.
At one reader the change in p95 against the baseline also changed sign.

| Readers | Boehm read allocation p50 before → after, MiB | Pooled read collections before → after |
| ---: | ---: | ---: |
| 1 | 8.209 → 6.803 | 409 → 324 |
| 4 | 8.217 → 6.806 | 712 → 355 |

At both worker counts the timed candidate binary rejected post-admission
checksum mutations in the key and a required JSON frame. The same mutation
in the Data-only frame preserved exact lazy results and failed the strict
scan. Positive strict scans matched RowBinary and original row offsets. A
valid-checksum Copy/Data mismatch failed before delivery. The columnar specs
also check that a truncated Int64 lane fails before emitting any selected
Strings, even when the mask drops every Int64. They cover signed extremes,
source rank validation, and detached snapshots of borrowed String cells.
The source part's file hashes stayed unchanged, and ClickHouse `CHECK TABLE`
validated the part after the repeat. The focused Release suite passed all
36 examples with the slab flag. The documented 14-file Release suite passed
147 examples with the default workspace behavior.

#### Allocation profile inside mark decoding

Separate instrumented builds count calls through Crystal's Boehm `malloc`,
`malloc_atomic`, and `realloc` wrappers during worker mark decoding. The
lazy masked route and a separate strict mark-only control recorded all four
marks, with zero overflow or dropped records. One cold and three warmed
scans per build and worker count matched RowBinary and original row offsets.
These calls and requested bytes cover worker mark scopes.

| Warmed scan scope | Calls before | Calls after | Requested bytes before | Requested bytes after |
| --- | ---: | ---: | ---: | ---: |
| All four marks, lazy masked | 19,926 | 3,546 | 3,295,372 | 1,963,896 |
| All four marks, strict mark-only | 25,854 | 9,474 | 4,065,976 | 2,734,500 |
| Mixed Dynamic path | 16,964 | 584 | 1,729,884 | 398,408 |
| SharedData, lazy masked | 212 | 212 | 7,900 | 7,900 |

Both worker counts produced the same totals. Before the change, the String
arm made 8,448 calls and the Int64 arm made 8,304. The mixed path removed
16,380 calls per scan while continuing to validate the rejected Int64 rows.
That accounts for an 82.2% drop in allocation calls inside warmed lazy mark
decoding.

#### Boehm pauses and allocator blocking

The trace builds ran the same lazy scan with Boehm callbacks and signposts.
For each worker count, four captures ran in baseline, candidate, candidate,
baseline order. Each attached process discarded two warmups and recorded
eight scans, yielding 16 measured scans per arm and worker count. Every
scan matched RowBinary and the source offsets. No callback records were lost.

Full-stop time sums the overlap of the read scope with the interval from
`POST_STOP_WORLD` to `PRE_START_WORLD`. The reducer pairs the main fiber's
read markers by scan ID because it can resume on another thread.

| Workers | Read-clipped full stop before p50 / p95, ms | After p50 / p95, ms | Read collections before → after |
| ---: | ---: | ---: | ---: |
| 1 | 0.197 / 2.346 | 0.313 / 0.802 | 14 → 15 |
| 4 | 0.724 / 1.800 | 0.345 / 0.855 | 24 → 11 |

Allocator wait uses scheduler `Blocked` intervals that overlap
`BSC_psynch_mutexwait` on the pinned Boehm `_GC_alloc_lock` address, clipped
to decode marks on the same native thread. The allocator mutex is at the
loaded arm64 libgc base plus `0x20158`. The marking mutex uses `0x20088`.
Scheduler states covered all measured mark intervals with zero gaps or
overlaps. The first wait metric sums thread time across workers. The second
keeps the mark that finished last in each scan.

| Workers | Allocator wait summed across workers p50 / p95, ms before → after | Allocator wait in the last mark p50 / p95, ms before → after |
| ---: | ---: | ---: |
| 1 | 0.000 / 0.000 → 0.000 / 0.000 | 0.000 / 0.000 → 0.000 / 0.000 |
| 4 | 1.230 / 3.426 → 0.028 / 0.815 | 0.259 / 1.016 → 0.007 / 0.787 |

At four workers the baseline block medians were 0.363 and 1.991 ms. The
candidate block medians were 0.081 and 0.008 ms. These waits and the GC
pauses are measured under tracing and can overlap. The p95 is the maximum
of the 16 samples in each pooled trace arm.

The [GC and scheduling reproduction commands](#reproduce-the-gc-and-scheduling-measurements)
apply to both source trees with `-Dcompact_json_scan_copy_workspace` added.
Send only `scan masked` to collect the lazy comparison. The candidate probe
predates local variable, comment, and diagnostic message edits.
Manifest hashes use SHA-256 output over the listed raw files in basename
order, with the file contents hashed separately on each line.

| Evidence | SHA-256 |
| --- | --- |
| Baseline Release probe | `badfeaac0cfd99fdefd9affad5cddb257ccd65c05b7aae01d6ad24dcff7ed5e3` |
| Candidate Release probe | `418b80c64172e483e3dfbc64ab6caafa0d2f14499dbb09289dd58e7e5bcc25ba` |
| First stock campaign report | `245160bf059a9bde72d2fbfb6ad5671b7d78638cc5f067d0acaf145193413535` |
| Repeat stock campaign report | `ab8b0e215587c63c0515aa662b04a8c3037091e25598092c84446738eef743ba` |
| Checksum and Copy/Data controls | `836395e7961229a2e3dd4bb9a07201849444a09302cbefdcc056614fdc1303f4` |
| Four masked allocator-event logs manifest | `0fce110605f00d09fea60c44927858e1a9ec3c485168ba516b55241ea5e31984` |
| Eight Boehm callback logs manifest | `1bd25da7badd24b1b09f8bbb8e170538df5dbf043c0bb2d7bee3c5a1e731e61d` |
| Eight System Trace selected-table exports manifest | `f23e07b96712dd7c03be45bbfe213d18f936eb8772b6dcc6cf234550b3498c64` |

### Bulk role rosters and Dynamic ranks in Compact JSON mark decoding

The allocation profile of `a95355d` found 48 calls to the generic bulk
decoder per warmed scan. The decoder materialized both the complete role
list and the ordinary role list for each call. Frame-pointer stacks
attributed 84 `String.new` calls to each list, and the decoder also built
empty LowCardinality site, shape, and result collections in this workload.

The ordinary list omits the dictionary and index roles for LowCardinality
sites. When the two planned role counts match, the decoder uses the complete
list for grid validation and ordinary traversal and skips building the empty
LowCardinality plan. When LowCardinality is present, its occurrence schedule
still validates the shape roles and charges their bytes before ordinary
decoding. The role count, mark grid, and cursor checks apply on both paths.

The roster-only profile also found sixteen 32 KiB Dynamic rank buffers and
sixteen same-size copies in the schedule constructor. The discriminator
decoder hands its freshly filled rank array to the schedule after checking
the tag domain and operation budget. The ordinary constructor and public
getters still detach mutable arrays. The schedule also copies the running
arm offsets, which the decoder updates after publishing each mark.

This run uses the same overflow part, four marks, and `spread` predicate
(`id % 4 = 0`) as the mixed Dynamic comparison. The Release probes use
Crystal 1.22.3, LLVM 23.1.5, and Boehm 8.2.12 on the M2 Max, with
`-Dpreview_mt`, `-Dexecution_context`, and `-Dcompact_json_scan_copy_workspace`.
Every timed arm and warmup returns the same ordered 2,048 rows and 482,839
RowBinary bytes. Both Crystal arms also verify the source-row offsets.

Each block restarts both Crystal probes, runs two warmup triples, and times
six triples in the six possible orders of the two probes and ClickHouse
26.11.1.2919. One pass consists of eight blocks for each worker count.
The ClickHouse receipts require one part, four selected marks, twelve
compressed blocks, and `CompressedReadBufferBytes=1262054`. The reader
thread receipts must match either one reader processing 8,192 rows or four
readers processing 2,048 each. The two Crystal samples in a triple share
the server sample's inclusion criterion.

Crystal measures the scan, delivery checks, and buffered serialization.
The ClickHouse interval includes SQL execution and buffered RowBinary
output with `checksum_on_read=1`. The measurements use the
[filtered RowBinary settings](#filtered-rowbinary-comparison-with-clickhouse-server).

#### Roster reuse in isolation

The first two timing campaigns compare the roster change by itself. Each
campaign attempts 192 triples per worker count. The repeat alternates which
worker count goes first on each pass. The median uses all matched triples
and the p95 uses nearest rank.

| Campaign | Readers | Matched triples | Crystal before p50 / p95, ms | With roster reuse p50 / p95, ms | ClickHouse p50 / p95, ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| First | 1 | 192 | 7.451 / 8.345 | 7.525 / 8.283 | 7.051 / 7.894 |
| First | 4 | 187 | 6.260 / 8.505 | 6.294 / 10.714 | 6.677 / 7.527 |
| Repeat | 1 | 192 | 7.545 / 8.812 | 7.526 / 8.688 | 7.107 / 7.769 |
| Repeat | 4 | 189 | 6.153 / 6.722 | 6.171 / 7.186 | 6.574 / 7.119 |

One-minute host load at the block boundaries ranged from 9.3 to 12.8. The
four-reader median changed by less than 1% against the Crystal baseline.
The four-reader p95 rose by 26% in the first campaign and 6.9% in the
repeat. The first campaign's slowest candidate scans included both read
and serialization outliers, including slow reads with zero collections.

#### Roster reuse and owned ranks

Both final campaigns alternate worker counts by pass and attempt 192 triples
at each worker count. One-minute host load at the block boundaries ranged
from 18.3 to 21.1. The four-reader campaigns excluded nine and ten triples,
respectively, where the ClickHouse reader assignment differed from the
requested layout. All outputs, including those triples, matched RowBinary.

| Campaign | Readers | Matched triples | Crystal before p50 / p95, ms | Crystal after p50 / p95, ms | ClickHouse p50 / p95, ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| First | 1 | 192 | 8.194 / 10.452 | 8.235 / 14.782 | 7.821 / 9.567 |
| First | 4 | 183 | 7.095 / 12.419 | 7.124 / 10.318 | 7.548 / 9.299 |
| Repeat | 1 | 192 | 7.847 / 10.911 | 7.933 / 10.411 | 7.376 / 9.870 |
| Repeat | 4 | 182 | 6.717 / 10.746 | 6.631 / 12.357 | 7.172 / 11.171 |
| Pooled | 1 | 384 | 7.988 / 10.756 | 8.067 / 11.198 | 7.581 / 9.732 |
| Pooled | 4 | 365 | 6.933 / 11.793 | 6.818 / 10.598 | 7.351 / 9.949 |

The pooled candidate-to-ClickHouse p50 and p95 ratios are 1.064 and 1.151
at one reader, and 0.927 and 1.065 at four readers. The Crystal median
changes by +1.0% and -1.7% against its baseline. The separate campaigns
disagree on the direction of the p95 change against baseline at both
worker counts. These timings describe the four-mark workload under the
recorded host load.

The median allocated bytes during the uninstrumented read scope fall from
6.804 to 6.289 MiB at one worker and from 6.809 to 6.294 MiB at four.
Across the pooled matched scans, the corresponding read collection totals
are 264 to 328 and 330 to 264. These counters cover the read stage and
measure collection frequency.

#### Allocator calls in the four marks

The instrumented probes count Crystal's Boehm `malloc`, `malloc_atomic`,
and `realloc` calls inside the worker mark decode scopes. Each build and
worker count ran one cold and three warmed scans with zero dropped events.
RowBinary and source offsets matched on every scan. The counts and bytes
were identical at one and four workers.

| Scan | Baseline calls / bytes | Roster reuse calls / bytes | Roster reuse and owned ranks calls / bytes |
| --- | ---: | ---: | ---: |
| Cold | 4,234 / 3,491,136 | 3,850 / 3,480,264 | 3,818 / 2,955,592 |
| Warmed | 3,546 / 1,963,888 | 3,162 / 1,953,016 | 3,130 / 1,428,344 |

Roster reuse saves 384 calls and 10,872 requested bytes per scan. The
rank handoff saves another 32 calls and 524,672 bytes. This includes
sixteen atomic requests of 32 KiB each and their sixteen array headers.
Together the changes save 416 calls (11.7%) and 535,544 bytes (27.3%)
in each warmed decode. The separate uninstrumented read allocation
counters also cover scan preparation and delivery.

The candidate passed strict RowBinary and source-offset verification at
both worker counts. The control scans rejected post-admission checksum
mutations in the key and a required JSON frame. A mutation in a Data-only
frame preserved exact lazy output and failed the strict scan. A separate
valid-checksum Copy/Data disagreement failed before any callbacks.
ClickHouse `CHECK TABLE` accepted the Compact part after the final campaign.

The combined Release suite passed 108 examples covering Compact JSON
components, Dynamic bulk decoding and discriminators, aggregate codec
budgets, selected-window offsets, and detached schedule accessors. A
separate 109-example Release run verified the roster change with the
LowCardinality suites before the rank handoff was added.

Build the stock probes from `a95355d` and this revision using the
[Release commands](#reproduce-the-gc-and-scheduling-measurements) with
`-Dcompact_json_scan_copy_workspace` added. Use `spread` and send `scan masked`
to each Crystal probe. Run the strict and mutation checks separately.

| Evidence | SHA-256 |
| --- | --- |
| Compact `data.bin` | `d99ddd6d2144615388982b267b20f14e4f56e4689f26faea922c2ab3fb5c82d5` |
| Compact `data.mrk4` | `b5c2c2f6072c7c8c727cc1e73f191a55c16e5cdf0b2a6e4acaf4f1edf07ca27b` |
| Filtered RowBinary | `527ac21142b66b1a4c51095218c19eab1061fdc365e978f79f9354386aa74dbb` |
| Baseline Release probe | `285603899940ff7c0d7ca73484a9a88df006efa3315955bfb8bfd21d8aa0b7e1` |
| Final Release probe | `2bb48690b14f2f106d07d80a3b69c036b58ff9ea3d3aefb2b6aa92e08f11e795` |
| Roster-reuse campaign reports | `5d1c24b1ca5b9baa4b0170703067b74003d02ff9545a72ac9e49ab86306cea06`, `121af4218d4c6bf823fcce7361bfd8d5b9541f4b17faa0e8857d5baf62cb94e7` |
| Final campaign reports | `e1c389a1ebbd7cf44995129fc768308ba01fe53c816eaa1d62492c6f48880443`, `adf572f42003fcf0b21476aa61feb37e906268cf32985ee6418d66bf324b62c9` |
| Final checksum and Copy/Data controls | `bbda17c315c3db35f80aebd5ec143da726c3ca92942545d16c681e47153f8796` |
| Final allocator events, one and four workers | `5d809cfc0e6b26ce77c437418ea99597f8465f13b7812a241da77f32ef7c3468`, `4aa6f1e599906732c25c04bfad8bf311eacc7fe78c047bff270d15c14e2d1a1c` |
| Native `CHECK TABLE` result | `a50f02b90931c1ba69b17cf455d4070ab589a4ec7b1dc6a6fec77882c24157fc` |

### Previous shared-plan diagnostics

Every selection prepared one complete plan and read the shared physical
window once. Each window inflated 471,803 bytes across eight LZ4 frames.
With all four marks selected, the previous route prepared five times and
inflated 2,096,871 bytes across 24 decompression calls. The shared route
issued one source recheck during preparation and one before delivering
each selected mark batch. A recheck reads fresh source bytes and checks
their checksums without inflating them.

| Selected marks | Complete preparations | Transport checksum / LZ4 calls | Source rechecks / frames rechecked | Recheck time p50, ms |
| ---: | ---: | ---: | ---: | ---: |
| 0 | 1 | 8 / 8 | 1 / 8 | 0.198 |
| 1 | 1 | 8 / 8 | 2 / 16 | 0.551 |
| 4 | 1 | 8 / 8 | 5 / 40 | 1.049 |

The figures use seven instrumented scans per selection after warmup. On
the full selection, the median read was 21.869 ms and preparation was
2.689 ms. The same full-selection diagnostics recorded 0.021 ms in transport
checksums and 0.131 ms in LZ4. These are nested stages and should be read
with the separate uninstrumented timings.

### Previous repeated-preparation diagnostics

| Marks | Full preparations before → after | Checksum calls and LZ4 calls before → after | Distinct frames after | Inflated bytes before → after | Prepare median after, ms |
| --- | ---: | ---: | ---: | ---: | ---: |
| 0 | 2 → 1 | 16 → 4 | 4 | 1,625,068 → 406,267 | 2.374 |
| 1 | 3 → 2 | 25 → 9 | 5 | 2,453,986 → 828,918 | 4.936 |
| 4 | 6 → 5 | 52 → 24 | 8 | 4,940,740 → 2,096,871 | 11.604 |

The baseline is `bbab15a`. The changes reuse authenticated source bytes
within one preparation and skip a duplicate facade preflight when one Compact
backend already gates the scan. A later malformed selected part still fails
before any multipart callback. In-place payload corruption and a corrupted
same-path replacement between callbacks were detected before the second
callback. Nested scans, empty candidate lists, and end windows keep their
validation and callback contracts.

Across seven diagnostic scans after warmup, the all-mark median read was
29.005 ms. CityHash took 0.081 ms and LZ4 took 0.520 ms within that read.
Preparation took 11.604 ms, including its share of checksum and decompression.
The profiled native reader ran eight checksum and eight LZ4 calls on all
marks (two per worker at four workers), two calls each on mark 0, and zero
calls on an empty schedule. The Crystal read still constructs and owns each
JSON row, and each Crystal worker independently executes the complete-grid
gate before its selected marks. Allocation deltas and collection counts
describe the runtime work in this test. Attributing wall time to GC pauses
requires a separate profile.

## Physical JSON path selection

Pass `--parts 8` to the fixture generator, then check the public reader with
its per-part `id, doc.tenant_id` SQL exports.

```sh
TMPDIR="$bench_work/tmp" CRYSTAL_CACHE_DIR="$bench_work/cache" \
  crystal run benchmarks/compact_json_pushdown_probe.cr -- "$bench_work/fixture"
```

The typed slice scan matched all 65,536 rows (786,432 RowBinary bytes,
SHA-256 `2411071a48c3076b4b6e49325b4ecc8590fa397b07eeb96dca7513fcad796986`).
The [reader contract](COMPACT_TYPED_READER_FRONTIER.md#selected-uint32-json-paths)
covers the declared UInt32 path and frame validation.

In a separate physical range check that coalesced selected spans per part,
both `id, doc` and `id, doc.tenant_id` touched 64 LZ4 frames across eight
parts. Both hashed 1,038,746 compressed bytes and inflated 3,774,424 bytes.
Copying only the two selected streams reduced delivered physical bytes from
3,774,424 to 786,432. These copy and frame counts describe the coalesced
transport experiment. The advantage on this packing comes from narrower
output and bypassing JSON row assembly.

## Columnar read of the events array

`CompactBinaryBulkColumnReader#read_array_tuple_uint64_string_mark` reads the
exact declaration `Array(Tuple(a UInt64, b String))` one mark at a time. It
uses the authenticated Compact window and existing recursive normalizer. The
result owns row offsets, UInt64 values, String offsets, and concatenated
payload bytes. Keep the result alive while consuming its read-only slices.
Both String layouts preserve arbitrary payload bytes. The decoder bounds the
flat output at 64 MiB and checks the lane grids, counts, and codec budget.

```sh
TMPDIR="$bench_work/tmp" CRYSTAL_CACHE_DIR="$bench_work/cache" \
  crystal build --release benchmarks/compact_array_tuple_scan_probe.cr \
    -o "$bench_work/array-probe"
"$bench_work/array-probe" "$bench_work/fixture/0_1_1_0" \
  "$bench_work/fixture/0_1_1_0.events.rowbinary"
```

Both routes read and retain the same four marks of `events` with one worker.
The legacy route reads `BinaryValue` objects and runs the typed batch
adapter. The flat route skips that intermediate representation. Both
serialize their retained results with a separate timer and compare every
output to the ordered ClickHouse RowBinary export. Each process alternates
routes through two warmup pairs and sixteen timed pairs. Boehm stays enabled
and a collection before each sample is outside the timed read.

| Route | Read p50 / p95, ms | Serialize p50 / p95, ms | Read allocated bytes, median |
| --- | ---: | ---: | ---: |
| Legacy typed adapter | 24.056 / 28.795 | 0.203 / 0.252 | 47,300,312 |
| Flat result | 2.777 / 3.053 | 0.184 / 0.200 | 8,521,528 |

All 96 timed outputs and 12 warmups across three processes matched the
8,192-row export. The read median improved 8.66× and read allocations
dropped 82.0%. The measurement selects only `events` and uses the v1 String
layout on the same host and compiler as the JSON comparison. The export
SHA-256 is `d1046c03718ac04c0b2f5ea8bbdc1489041079aeb7c65068d37699fda41baca1`.
The release probe SHA-256 is
`5f985ea9fbfcdd2d0766935a1c5e6db455368cf48d8de3f7caeaaf31bf957f3f`.

## Refreshed comparison with ClickHouse 26.11 and 26.12

On November 29, 2026, the public channel available in `clickhousectl` was
26.11.5.8-stable (`fad9c4f`). The 26.12 reference was the public master
build 26.12.1.932-testing (`617bfef`). Both ran as native macOS ARM64
servers. In a scratch copy of the fixture generator, admit 26.11.5.8 in
the version check. Run its `--shared-overflow` recipe with 26.11.5.8 as
the producer. This reproduced all 13 files of the original
8,192-row part byte for byte. Attach a copy of that part to 26.12 under the
same table DDL. The 26.12 server added attach metadata and kept the original
files byte-identical. A fresh INSERT on 26.12 produced different data bytes.

The JSON run used the retained-worker probe at `0cb9c59` with
`-Dpreview_mt -Dexecution_context -Dcompact_json_scan_copy_workspace` and
Boehm 8.2.12. Use the `spread` predicate and `scan masked` on the same
four positive marks as the earlier lazy comparison. Crystal measures
filter preparation, decoding, delivery authentication, and buffered
RowBinary. ClickHouse measures buffered `X-ClickHouse-Summary.elapsed_ns`
with `checksum_on_read=1`, `PREWHERE id % 4 = 0 ORDER BY id`, and the
[same filter and cache settings](#filtered-rowbinary-comparison-with-clickhouse-server).
Its timer includes SQL execution and output formatting. In both cases
the byte equality check follows the clock. The JSON path measures the
lazy selected Copy read. Strict Copy/Data verification is a separate mode.

Each worker count used eight blocks of two warmup triples and six timed
triples. The six timed orders cover all permutations of the three arms.
All 48 timed triples at each count matched the 482,839-byte RowBinary
oracle and the Crystal source-offset check. Each server read 8,192
source rows over four marks, 12 LZ4 blocks, and 1,262,054 decompressed
bytes. The positive readers processed 8,192 rows at one worker and
2,048 rows each at four. The one-minute load ranged from 2.32 to 5.18.

| Configuration | 1 worker p50 / p95, ms | 4 workers p50 / p95, ms |
| --- | ---: | ---: |
| Crystal `0cb9c59`, lazy masked JSON | 6.890 / 7.748 | 5.534 / 6.412 |
| ClickHouse 26.11.5.8, SQL and RowBinary | 5.913 / 6.247 | 5.695 / 5.926 |
| ClickHouse 26.12.1.932, SQL and RowBinary | 5.759 / 6.178 | 5.511 / 5.836 |

Crystal's p50 and p95 are 19.6% and 25.4% above 26.12 at one worker.
At four workers the gaps are 0.4% and 9.9%. Crystal allocated a median
6.29 MiB in the read interval at either worker count. Its serialization
medians were 1.595 and 1.576 ms. These medians describe each interval
separately and need not sum to the combined median.

| Evidence | SHA-256 |
| --- | --- |
| 26.11.5.8 executable | `817596971d2828dbbc16b48b9a117dfcc4ac2861d5ea3b122f1190a6b58c134a` |
| 26.12.1.932 executable | `1166025da3a7b8e1e456f58fd9d1c633abfae770bd2e057f9e72fc167066e77f` |
| Compact `data.bin` | `d99ddd6d2144615388982b267b20f14e4f56e4689f26faea922c2ab3fb5c82d5` |
| Compact `data.mrk4` | `b5c2c2f6072c7c8c727cc1e73f191a55c16e5cdf0b2a6e4acaf4f1edf07ca27b` |
| Filtered RowBinary | `527ac21142b66b1a4c51095218c19eab1061fdc365e978f79f9354386aa74dbb` |
| Crystal source offsets | `715918fd624de5ccc3a207007126aacd2ea05a1153ed6f815eaff6aebf75b617` |

### Public typed scan of `id, events`

The flat-owner implementation uses the checked flat decoder for
`Array(Tuple(a UInt64, b String))` and builds the public nested row carrier
once per mark. The baseline runs the recursive `BinaryValue` decoder and
typed adapter.
The flat control reads the same two columns with the existing direct
mark readers and writes RowBinary from their slices.

Use the same physical part and export an oracle with `SELECT id, events
FROM default.compact_json_scan_bench WHERE id >= 0 AND id < 8192 ORDER BY
id FORMAT RowBinary`. Run `TypedPartTable.open_selected_typed` with
`["id", "events"]` before each Crystal sample, then time `scan_typed`
with `batch_rows: 2048` and buffered RowBinary. Each row encodes the
UInt64 id, the array length as VarUInt, and each tuple as UInt64 followed
by the VarUInt byte length and String payload. Clear the buffer and
collect garbage before timing. Crystal 1.22.3 built both executables
with `--release --no-debug -Dpreview_mt -Dexecution_context` and Boehm
8.2.12. The buffered ClickHouse timer uses `elapsed_ns` for the export
query with `checksum_on_read=1`. The measured queries disable the query,
condition, and uncompressed caches, reading in order, and query logging.
The concurrent read thresholds are zero and the minimum read task is
one mark. Separate logged queries verify actual reader counts.

Two randomized interleaves (seeds `1701` and `3817`) used 20 warmups and
200 timed samples per lane per seed. The one-minute load was 3.09 before
and 4.65 after timing. All 3,520 warmup and timed outputs matched the
436,913-byte oracle for 8,192 rows and 19,115 tuples. Both servers passed
`CHECK TABLE` and retained the same 13 file hashes. The query log showed
four selected marks. Positive readers processed 8,192 rows with one worker
and 2,048 rows each with four. The public Crystal path uses one reader.

| Configuration | Workers | Read and RowBinary p50 / p95, ms | Median Boehm bytes |
| --- | ---: | ---: | ---: |
| Crystal `0cb9c59`, public typed | 1 | 19.844 / 21.776 | 42,454,960 |
| Crystal direct public typed | 1 | 3.124 / 3.414 | 4,392,008 |
| Crystal flat control, direct build | 1 | 2.065 / 2.335 | 2,991,672 |
| ClickHouse 26.11.5.8, SQL and RowBinary | 1 | 1.661 / 1.977 | |
| ClickHouse 26.11.5.8, SQL and RowBinary | 4 | 1.428 / 1.776 | |
| ClickHouse 26.12.1.932, SQL and RowBinary | 1 | 1.615 / 1.940 | |
| ClickHouse 26.12.1.932, SQL and RowBinary | 4 | 1.341 / 1.671 | |

The public path improved 6.35× at p50 and 6.38× at p95 across these
samples. Median allocation fell 89.7%. The one-worker Crystal p50/p95
are 1.88×/1.73× those of 26.11 and 1.93×/1.76× those of 26.12. The flat
control took 1.28×/1.20× the 26.12 times. Its direct mark access and
borrowed String slices avoid converting the flat output to the nested
carrier. The baseline-build flat control was 2.085 / 2.278 ms. Both
interleaves showed the public path's improvement.

ClickHouse keeps array offsets alongside a nested column and serializes
the selected ranges directly from that column. This is the layout to
compare with the flat control. The typed path also builds an array for
each result row and a String for each tuple.
[ClickHouse 26.12 array serialization](https://github.com/ClickHouse/ClickHouse/blob/617bfef0160a16f36d197f9e7b7d225aa7d6f802/src/DataTypes/Serializations/SerializationArray.cpp#L80-L93)

Median Crystal admission was 0.694 ms before and 1.038 ms after the
change. Summing admission and scan-plus-output for each sample gives
20.517 / 23.185 ms before and 4.152 / 4.531 ms after. These intervals
exclude the explicit interposed collection.

| Evidence | SHA-256 |
| --- | --- |
| `id, events` RowBinary | `16402f3ea8ad48f484ff06a3a48a82e6be9e0aa9b83646d79a4ca75b470ef769` |
| Baseline Crystal executable | `79d7c06cb8abeac37ca174629849eeaa39f334c7e8dea64d6b73ca1b37c6a69b` |
| Direct Crystal executable | `658079abe12d3a70f85adabb7a4a2076ad11525e044d171f98e4648ae0aede6c` |

### Cached field names in the RowBinary writer

The reusable writer caches an escaped name for each column it emits. It
checks the current path at that position before reusing the name. It
writes printable ASCII String payloads directly from slices and uses
Crystal's JSON escaping for other bytes. RowBinary output starts after
the full JSON row has been encoded and validated.

Build `benchmarks/compact_json_filter_scan_probe.cr` at `d6dc561` and
with the writer change using Crystal 1.22.3, Boehm 8.2.12, and
`--release -Dpreview_mt -Dexecution_context -Dcompact_json_scan_copy_workspace`.
Use the same overflow part, `spread` predicate, checksummed lazy masked
Copy route, and buffered server export described above. The comparison
ran two blocks at each worker count with two warmups and all 24 orders of
the four arms per block. Reverse worker-count order in the second block.
The one-minute load was 0.78 at the four block boundaries.

All 416 outputs, including warmups, matched the 482,839-byte RowBinary
oracle. Every Crystal result matched the source offsets. The two ClickHouse
builds each read four positive marks over 12 LZ4 blocks and accounted for
all 8,192 source rows. Source file hashes matched before and after, and
both servers passed `CHECK TABLE`. Both Crystal builds also matched the
1,922,070-byte full oracle with `all` in a one-worker smoke run.

The writer, columnar reader, part plan, and direct SharedData specs
passed 58 examples in release mode with execution contexts and the
Copy workspace enabled. The writer spec exercises key changes at the
same column count, all byte values, sparse cells, and fail-before-output
recovery after an invalid null map.

| Scan and RowBinary | 1 worker p50 / p95, ms | 4 workers p50 / p95, ms |
| --- | ---: | ---: |
| Crystal `d6dc561` | 7.178 / 8.081 | 5.692 / 6.537 |
| Crystal with cached names | 6.616 / 7.565 | 5.415 / 6.127 |
| ClickHouse 26.11.5.8, SQL and RowBinary | 6.536 / 6.980 | 6.221 / 6.606 |
| ClickHouse 26.12.1.932, SQL and RowBinary | 6.330 / 6.702 | 6.019 / 6.402 |

| Crystal interval | 1 worker p50 / p95, ms | 4 workers p50 / p95, ms |
| --- | ---: | ---: |
| Baseline read | 5.489 / 6.628 | 4.079 / 4.781 |
| Cached-name build read | 5.559 / 6.464 | 4.339 / 5.105 |
| Baseline serialization | 1.693 / 1.876 | 1.728 / 1.879 |
| Cached-name serialization | 1.101 / 1.237 | 1.068 / 1.190 |

Serialization p50 fell 35.0% at one worker and 38.2% at four. Combined
p50/p95 fell 7.8%/6.4% and 4.9%/6.3%, respectively. Read allocations were
about 6.29 MiB per scan for both builds. The read-only median increased
by 0.070 ms at one worker and 0.260 ms at four in this campaign.
Serialization was faster in every matched trial. The per-trial combined
time differences reached +0.793 and +0.657 ms at p95, respectively.

Crystal's combined time was 1.2%/8.4% above 26.11 and 4.5%/12.9% above
26.12 at one worker. At four workers it was 13.0%/7.3% below 26.11 and
10.0%/4.3% below 26.12. The p50 direction held in both blocks. The
measurements cover the lazy JSON scan with buffered RowBinary and the
server SQL pipeline. Refresh them after changes to the fixture, escaping,
checks, worker scheduling, collector, or timer boundaries.

| Evidence | SHA-256 |
| --- | --- |
| Full JSON RowBinary | `3495978197741a4e241a2201bd92030afbb7590588bccb2ab3da107b1059d62b` |
| Baseline Crystal executable | `b1bb39387dcc3eaa08c43738a95741291605926984d05e85b9d511506281600f` |
| Cached-name Crystal executable | `370c01591bd52dc99a2e70c4f8c6c1e2a9c0517a7722e65e224e155bd97a6825` |

### Direct nested carrier for `id, events`

The serial `scan_typed` path builds its owned arrays and Strings from the
checked normalized lanes. It skips the intermediate flat offsets, values,
and String payload. The original flat conversion serves as a fallback
when the workspace bound for simultaneous normalized lanes and owned rows
does not fit. Both forms use the same String, codec, and lane checks.

On 2026-11-29 the M2 Max ran the [same `id, events` output and timer
boundaries](#public-typed-scan-of-id-events) with the byte-identical Compact
MRK4 part, the same two ClickHouse executables, Crystal 1.22.3, LLVM 23.1.5,
and Boehm 8.2.12. Native HTTP used `wait_end_of_query=1` with a 2 MiB
buffer. The server interval includes SQL and RowBinary. The Crystal
interval includes the scan and buffered RowBinary, with opening and the
explicit pre-sample collection outside that clock.

The two randomized interleaves used seeds `1701` and `3817`, with 20
warmups and 200 timed samples per lane per seed. Each sample ran one
lane at a time. All 3,520 outputs matched the 436,913-byte oracle. Both
native builds selected four marks and logged 8,192 read rows in total,
distributed across the requested one or four positive readers. Both passed
`CHECK TABLE` before and after timing and kept the original 13 part files
byte-identical. The one-minute load was 5.82 before and 5.78 after timing.

| Scan and RowBinary | Readers | p50 / p95, ms | Median Boehm bytes |
| --- | ---: | ---: | ---: |
| Crystal `608c278`, flat owner and conversion | 1 | 3.255 / 3.582 | 4,389,160 |
| Crystal, direct nested carrier | 1 | 2.967 / 3.295 | 3,827,960 |
| Crystal `608c278`, flat control | 1 | 2.194 / 2.504 | 2,993,328 |
| Crystal, flat control with shared cursor | 1 | 2.225 / 2.497 | 2,995,144 |
| ClickHouse 26.11.5.8 | 1 | 1.783 / 2.308 | |
| ClickHouse 26.11.5.8 | 4 | 1.526 / 2.140 | |
| ClickHouse 26.12.1.932 | 1 | 1.739 / 2.171 | |
| ClickHouse 26.12.1.932 | 4 | 1.429 / 2.026 | |

The typed p50 and p95 fell 8.8% and 8.0%, and allocated bytes fell 12.8%.
The p50 fell 13.0% with seed `1701` and 5.9% with seed `3817`. The
read-only p50/p95 fell from 2.960/3.274 to 2.664/2.985 ms. Admission p50
was 1.006 ms before and 0.998 ms after. Adding admission and
scan-plus-output per sample gives
4.265/4.764 ms before and 3.972/4.360 ms after at p50/p95.
The flat control's p50 rose 1.4% and p95 fell 0.3%.

The targeted Release suite passed 75 examples with `-Dpreview_mt
-Dexecution_context` and 37 with `-Dwithout_mt`. The direct and fallback
specs cover both String encodings, stored row order, output ownership
across collection, workspace fallback, and late checksum rejection.

Against ClickHouse 26.12 with one reader, the direct nested carrier takes
1.71x/1.52x the p50/p95 and the flat control takes 1.28x/1.15x. The typed
carrier owns the per-row arrays and Strings. These timings apply to this
selection and its buffered RowBinary output. Refresh after changing the
type, reader count, part, output ownership, or timer boundaries.

| Evidence | SHA-256 |
| --- | --- |
| Baseline Crystal executable | `857338180f4ff499abb46344deae3e254d6bcc13a467930e6ac77956e8361fce` |
| Direct nested carrier executable | `7d8646a55eb62df7c3b0b0aaab03cd22c3df3b9b03ef2bf9be9d82e28f717e16` |
| `id, events` RowBinary | `16402f3ea8ad48f484ff06a3a48a82e6be9e0aa9b83646d79a4ca75b470ef769` |

### Grouped traversal accounting for `id, events`

After validating the type and lane sizes for `Array(Tuple(a UInt64, b String))`,
the flat and typed emitters can charge the value traversal for the whole mark.
A mark with `R` rows and `T` tuples charges `R + 3T` nodes and `3T` child
edges. The charge follows all workspace callbacks. If a callback spent part
of the shared budget, the cursor can fall back to incremental charging and
report the same error and partial counters as the original traversal.

On 2026-11-29 we regenerated the Compact MRK4 part with ClickHouse
26.12.1.949-testing. Its four positive marks contain 8,192 rows and 19,115
tuples with a separate String size stream. All arms used the byte-identical
part files. The new part retained the previous 436,913-byte `id, events`
RowBinary output. We used an Apple M2 Max, Crystal 1.22.3 with LLVM 23.1.5,
and Boehm 8.2.12. Crystal was built with `--release --no-debug -Dpreview_mt
-Dexecution_context`.

We timed the serial Crystal scan plus buffered RowBinary, with admission and
an explicit collection before the timer. The ClickHouse `elapsed_ns` interval
includes SQL and buffered RowBinary for the same selection. Both measured
paths validate compressed checksums. The timed queries disabled the query,
condition, and uncompressed caches, read-in-order optimizations, and query
logging. Logged diagnostic queries counted four selected marks and 8,192
read rows, with one or four positive reader threads as requested. All 12,880
timed and warmup outputs matched the oracle byte for byte. `CHECK TABLE`
passed before and after timing. The 13 active part files matched the hashes
of the Crystal fixture copy.

The first run used seeds `1701` and `3817`. Each seed had a one-reader and
a four-reader ClickHouse block with 20 warmups and 200 timed samples per
arm in randomized order. Each Crystal arm ran serially in both blocks.
The summary writer failed after collection when it encountered an empty
native-reader group. We recomputed the percentiles from all 6,160 raw rows.
Both Crystal arms in the rightmost column also use a checked eight-byte
load in place of the byte loop. The committed version uses grouped charging.

| Scan plus RowBinary | Readers | Baseline p50 / p95, ms | Grouped p50 / p95, ms | Grouped and word load p50 / p95, ms |
| --- | ---: | ---: | ---: | ---: |
| Crystal typed | 1 | 2.721 / 2.950 | 2.303 / 2.596 | 2.279 / 2.718 |
| Crystal flat | 1 | 2.100 / 2.281 | 2.074 / 2.253 | 1.971 / 2.153 |
| ClickHouse | 1 | 1.519 / 1.627 | | |
| ClickHouse | 4 | 1.201 / 1.373 | | |

The typed-only confirmation used seeds `2519` and `4603`, 20 warmups,
and 400 timed samples for each arm per seed and block. The M2 Max
one-minute load was 1.92 at the start and 2.71 at the end. Compare each
build with the baseline in the same run. The pooled Crystal rows below
each contain 1,600 timed samples. Each native row has 800.

| Scan plus RowBinary | Readers | p50 / p95, ms | Median Boehm bytes |
| --- | ---: | ---: | ---: |
| Crystal `201c15c`, typed | 1 | 2.410 / 2.872 | 3,644,840 |
| Crystal typed, grouped charges | 1 | 2.262 / 2.443 | 3,644,912 |
| Crystal typed, grouped charges and word load | 1 | 2.455 / 2.729 | 3,644,568 |
| ClickHouse 26.12.1.949-testing | 1 | 1.460 / 1.563 | |
| ClickHouse 26.12.1.949-testing | 4 | 1.133 / 1.271 | |

Grouped charging reduced typed p50/p95 by 15.4%/12.0% in the first run
and 6.1%/15.0% in the confirmation. The word load lowered flat p50 by
5.0% relative to grouped charging in the first run. For typed scans it
raised p95 in all eight seed and reader blocks across both runs. The
confirmation p95 rose 11.7% relative to grouped charging.

The focused Release suite passed 39 examples with `-Dpreview_mt
-Dexecution_context`. A separate 2,400-case differential probe matched
the baseline's output, errors, and budget counters for both String
profiles, including empty marks and callbacks that spend traversal capacity.

In the confirmation block paired with one ClickHouse reader, Crystal
with grouped charging took 1.55x/1.56x the native p50/p95. In the block
paired with four ClickHouse readers it took 2.00x/1.93x. The comparison
covers the same columns, marks, and output with the public Crystal
typed scan and the native SQL pipeline. Refresh it after a change to
part contents, output carrier, collector, or timing boundaries.

| Evidence | SHA-256 |
| --- | --- |
| ClickHouse 26.12.1.949-testing executable | `5ebbf7f4170891fe3af97f1e9ab3f82ddefb58bba8a3faf158dd5f9ebb163b56` |
| Compact `data.bin` | `542ce512d5502980106790f1ac071429a352c9a7a0ed1e0c2053b7ca0fe6818b` |
| Compact `data.mrk4` | `8c7f99179767ff653262c9fadb81865304d56b1778a6cdb70211327ce67ff046` |
| `id, events` RowBinary | `16402f3ea8ad48f484ff06a3a48a82e6be9e0aa9b83646d79a4ca75b470ef769` |
| Baseline Crystal executable | `4bb6856b39be8d0136e2aaeb0985a5aaef6f7b7cd700f4e901de090a4abeaa56` |
| Grouped Crystal executable | `45d693fa9dfaccb8fb6eb4079f81b6d475aa83f6abcf57594e8a6cb67cc580de` |
| Crystal executable with grouped charges and word load | `4461b45dcfdbf938103656ac15b607fd03b5f5b4b0487bc18e9e1149f7a4ec0e` |

### Borrowed MRK4 lanes for `id, events`

The exact `Array(Tuple(a UInt64, b String))` reader can borrow the four
complete callback payloads for one MRK4 mark with separate String sizes.
Each append follows its exact callback extent check. The lane reads
directly from the checked decompressed bytes and retains the detached
physical window through materialization. This removes the copies into
the lane builder and the normalized stream. The workspace bound accounts
for the full window and the retained lane wrappers. Typed output owns its
arrays and Strings.

The focused Release suite passed 52 examples. It checks address identity
for the four read-only lanes, byte ownership across garbage collection,
and rejection of a later mark with a corrupt checksum before its batch is
emitted. The public typed scan exercises MRK3, MRK4 with the single String
stream, and MRK4 with separate String sizes.

On November 29, 2026, we regenerated the 8,192-row, 19,115-tuple fixture
using the official macOS ARM64 ClickHouse 26.12.1.979-testing build
(`142ab32fb94fd111d983001c7a5514580d58291c`). The compressed data and marks
matched the preceding fixture byte for byte. Both Crystal builds scanned
the same live Compact part used by ClickHouse. The host was an Apple M2
Max with Crystal 1.22.3, LLVM 23.1.5, and Boehm 8.2.12. Both builds used
`--release --no-debug -Dpreview_mt -Dexecution_context`.

The Crystal interval covers the serial public `scan_typed(batch_rows: 2048)`
and buffered RowBinary output. Admission, explicit GC, and the byte
comparison run outside the timer. The ClickHouse `elapsed_ns` interval
covers SQL and buffered RowBinary for the same ordered selection. Both
paths check compressed checksums. Native measurements use
`max_block_size=2048`, disable query, condition, and uncompressed caches
and read-in-order optimizations, and allow one mark per parallel read task.
Logged queries with the same settings confirmed four selected marks and
positive reader row counts of `[8192]` and `[2048, 2048, 2048, 2048]`.

Each seed interleaved all four arms in randomized order for 20 warmup and
200 timed samples per arm. The first campaign used seeds `1701` and
`3817`. The confirmation used `5219` and `7603`. Every one of the 3,520
outputs matched the 436,913-byte oracle. `CHECK TABLE` passed before and
after each campaign, and all 13 active part file hashes matched the
detached fixture copy.

| Scan plus RowBinary | Readers | First p50 / p95, ms | Confirmation p50 / p95, ms | Confirmation median Boehm bytes |
| --- | ---: | ---: | ---: | ---: |
| Crystal `8a6dc4b` | 1 | 3.122 / 3.429 | 2.707 / 2.976 | 3,646,312 |
| Crystal borrowed lanes | 1 | 2.025 / 2.300 | 2.001 / 2.185 | 2,480,568 |
| ClickHouse 26.12.1.979-testing | 1 | 1.587 / 2.040 | 1.516 / 1.859 | |
| ClickHouse 26.12.1.979-testing | 4 | 1.222 / 1.636 | 1.180 / 1.434 | |

The confirmation p50/p95 fell 26.1%/26.6%, and the Boehm byte delta fell
32.0%. All four seeds improved both percentiles. The confirmation
takes 1.32x/1.18x the native p50/p95 with one reader and 1.70x/1.52x with
four. The native interval includes its SQL pipeline. These results cover
the exact typed carrier, part, and timing boundaries above.

| Evidence | SHA-256 |
| --- | --- |
| ClickHouse executable | `eeff552b25e794b305af95aac774cdc473ee3e6dd134cc64e71c104e47c456b0` |
| Crystal baseline executable | `34726f071bc4b7e5b5c548a1115467c1d46859e4d8544083a765c61289d507df` |
| Crystal borrowed-lane executable | `c41b8cc903facc15f5907543a281a2ab7da4d623b77a6534568bfd71c0c7f04f` |
| `id, events` RowBinary | `16402f3ea8ad48f484ff06a3a48a82e6be9e0aa9b83646d79a4ca75b470ef769` |
| First and confirmation raw samples | `b416d44192570735f2afb6a9566cc44f19596716e5ab626acfc04a35f63bc6b1`, `facdd0f649ae5771fc1dc0c14b41cbc40ee6357b6298bf38caee3e0bbde7d65a` |

### Coalesced MRK4 event windows

The exact single-mark `Array(Tuple(a UInt64, b String))` reader with separate
String sizes reuses the frame descriptors from the admitted mark grid. It
validates the current frame headers and checks the checksum of each touched
frame before decoding. The four adjacent logical ranges share one detached
buffer with read-only slices for the original slot intervals. A full LZ4 or
ZSTD frame can decode into that buffer. Partial frames still use the existing
decoder workspace. The range record count and the file, decoded, and result
byte charges follow the original per-slot read.

On 2026-11-29, the Apple M2 Max ran the [public typed `id, events` recipe](#public-typed-scan-of-id-events)
with ClickHouse 26.12.1.1020-testing (`450ffd28b5fce949f32b216bcecef6dfa63f4bd8`),
Crystal 1.22.3, LLVM 23.1.5, and Boehm 8.2.12. The same live Compact part
supplied all arms. It contains 8,192 rows, 19,115 tuples, four positive
2,048-row marks, and 40 LZ4 frames. The first three `events` slots in each
mark jointly fill one frame. Their combined 371,376 decoded bytes across
the four marks can go directly to the result buffer.

Crystal timed serial `scan_typed(batch_rows: 2048)` plus buffered RowBinary
in a Release build with `--no-debug -Dpreview_mt -Dexecution_context`.
Admission, output-buffer allocation, explicit GC, and byte comparison ran
outside the timer. ClickHouse timed `elapsed_ns` for the ordered SQL query
plus buffered RowBinary. Both paths verified compressed checksums. Separate
logged queries confirmed the four selected marks and reader row counts of
`[8192]` and `[2048, 2048, 2048, 2048]`.

The index-only ablation used seeds `6121` and `9811`, with 20 warmups and
200 timed samples per arm and seed. Its median Boehm allocation fell
10,128 bytes per scan. Pooled p50 increased 0.17% and p95 decreased
0.15%. Both timing changes had opposite signs across the two seeds.

The two five-arm campaigns used seeds `7331` and `9653`, then fresh
processes with `3149` and `8527`. Each randomized interleave used 20
warmups and 200 timed samples per arm and seed. All 6,160 outputs across
the three campaigns matched the 436,913-byte oracle. `CHECK TABLE` passed
before and after, and the 13 active part file hashes stayed identical.

| Scan plus RowBinary | Readers | First p50 / p95, ms | Repeat p50 / p95, ms | Repeat median Boehm bytes |
| --- | ---: | ---: | ---: | ---: |
| Crystal `6a6ebc6` | 1 | 1.681 / 1.834 | 1.358 / 1.466 | 2,478,752 |
| Crystal with reused index | 1 | 1.684 / 1.881 | 1.387 / 1.803 | 2,471,352 |
| Crystal with coalesced windows | 1 | 1.325 / 1.456 | 1.340 / 1.450 | 2,101,088 |
| ClickHouse 26.12.1.1020-testing | 1 | 1.579 / 1.902 | 1.642 / 1.929 | |
| ClickHouse 26.12.1.1020-testing | 4 | 1.203 / 1.569 | 1.295 / 1.615 | |

Coalescing reduced median allocation by 377,664 bytes (15.2%) in the
repeat. In the first campaign each timed baseline and index-only scan
observed one collection and each coalesced scan observed zero. The
coalesced baseline-relative p50/p95 fell 21.2%/20.6% in that campaign.
In the repeat, the baseline and coalesced builds observed zero collections
in all timed scans and the index-only build observed 126 across 400 scans.
The baseline-relative p50/p95 fell 1.3%/1.1% in the repeat, with the same
direction in both seeds. The allocation reduction reproduced across both
campaigns and the latency improvement varied with the observed GC state.

In the repeat, coalesced Crystal took 0.82x/0.75x the one-reader ClickHouse
p50/p95 and 1.03x/0.90x the four-reader p50/p95. These are buffered output
times for the exact selection and timer boundaries above.

The Release verification passed 32 focused typed specs and 28 separate
decoder, physical-window, and adversary specs. The checks cover shared
backing, empty read-only payloads, equal transport charges on success and
budget exhaustion, changed frame geometry, and late checksum rejection.

| Evidence | SHA-256 |
| --- | --- |
| ClickHouse executable | `14c1e4b10131f320c5e6b7412172b204d884a65f871ef52baec587dbbae5dffd` |
| Crystal baseline executable | `acd6cbc294dafc0a2b6e4324f6ead8cc469d23a07656706926803b52058cbf26` |
| Crystal index-only executable | `ad5e268a20a2e2a9259c9a3332f619676d9268332b12a303f8ae5a40d546e1c6` |
| Crystal coalesced executable | `6128af7d16cd1a8f6d8543070c44ba15a90056bf27589f82eb64293b137d475d` |
| Compact `data.bin` | `542ce512d5502980106790f1ac071429a352c9a7a0ed1e0c2053b7ca0fe6818b` |
| Compact `data.mrk4` | `8c7f99179767ff653262c9fadb81865304d56b1778a6cdb70211327ce67ff046` |
| `id, events` RowBinary | `16402f3ea8ad48f484ff06a3a48a82e6be9e0aa9b83646d79a4ca75b470ef769` |
| Index-only, first, and repeat raw samples | `df73cded599a6504561fdd93eaf700930eb821fe229a9cf83a33392e2c82c07a`, `1346a60c02f2494b525dda2ba9351b732b8e2663d90aea52673d0c0e92f5007c`, `15063e5faaf29cea507a7e54561cd00ab81797cf59c96438a7007bdda843d356` |

### Dense Compact MRK4 event replay on ClickHouse 26.12.1.1441

The `ea27ceb` reader was replayed on the Apple M2 Max with Crystal 1.22.3,
LLVM 23.1.6 and ClickHouse 26.12.1.1441 (`178f6b693c6d1fbd3d50f1453925b35f9e163fc1`).
Use `DDL` and `fixture_row(0..8191)` from
[`scripts/compact_json_scan_fixture.py`](../scripts/compact_json_scan_fixture.py).
Set `index_granularity` to 2048 or 256, create with
`merge_tree_use_v1_object_and_dynamic_serialization=0` and `flatten_nested=0`,
and insert one `JSONEachRow` block into each table. The DDL retains plain
MRK4 marks, a 4 KiB maximum LZ4 block size, and the separate String size
stream. Each layout has one part with 8,192 rows and 19,115 events. The four-mark part has 28
LZ4 frames and the 32-mark part has 128. ClickHouse and Crystal
used byte-identical part files. `CHECK TABLE` passed and all 13 part files
kept their hashes across the replay. Both layouts produced the same
436,913-byte `id, events` RowBinary oracle.

Crystal ran with `--release --no-debug -Dpreview_mt -Dexecution_context` and
Boehm enabled. It timed serial `scan_typed(batch_rows: 2048)` through
writing RowBinary into a pre-sized buffer. Admission, the explicit Boehm collection,
allocation of the output buffer and the byte comparison were outside the
scan timer. A separate diagnostic used the direct flat mark reader with
`string_bytes_at` instead of building nested arrays and individual Strings.
It has its own admission and copies bytes into flat output buffers.

ClickHouse timed buffered `SELECT id, events FROM table ORDER BY id FORMAT
RowBinary` using the server's `elapsed_ns`. The settings enabled checksums
and in-order reading, disabled the query, query-condition, uncompressed and
deserialization prefix caches, and set both concurrent-read thresholds to
zero. Minimum tasks were one mark on the four-mark part and four marks on
the 32-mark part. The response buffer was 4 MiB. Separate logged witnesses
before and after sampling confirmed exactly 4 or 32 selected marks and
reader row counts `[8192]` and `[2048, 2048, 2048, 2048]`. These timings
include the SQL pipeline. The nested `readRows` harness has not been run.

The two seeds `8429` and `8430` used 20 warmups per arm and fixture and six
balanced blocks of 25 measured observations per arm. All 2,720 outputs
matched the oracle before recording a sample. The table pools 300 measured
samples per cell using nearest-rank p50/p95.

| Positive marks | Route | Readers | Scan or query p50 / p95, ms | Crystal admission + scan p50 / p95, ms | Median Boehm bytes |
| ---: | --- | ---: | ---: | ---: | ---: |
| 4 | Crystal typed | 1 | 1.919 / 2.365 | 2.625 / 3.172 | 2,085,160 |
| 4 | Crystal direct flat | 1 | 1.197 / 1.626 | 1.945 / 2.367 | 1,252,880 |
| 4 | ClickHouse SQL | 1 | 1.138 / 1.374 | | |
| 4 | ClickHouse SQL | 4 | 0.914 / 1.095 | | |
| 32 | Crystal typed | 1 | 3.513 / 3.898 | 4.201 / 4.761 | 2,773,984 |
| 32 | Crystal direct flat | 1 | 2.933 / 3.167 | 3.510 / 3.861 | 1,817,608 |
| 32 | ClickHouse SQL | 1 | 1.291 / 1.592 | | |
| 32 | ClickHouse SQL | 4 | 0.999 / 1.289 | | |

At 32 marks the flat diagnostic still took 2.27x the one-reader ClickHouse
p50. The public owned route took 2.72x. The four-mark files and ClickHouse
settings differ from the historical `26.12.1.1020-testing` replay above.

| Evidence | SHA-256 |
| --- | --- |
| ClickHouse executable | `71dbbfbeec0aa4725f55ee98729b2edfe2fc8735fe3ae04ffed7a1fdffa5d62a` |
| Four-mark `data.bin` and `data.mrk4` | `305106d38582ed51f455ebf5e77828bd1248a06d579f2a531878d1e06b61ca14`, `9d87d4a10b2b762f3d43805a5e23132fb1dac0cd7db2e3d37916a7a81f4289be` |
| 32-mark `data.bin` and `data.mrk4` | `6a87432aac25790f89f13c86500db7856edb559dfa607b2951521b334e6aecee`, `20453336e069311e37941ee087aa1602ac638b634547aa2763f5289b1e76a88a` |
| `id, events` RowBinary | `16402f3ea8ad48f484ff06a3a48a82e6be9e0aa9b83646d79a4ca75b470ef769` |
| Seed 8429 and 8430 samples | `71982c7df3f3587e6f0be74045e7b72b60c3a7a841762378110c043f3204abac`, `aaa3f9e8a74b8b9b38d6f41145bd5cc1692960cf5435bd3b570ae30dd4789b56` |

#### Cost of per-mark transport

A separate instrumented serial replay measured 60 scans after 10 warmups
per layout. Each output matched the same oracle. The scan timer starts
after admission. The diagnostic operation counts and times include
admission.

| Operation | Four marks | 32 marks |
| --- | ---: | ---: |
| Scan and buffered RowBinary | 1.275 ms | 3.690 ms |
| File open | 0.122 ms | 0.656 ms |
| Descriptor stat and close | 0.010 ms | 0.053 ms |
| Map and unmap | 0.047 ms (12 maps) | 0.227 ms (68 maps) |
| Fresh frame index | 0.057 ms (168 headers) | 0.425 ms (4,352 headers) |
| Retained index live geometry | 0.034 ms (112 headers) | 0.306 ms (4,096 headers) |
| LZ4 decode | 0.234 ms (12 calls) | 0.244 ms (64 calls) |

Admission maps four files or views in either layout. The scan opens and
maps `data.bin` twice for each mark, once for `id` and once for `events`.
The `id` range builds a fresh frame index. The `events` range compares
every header to the admitted frame geometry. The checked transport
verifies touched payloads on both paths. The initial checksum probe
missed that entry point, so this profile leaves checksum cost unassigned.
The increase in per-mark transport and header work is visible even when
normalized for the same 8,192 rows. Median LZ4 time changed by 0.010 ms on
this instrumented run.

The four- and 32-mark profile transcripts have SHA-256
`8479aa23444715328c7d4e9fb112dce4efdc1795b6d785aef64044e71b2727bf`
and `3a64ef20597b177573bb829aaffa55c9020e0ec06439a65160fc4c26f3347758`.

#### Replacing per-range opens with a path probe

A scratch-only variant mapped `data.bin` once for the typed selection.
On reuse it checked the current inode, size and mtime, and checked read
access with effective credentials. It fell back to fresh opens on a source
or permission change. Each range still ran its existing live header and
touched-frame checks and made its existing transport reservations.

| Positive marks | Readers | Crystal stock p50 / p95, ms | Scratch variant p50 / p95, ms | ClickHouse SQL p50 / p95, ms |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 1 | 1.315 / 2.001 | 1.190 / 1.886 | 1.116 / 1.297 |
| 4 | 4 | | | 0.916 / 1.086 |
| 32 | 1 | 3.433 / 3.811 | 2.322 / 2.754 | 1.241 / 1.422 |
| 32 | 4 | | | 0.974 / 1.125 |

The two interleaved seeds used 20 warmups and six blocks of 25 samples
per arm and size. The table pools 300 samples per cell. The 32-mark p50
fell 32.4%, with a win in all 12 paired blocks. Median Boehm allocation
fell from 2,776,536 to 2,756,928 bytes at 32 marks. Admission plus scan
p50/p95 was 4.369/4.753 ms on stock and 3.237/3.719 ms on the scratch
variant. On four marks, admission plus scan p50 was 2.054 and 2.081 ms.
All 2,720 scans matched the ordered RowBinary oracle. The native witness
queries before and after both seeds reported the same selected marks and
positive reader counts as the density replay. Both native `CHECK TABLE`
calls returned success after the campaign, and the part file hashes held.

Independent Release transcripts matched across byte-identical replacement,
same-mtime header corruption, late payload checksum failure, symlink
replacement, loss of read permission, nested scan and callback abort.
The scans also matched the result prefixes and transport counters at file,
record, decode, and result limits. The late checksum failure retained
7,936 rows before the rejected mark, and every restored scan retried against
the full oracle.

Keep this variant as a diagnostic of per-range transport overhead. The
Linux `faccessat` flag emulation can omit ACL checks, and real read opens
remain the production permission boundary for this experiment.
See [Linux `faccessat` behavior](https://man7.org/linux/man-pages/man2/faccessat2.2.html).

| Evidence | SHA-256 |
| --- | --- |
| Stock and scratch Release binaries | `ef9cc8406bee34a1ef2165c40f94c1c4510b90da7a62f126f927001e8ee68dff`, `37e1fac5e1c1d87193dc58936fb0b032f589de3456dcd400713da8059832d163` |
| Scratch patch | `a2ca692fa22a0597e9c7b7318f55d5b978593719f235a95ccbebfffe6d6b319c` |
| Two scored campaigns | `0507d385e8c32df0a48a8b95475768b1ad5b04816a13686fc5b01d46b438a6af`, `69ed5d11a5a8be47eaa54ed0cd99390440e5c35d46dc686d42103d7662f19323` |
| Release guard transcript | `43958637782859966a346e445ff9065ced6c7dee8c24d2071ea3b253ff73e06e` |
| Post-campaign integrity summary and both identical `CHECK TABLE` results | `48f50466d46af14d92bd23b4c74fa6a48cdc7434a52aed63deb182dc5739cfae`, `a50f02b90931c1ba69b17cf455d4070ab589a4ec7b1dc6a6fec77882c24157fc` |

#### Reusing the mapping after opening the current descriptor

The exact serial two-column MRK4 route shares one read-only mapping for the
ordinary `UInt64` key and the admitted typed event reader. The cache is local
to one part scan. Every range makes the usual preflight, file open, descriptor
stat and transport reservations. The cache checks the opened inode, size
and modification time. On a mismatch, the range maps the same opened
descriptor through the ordinary path and the rest of the scan maps afresh.
The key still builds its frame index, and the event lane still validates all
current headers. Both verify checksums on each touched frame.

Each benchmark seed used 20 warmups and six balanced blocks of 25 samples per
arm and part. All 2,720 scans matched the ordered RowBinary oracle. Native
reader, selected mark and cache settings match the preceding campaign. The
table pools 300 measured samples per cell.

| Positive marks | Readers | Crystal stock p50 / p95, ms | Crystal shared map p50 / p95, ms | ClickHouse SQL p50 / p95, ms |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 1 | 1.364 / 2.002 | 1.267 / 1.878 | 1.191 / 1.562 |
| 4 | 4 | | | 0.957 / 1.286 |
| 32 | 1 | 3.660 / 4.032 | 2.658 / 2.925 | 1.346 / 1.545 |
| 32 | 4 | | | 1.048 / 1.267 |

The 32-mark scan took 27.4% less time at p50 and 27.5% less at p95, winning
all 12 paired blocks at both percentiles. Including Crystal admission, it
went from 4.634/5.061 ms to 3.637/3.893 ms. Median Boehm allocation at 32
marks was 2,774,144 and 2,775,728 bytes. On four marks the scan p50 improved
7.1%, with mixed p95 across seeds. Admission plus scan p50 was 2.053 and
2.163 ms. The 32-mark Crystal p50 remains 1.98x the one-reader native SQL
p50, which includes the server pipeline.

An independent process-level probe used `/usr/bin/time -l`, four pairs of
80 serial scans per layout, and exact RowBinary for every scan. The median
32-mark total page reclaims fell from 117,344 to 6,459 across each process
run, including admission and the benchmark driver. This corroborates the
cost of touching new mappings repeatedly. It is separate from the latency
campaign.

The independent Release guard produced the same transcript as stock for
replacement, permission failure, same-stamp geometry corruption, late-frame
checksum rejection, abort/reentry, retained row lifetime, and budget limits.
Both native `CHECK TABLE` calls passed and the part geometries and oracle
hashes held after the comparison.

| Evidence | SHA-256 |
| --- | --- |
| Shared-map Release binary | `f8bfc4bfd7d7acaf566d22eb4d90cb8f3410fb96dad9672e40e2643cb849bd0c` |
| Shared-map patch against stock | `b9e070e30681f9dc1fe2693448147b5d5051a9ed74823d5265d62c411436fb0b` |
| Two scored campaigns | `e44bcfd5037b5266864ed8c35105dba98231b316f4b1a5cf819dc6f4ec33b422`, `1db71ce0d77e2bf8814bdeca086e5fb93c3fdcafec6babbd564b2b85f2c61ed4` |
| Release guard transcript | `43958637782859966a346e445ff9065ced6c7dee8c24d2071ea3b253ff73e06e` |
| Concatenated process-level transcripts, sorted by filename | `d7d4602a1af098936805bdc277e6779df921544d0bbd0b574bf480d0ee3c4a62` |
| Post-campaign integrity summary and both identical `CHECK TABLE` results | `0d7b60462a43cc53dd01b3b5f6b1daa92d9e9eb98b8f10f99dd37c6c1e3a88b9`, `a50f02b90931c1ba69b17cf455d4070ab589a4ec7b1dc6a6fec77882c24157fc` |

#### Exact-match frame-index reuse trial for the event key

The scratch candidate used the admitted `data.bin` frame descriptors for the
ordinary `UInt64` key after checking every current header and charging the
exact frame-record count. Header mismatches and insufficient record credits
used the existing fresh parser, preserving its error and charge order. The
event reader kept its own charged geometry validation. Both lanes kept real
descriptor opens and checked the checksum of every touched frame.

The comparison used `62ab97d` as stock and the same native parts, ordered
RowBinary, Release flags and Boehm configuration as the shared-map comparison.
Two randomized seeds used 20 warmups and six blocks of 25 scored samples per
arm and part. All 2,720 reads matched the 8,192-row oracle. Native witnesses
before and after each seed verified 4 or 32 selected marks and positive reader
row counts of `[8192]` and `[2048, 2048, 2048, 2048]` for one and four readers.

| Positive marks | Readers | Crystal stock p50 / p95, ms | Crystal index reuse p50 / p95, ms | ClickHouse 26.12.1.1441 SQL p50 / p95, ms |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 1 | 1.587 / 2.173 | 1.403 / 2.122 | 1.333 / 1.608 |
| 4 | 4 | | | 1.038 / 1.324 |
| 32 | 1 | 2.871 / 3.198 | 2.844 / 3.609 | 1.545 / 1.814 |
| 32 | 4 | | | 1.174 / 1.425 |

At 32 marks the candidate saved 171,880 Boehm bytes per scan (6.2%). Pooled
scan p50 fell 0.95% and p95 rose 12.8%. The two seeds moved p95 in opposite
directions, from 3.322 to 3.099 ms and from 3.130 to 3.696 ms. With Crystal
admission included, pooled p50/p95 moved from 3.996/4.326 to 3.713/4.710 ms.
The four-mark p50 was flat in the first seed and lower in the second. The
candidate stays out of the reader. Reopen if a profile isolates frame-index
construction after measuring the remaining event ownership and delivery work.

The Release key differential checked exact output, errors and charges for 14
cases, including valid same-stamp header changes, malformed sizes and codec,
damaged descriptor arrays, exact and insufficient credits, and a touched-frame
checksum error. The integrated Release differential covered source replacement,
permission failure, geometry corruption, delivered row prefixes, nested scans,
and transport limits. Hostile review found a fallthrough that charged strict
reuse twice in the first scratch build. The scored build returns the strict
index immediately and tests its identity, charges, and precedence over the
optional hint. Native `CHECK TABLE` passed. Both fixture manifests, data
files, marks files and RowBinary oracles kept their hashes.

| Evidence | SHA-256 |
| --- | --- |
| Stock and candidate Release binaries | `f8bfc4bfd7d7acaf566d22eb4d90cb8f3410fb96dad9672e40e2643cb849bd0c`, `031677741490691eb16312d06762b2744c83ad0d29829a49f6ad4e8f9944de29` |
| Candidate changed-file digest over ordered paths and bytes | `283e898343292a7ef0b953e24ab725de81035152e7599156b3f506d234926094` |
| Two scored campaigns | `581ab4a0b9ec4c60b554bc5f08bb3a7a38da8fdb84f647a98c5be7c2eb4ad074`, `f9b8f1d59dd5a1f94c9d2c956121f8b7c8cd2dcccba19afea21ad78891d44b90` |
| Key and integrated Release guard transcripts | `a76aff2cbe782a5942bf6b77fcd8f250b3b8c028c848e24b8e659c4b177c86d8`, `43958637782859966a346e445ff9065ced6c7dee8c24d2071ea3b253ff73e06e` |
| Post-campaign integrity summary and both identical `CHECK TABLE` results | `f44fd5f9a4518b5b39017a08c5d19bc842c819e52dc9acb1fdb5615fca962ff8`, `a50f02b90931c1ba69b17cf455d4070ab589a4ec7b1dc6a6fec77882c24157fc` |

#### Separating ownership and transport in the Compact event scan

The `df6aacf` profile used the same 8,192 rows, 19,115 tuples and plain MRK4
layout. ClickHouse 26.12.1.1462 reproduced both historical `data.bin` and
`data.mrk4` digests and the same 436,913 bytes of ordered `id, events`
RowBinary. The pinned .1462 build identifies itself as
`98c19e7228870791cfff52e36431c5aa9cc36f71`. Its full macOS AArch64 executable
hash is `06c416b5bec3353f914a550f4bf81bb4b21f487ea4ecef2f91c23a298cffb21f`.

The serial Release stage probe used eight warmups and 40 samples per mark
layout with Boehm enabled. Separate passes sampled time and allocated bytes.
Each scan kept the existing checksum and codec checks and matched the whole
buffer against the oracle. Admission and the explicit between-scan collection
were outside the timer. Each table row reports independent stage medians.

| Stage | 4 marks, ms | 32 marks, ms | 4 marks, Boehm bytes | 32 marks, Boehm bytes |
| --- | ---: | ---: | ---: | ---: |
| Key read | 0.117 | 0.876 | 71,232 | 249,544 |
| Authenticated event window | 0.297 | 0.814 | 574,448 | 603,184 |
| Event lane normalization | 0.045 | 0.188 | 45,024 | 342,064 |
| Event census | 0.073 | 0.100 | 6,704 | 40,448 |
| Owned nested rows and Strings | 0.796 | 1.012 | 1,375,856 | 1,386,808 |
| Buffered RowBinary | 0.192 | 0.207 | 0 | 0 |
| Scan and RowBinary | 1.542 | 3.453 | 2,090,096 | 2,772,824 |

Owned rows accounted for 65.8% and 50.0% of Boehm bytes in the four- and
32-mark runs. Key and event-window time grew from 0.414 to 1.690 ms with the
same row and tuple counts. A separate AArch64 Release assembly probe found
one `ldr` in both the existing checked `UInt64` loop and the proposed
`LittleEndian.decode` replacement. That primitive stayed unchanged.

The two selections touch disjoint complete LZ4 frames. At four marks the
key touches four frames and the events touch eight, out of 28 part frames.
At 32 marks they each touch 32, out of 128. These spans decode into the
detached results directly, so decoder workspace reuse has no partial-frame
allocation to remove on either fixture.

The diagnostic then timed the stock owned typed scan and a lexical traversal
of the same validated event lanes. The traversal precharges the existing
codec traversal ledger and yields the row width, then the `UInt64` and a
read-only byte slice for each tuple. Both arms use the same preallocated
RowBinary buffer and writer. Boehm stays enabled, and explicit collection
runs before the timed scan. Admission is timed separately.
On ClickHouse, the server elapsed time includes ordered SQL and buffered
RowBinary. This shape has no direct `readRows` comparison yet, and the
Crystal diagnostic runs with one reader on both layouts.

| Positive marks | Path | Actual readers | Scan p50 / p95 (ms) | Median Boehm bytes |
| ---: | --- | ---: | ---: | ---: |
| 4 | Crystal owned `df6aacf` | 1 | 1.243 / 1.609 | 2,084,824 |
| 4 | Crystal lexical lane traversal | 1 | 0.924 / 0.986 | 688,840 |
| 4 | ClickHouse 26.12.1.1462 | 1 | 1.055 / 1.135 | |
| 4 | ClickHouse 26.12.1.1462 | 4 | 0.798 / 0.912 | |
| 32 | Crystal owned `df6aacf` | 1 | 2.600 / 2.805 | 2,768,392 |
| 32 | Crystal lexical lane traversal | 1 | 1.915 / 2.096 | 1,248,504 |
| 32 | ClickHouse 26.12.1.1462 | 1 | 1.170 / 1.278 | |
| 32 | ClickHouse 26.12.1.1462 | 4 | 0.867 / 0.987 | |

The lexical traversal reduced 32-mark p50/p95 by 26.4%/25.3% and allocated
54.9% fewer Boehm bytes. At 32 marks, its p50 was 1.64x the one-reader server
elapsed time and 2.21x the four-reader time. On four marks the lexical arm
used 12.3% less time at p50 than the one-reader server. The 32-mark Crystal
admission was 0.653 / 0.756 ms, and admission plus scan was 2.571 / 2.824 ms
in the lexical arm. These are measured distribution percentiles.

The lexical arm won both percentile comparisons against the owned arm in all
12 blocks of each layout. Two seeds each supplied six blocks with all 24
permutations of arm order. That gave 288 measured samples per arm and layout.
All 2,304 measured and 320 warmup results matched the oracle byte for byte.
Pre- and post-run native reader witnesses had one positive 8,192-row reader
or four positive 2,048-row readers. Both `CHECK TABLE` results passed, and the
active native part manifests stayed byte-identical. The host had sustained
background CPU pressure, including an XProtect process consuming about one
core. Use the balanced relative measurements for this run and repeat absolute
latency comparisons on a quieter host.

The Release hostile probe exercised an empty row, an empty payload, NUL and
`0xff`, String lengths 127 and 128, and `UInt64::MAX` against an independent
RowBinary encoder. A nested scan with forced GC left the outer bytes intact.
The callback abort exposed only its ordered prefix, and retry returned all
rows. A late checksum mutation with preserved mtime failed at the same mark
after the same four valid rows on both paths. The 69 targeted Release specs
passed with both execution flags. The diagnostic measured a whole-mark
callback and direct-fit workspace only.

| Evidence | SHA-256 |
| --- | --- |
| Native part manifest | `e8db99189b0f8db41fb6c3922492486668223197ff8d06cca5efbb3541029648` |
| Ordered RowBinary oracle | `16402f3ea8ad48f484ff06a3a48a82e6be9e0aa9b83646d79a4ca75b470ef769` |
| Release diagnostic executable | `9f1da862b8ea1e9c94d64874b978c34af254b0d8da3e6f263ef3fd47777a46eb` |
| Paired samples | `4fe93f2e95f5cc370a6554b89529256b3fd419cb61a0ccea2e4369328dd1a461` |
| Native reader witnesses before and after | `9917d67af165a52ed3edfd35ced27cbd7f058525135a3ef0104370d1e657b9de`, `b73e69964e4255334777435aa7a83e5fb85456bfe044f7137d0f9ab7959673c6` |
| Independent lifetime, abort and corruption transcript | `9ec4787eb36bfbf19212c28b179101a00f5720a0b4a4394e59e961be215753c4` |

#### Public Compact event view scan

The [public event view](COMPACT_TYPED_READER_FRONTIER.md#callback-scoped-event-views)
uses the original selected-mark scan and one cursor over each normalized
mark. The callbacks serialize directly from read-only String byte slices.
The owned `scan_typed` arm from the same build still creates nested arrays
and Strings. Both use the preceding RowBinary recipe over the same pinned
4- and 32-mark parts, and both include buffered RowBinary in the scan timer.
The Crystal Release build uses `--release --no-debug -Dpreview_mt
-Dexecution_context` with Boehm enabled. Each arm admits the part before the
scan, reserves the output buffer, and runs explicit GC outside the timer.
The ClickHouse `elapsed_ns` arm includes ordered SQL and RowBinary with
`checksum_on_read=1`. It uses in-order read planning, concurrent read row
and byte thresholds of zero, and minimum read tasks of one or four marks
for the 4- and 32-mark layouts respectively. The query, condition,
uncompressed and deserialization-prefix caches and query logging are
disabled for scoring. Logged controls confirm the positive reader counts
with the same selection and read settings.

| Positive marks | Path | Actual readers | Scan p50 / p95 (ms) | Median Boehm bytes |
| ---: | --- | ---: | ---: | ---: |
| 4 | Crystal owned | 1 | 1.720 / 1.955 | 2,083,968 |
| 4 | Crystal event view | 1 | 1.031 / 1.142 | 707,896 |
| 4 | ClickHouse 26.12.1.1462 | 1 | 1.289 / 1.565 | |
| 4 | ClickHouse 26.12.1.1462 | 4 | 1.046 / 1.393 | |
| 32 | Crystal owned | 1 | 3.386 / 4.004 | 2,770,320 |
| 32 | Crystal event view | 1 | 2.287 / 2.675 | 1,403,792 |
| 32 | ClickHouse 26.12.1.1462 | 1 | 1.456 / 1.758 | |
| 32 | ClickHouse 26.12.1.1462 | 4 | 1.128 / 1.445 | |

At 32 marks the view cut p50 by 32.4%, p95 by 33.2% and Boehm bytes by
49.3%. At four marks the reductions were 40.1%, 41.6% and 66.0%. The view
beat the owned arm on p50 and p95 in all four blocks of both layouts.
Crystal used 20.0% less time at four-mark p50 than the one-reader SQL arm.
At 32 marks, its p50 took 1.57 times as long as the one-reader SQL arm and
2.03 times as long as the four-reader arm. These are comparisons with
the buffered SQL timer. Adding Crystal admission gives
1.975 / 2.303 ms at four marks and 3.344 / 3.858 ms at 32
marks for the view arm. These are per-sample sums before taking percentiles.

Seeds `20261202` and `20261203` each ran two blocks with every permutation
of the four arms. All 96 scored samples per arm and layout and all 320
warmups matched the 436,913-byte oracle. The source and binary hashes stayed
fixed. Both native `CHECK TABLE` results passed and scored part files
retained their hashes. This was a warm run on a shared host.

An owned-only control alternated the earlier diagnostic build with the
integrated build, using identical `scan_typed` and serialization code. On
32 marks, p50/p95 moved from 2.951/3.276 to 2.978/3.371 ms. Block p50 changes
ranged from −1.2% to +2.5%, and p95 changes from −4.3% to +6.2%. The four-mark
p50 moved in both directions by block. The control covered 96 pairs per
layout with Boehm and exact RowBinary.

Independent Release checks matched owned and viewed RowBinary on an
8,192-row single-mark native control and on a fixture with empty rows,
NUL, `0xff`, lengths 127/128 and `UInt64::MAX`. Skipped or partially consumed
rows kept the next row aligned. A nested scan and forced GC preserved the
outer callback's bytes. A late checksum edit with restored mtime stopped
both routes after the same four valid rows. Aborting a callback and restoring
the corrupt frame each allowed a fresh exact scan. At the exact legacy
workspace limit the view passed with the same codec ledger counts as the
owned path. One byte below the limit failed before delivery.

The focused Release suite passed 80 Compact and Wide examples with
`-Dpreview_mt -Dexecution_context`. All five event-view examples also
passed with `-Dwithout_mt`.

| Evidence | SHA-256 |
| --- | --- |
| Integrated Crystal source tree and Release executable | `3e7b95ae1a06286e7c155b7cb1d308e1b0fef8b70b4c3872628c196928bcdcb4`, `e0a9e2a06cdaa8a4b72c78f53c913b0f39df59348653b82fd53cbb588a766bff` |
| Balanced measurements and campaign receipt | `bf2065db7ce0bd63d49693ea8278f8e6e4453c43c9b16b1958dd476789697f00`, `168d87335410224f935b9c1413cc2aa06cf03f0e0b4f632f71fc623ff19ae2b3` |
| Native reader witnesses before and after | `36b4efdec42c79fe46811b5609d8b913c26b0f3a5cbdb288a6f4ae24d0d47953`, `24eaa683d2a2a265839e035a87b4a57efc01096d3ab4d1ed91c639838addd9c8` |
| Owned-only control observations | `9e12b94131df3df2363dbfd0792ab5f7a50f992874b554fc5b98d2128737452e` |
| Independent Release lifetime/corruption and workspace transcripts | `85da9896efd5d98ac4bbb9d3e2659aee91844bc9741ae71773e967d8e1b7dbb9`, `174367858bb2d79ed40623cc628bdc9eb909f4b0448bedf16e34b5a9a9df9d06` |
| Focused Release test transcripts with and without the multithreaded runtime | `89eac88348ab92c3c704c104838eecd33c038300960a142509ced9bcd0f816ce`, `dac102a24c18058442915ed88a1caa58f619aeacaa0b436ce60ca538fd4a9cfa` |

#### Inline batch for the Compact event pair

The exact callback-scoped event scan now stores its key slice and event view
in the batch itself. It used to create a sidecar with a hash for every
supported typed carrier on every positive mark. An isolated Release
constructor probe measured 4,016 bytes per general batch with a UInt64 lane.
The direct numeric window constructor control registered zero median bytes.

Both Crystal Release binaries ran the same public API and RowBinary
serializer with Boehm enabled. The baseline was `a3cc718`. Each arm admitted
the part and reserved its output before timing. The Crystal scan was serial.
ClickHouse 26.12.1.1482 generated identical `data.bin` and `data.mrk4` bytes
to the preceding 4- and 32-mark fixtures. Logged controls verified positive
read-row participation by one and four native threads before and after each
campaign. As above, ClickHouse reports buffered ordered SQL plus RowBinary.
The nested selection needs its own harness for a direct `readRows` comparison.

| Positive marks | Path | Readers | Scan p50 / p95 (ms) | Median Boehm bytes |
| ---: | --- | ---: | ---: | ---: |
| 4 | Crystal baseline | 1 | 1.066 / 1.349 | 708,712 |
| 4 | Crystal inline pair | 1 | 1.013 / 1.230 | 692,464 |
| 4 | ClickHouse 26.12.1.1482 | 1 | 1.026 / 1.196 | |
| 4 | ClickHouse 26.12.1.1482 | 4 | 0.863 / 1.059 | |
| 32 | Crystal baseline | 1 | 2.533 / 2.709 | 1,399,152 |
| 32 | Crystal inline pair | 1 | 2.304 / 2.628 | 1,272,008 |
| 32 | ClickHouse 26.12.1.1482 | 1 | 1.172 / 1.444 | |
| 32 | ClickHouse 26.12.1.1482 | 4 | 0.929 / 1.248 | |

The table pools two warm campaigns on the same Mac. Each scored 96 samples
per arm and layout, with all 24 orders in each of four randomized blocks.
The p50 is the median and p95 uses nearest rank.
The first used seeds 20261202–20261205 and six warmup orders per block.
The second reversed layout order, used seeds 20261212–20261215 and doubled
the warmups. A comparison of Crystal admission plus the scan timer gives
1.766 / 2.154 ms at four marks and 3.387 / 3.776 ms at 32 marks for the
inline pair. Those totals sum each sample before computing percentiles.

The 32-mark allocation reduction held in both campaigns at about 9.1%.
The pooled p50/p95 fell 9.1% / 3.0%. In campaign one the dense p50/p95 fell
13.1% / 13.5% and timed collections fell from 90 to zero. In campaign two
both latencies fell about 1.6% and collections rose from 72 to 82. At four
marks, p95 fell 20.5% in the first campaign and rose 11.6% in the second.
Timed collections in the second campaign went from one to 27 at four marks.

A diagnostic rerun set the initial Boehm heap to 32 MiB for both arms and
saw zero timed collections in either. Four-mark p50/p95 was 1.048 / 1.162 ms
before and 1.048 / 1.155 ms after. At 32 marks it was 2.182 / 2.527 ms
before and 2.181 / 2.448 ms after, with mixed p95 direction between blocks.
The optimization consistently reduced allocation. The latency effect
depended on GC behavior. The dense p50 still took 1.97 times as long as
one-reader ClickHouse buffered SQL.

All 2,304 scored runs and 960 warmups used frame checksums and matched the
same 436,913 bytes across all three campaigns. Native `CHECK TABLE` passed
and the live part and Crystal fixture file hashes matched before and after
each campaign. The focused Release suite passed 53 examples. Six further
event-view examples passed with `-Dwithout_mt`, including late checksum
corruption with the same inode, size, and mtime, both projection orders,
nested GC, expired views, and abort followed by retry.

| Evidence | SHA-256 |
| --- | --- |
| Crystal probe, baseline and candidate Release binaries | `510d2d8a44e10fcc9f06b61963c3df629382755ea8f941ce9bc996d605b8701a`, `39303f6c6ad1135931de7c9957baa61fc0f667611c16fc6dd577c6286754f24f`, `ee866cf2299d4610769f8a993edc089d70d674e411b6c49f11790eff7e44ada4` |
| ClickHouse binary and part manifest | `1a0b899bc8a58f247828a7146e029469511509d8b3c47bafbd95e5f20cbf03d1`, `26d7c3fe458cc7bebcd80a11aeb62a1176948c9fc856422ef63fa538f3dd1251` |
| Default Boehm observations, both campaigns | `8750063381f5e970de274001b8f581921489794a47a30bcb00d1c1915766f134`, `8eccbafae49196f03d7451401ef34405aa14c3939a4a7f128cbeaf0f1220a95d` |
| Equal initial heap diagnostic observations | `d03e39e81d628692c0a8c1cbb65fccbc9a1d33ae730247a7254351ff8a698488` |
| Focused Release and event lifetime test transcripts | `e77a1daf2fcf9ba07f1932a98006d860ed5d744ff744ef2c32a9179e1ad076c7`, `64e3f8caaeb11b13fcf68a0b6d2614874dd6fc4d8ed303f88a17031232ce9264` |

#### Scalar transport for checked Compact marks

The exact event scan reads its key interval and the coalesced event interval
as scalar slices. Each read used to create a one-element range array and a
one-element result array. The scalar paths still charge both intervals and
all original lane records. They keep live descriptor checks, geometry
validation, checksum-before-decode, and the detached result lifetime.

On the 32-mark fixture, three instrumented runs of `1de6775` each matched
the complete RowBinary oracle. Each scan opened, checked and closed 64
descriptors. The median time inside those calls was about 0.83 ms under
host load. Across the 32 fresh key index builds, the count pass inspected
4,096 headers and the fill pass built 4,096 descriptors in 120 µs combined.
Event geometry revalidated 4,096 headers in 12.5 µs. Event LZ4 spent 252 µs
across 32 selected frames. The scan also decoded the 32 key frames. The
other 64 frames contain unselected columns. The paired Release runs below
use uninstrumented binaries.

A separate 48-block Release microprobe compared real `open`, `fstat` and
`close` on a warm file. `File.open` took 10.93 / 11.54 µs p50/p95 per cycle.
The direct calls through Crystal's syscall scheduler took 9.33 / 10.22 µs.
The difference would account for about 0.10 ms at 64 cycles. The dominant
cost remains the repeated descriptor operations themselves.

ClickHouse initializes and retains its read buffer for the stream and
seeks within that buffer for later marks.
[ClickHouse source at `64df569`](https://github.com/ClickHouse/ClickHouse/blob/64df5691d12c8031af9ef7f2b210eed6aab7791e/src/Storages/MergeTree/MergeTreeReaderStream.cpp#L107-L168)
[Mark and column seek](https://github.com/ClickHouse/ClickHouse/blob/64df5691d12c8031af9ef7f2b210eed6aab7791e/src/Storages/MergeTree/MergeTreeReaderStream.cpp#L204-L245)

The Release suites passed 67 examples with `-Dpreview_mt -Dexecution_context`
and 27 with `-Dwithout_mt`. Tests compare the scalar and vector budget
charges for empty and cross-frame ranges and after a checksum failure on
a cached mapping. Editing the header of a frame already delivered to a
callback while restoring its mtime stopped the scan before its next mark.
Restoring the original header allowed an exact retry.

##### Matched event replay on ClickHouse 26.12.1.1495

The four- and 32-positive-mark replicas each have a terminal mark. Their
`data.bin` and `data.mrk4` match the earlier 26.12.1.1482 fixtures byte for
byte. Every scored run for each layout emitted 8,192 rows, 19,115 event
tuples, and 436,913 identical ordered RowBinary bytes. Native `CHECK TABLE`
passed for both layouts before and after the replay. Untimed logged probes
confirmed the requested one or four positive readers and 8,192 read rows
at both boundaries.

On the Apple M2 Max, four order-balanced blocks of 24 samples per arm and
layout used Crystal 1.22.3 Release with execution contexts and ordinary
Boehm behavior. Crystal measures one serial scan and buffered RowBinary
after part admission. Admission and admission plus scan are reported
separately. ClickHouse measures server elapsed time for ordered SQL and
buffered RowBinary with frame checksums enabled and query, query condition,
uncompressed block and deserialization prefix caches disabled. The replay
disables native query logging during timing and samples host load at block
boundaries. Both timers exclude hashing the result and native network
transfer. The C++ `readRows` harness still needs an `id, events` projection
to compare the two storage paths at the same boundary.

| Positive marks | Crystal `1de6775` scan | Crystal scalar scan | Crystal scalar admission + scan | ClickHouse 1 reader | ClickHouse 4 readers |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 1.174 / 1.275 | 1.168 / 1.273 | 1.975 / 2.248 | 1.362 / 1.773 | 1.221 / 1.837 |
| 32 | 2.416 / 2.684 | 2.396 / 2.595 | 3.349 / 3.727 | 1.464 / 2.169 | 1.257 / 1.714 |

Values are median and nearest-rank p95 in milliseconds. Median Boehm bytes
in the scan fell from 693,536 to 692,608 at four marks and from 1,273,464 to
1,263,528 at 32. At 32 marks, the scalar scan took 1.64× as long as the
one-reader SQL median and 1.91× as long as the four-reader median. The
first, load-sensitive cohort at 32 marks had a 0.5% lower p50 and a 4.2%
higher p95 after the change. The four-block replication recorded a 0.8%
lower p50 and a 3.3% lower p95. On the replication, baseline admission plus
scan was 1.939 / 2.226 ms at four marks and 3.350 / 3.679 ms at 32.

A Crystal-only diagnostic gave both arms the same 128 MiB initial Boehm
heap. Boehm stayed enabled and no collections occurred inside any of the
384 timed observations. The four-mark baseline and scalar p50/p95 were
0.949 / 1.049 ms and 0.957 / 1.030 ms. The dense pair was 2.136 / 2.324 ms
and 2.089 / 2.223 ms. Median dense scan allocations fell by 7,928 bytes in
this diagnostic and by at least 9,768 bytes in each natural-GC cohort.
The repeatable gain is lower dense scan allocation. The latency change
depends on the runtime conditions and the scope of the timer.

| Evidence | SHA-256 |
| --- | --- |
| ClickHouse full executable and part manifest | `95f86bc7784fb2d5c86b5b036a2b43e2975a8264c48c657caf344e9ccbd5bbec`, `3b2281d3c6d5a7c1fcc543622f18590dbd360f4e3966ebad89d62d8298e04942` |
| Crystal probe, baseline and candidate Release executables | `782ab8db267f7536d122658e12dea118dcf75c36db37078cd3363b914d0b8d44`, `ab5e21fdc4d294b1795f61f1997fb925908cd6603a6d6648b3d5297512ea3459`, `7a042ce67459474a9a9ca0876faea7bf740dfd71932d689f2bc924714d9153b5` |
| Four-mark `data.bin` and `data.mrk4` | `305106d38582ed51f455ebf5e77828bd1248a06d579f2a531878d1e06b61ca14`, `9d87d4a10b2b762f3d43805a5e23132fb1dac0cd7db2e3d37916a7a81f4289be` |
| 32-mark `data.bin` and `data.mrk4` | `6a87432aac25790f89f13c86500db7856edb559dfa607b2951521b334e6aecee`, `20453336e069311e37941ee087aa1602ac638b634547aa2763f5289b1e76a88a` |
| Ordered RowBinary for both layouts | `16402f3ea8ad48f484ff06a3a48a82e6be9e0aa9b83646d79a4ca75b470ef769` |
| Loaded cohort, log-off replication, and equal-heap diagnostic | `3d69c7bd448235ba61444500b3708af05986ae0d38f88bc735a1f353c4dac0f2`, `676ba19eef642ac6eb795f4cf9c143dad8aca9922cdfd81dd802a72e457511c6`, `f17e0c1ab545c87f5b6bc8403cc804b78936db81de0fc11941049894adefd012` |
| Logged reader probes before and after replication | `eb4d906dfeb7352a47a55bcefee51303cbe7d0e0024e3ace4a0401a288c3ebb6`, `19fd86f9abd30c87d25ec962712bd2831d1d0c589da3582feb5b271bd59218f6` |

#### Owned snapshot for Compact event views

Both fixtures have complete selected frames. Each positive mark has one
key frame and one or two complete adjacent event frames. An instrumented
prototype replaced per-mark live reads with a checked owned image. A
32-mark scan went from 64 `data.bin` opens to zero after capture. Each
snapshot scan charged 480 records and 628,062 decoded and result bytes.
No partial-frame decoder buffer grew. The four-mark scan used 60 records
and the same decoded and result byte counts.

The prototype ran four order-balanced blocks of 16 groups per arm and
layout, with five serial scans per admitted group. All 1,280 scored outputs
matched the 436,913-byte native oracle. The 32-mark repeat p50/p95 fell
from 2.492 / 2.742 to 1.079 / 1.273 ms. Four marks went from 1.084 /
1.288 to 0.934 / 1.091 ms. This timer included creation of the per-scan
image. The prototype initialized the decode workspace outside the timer.
The observation SHA-256 is
`623018315c223643d43532c9c3d101e5932b4de70e750b914a3ac412567006f8`.

The production replay uses `TypedPartTable#with_compact_event_snapshot`
and the live `scan_typed_event_views` on the same Apple M2 Max. Both arms
share one admitted MRK4 context per exact pair and use the same buffered
RowBinary encoder. Crystal 1.22.3 with LLVM 23.1.6 builds in Release with
`-Dpreview_mt -Dexecution_context`. Event scans have one reader and Boehm
enabled. The scan timer includes image and workspace creation, validation,
decoding, and ordered serialization. Fresh totals add table admission,
snapshot capture where applicable, and session cleanup to the first scan.
The separate five-scan groups reuse one table and, where applicable, one
owned capture. Repeat measurements exclude scan zero in those groups.

The official full ClickHouse 26.12.1.1495 executable reads the matched
native parts and reports buffered server elapsed time for ordered SQL and
RowBinary. Both arms check touched-frame checksums. Read caches and scored
query logging are off in ClickHouse. Pre- and post-run native witnesses
confirm one or four positive reader threads, 8,192 read rows, four or 32
selected marks, and 12 or 64 decoded frames, respectively. Every witness
reports 628,062 decoded bytes. Both layouts pass `CHECK TABLE` before and
after the run. All 13 active and copied files in each part match the same
manifest before and after. These timings compare the same output and
mark selection with separate library and SQL execution boundaries. A
direct `readRows` comparison for the nested pair remains open.

Seed `20261204` rotates the four Crystal group types through four blocks
per layout, with three warmup groups and 24 scored groups per block. Each
native cell has 96 scored queries. All 2,304 scored Crystal outputs and
384 scored native outputs match the same 436,913-byte RowBinary hash.
The table uses the ordinary median and nearest-rank p95 in milliseconds.

| Positive marks | Crystal live repeat p50 / p95 | Crystal snapshot repeat p50 / p95 | ClickHouse SQL W1 p50 / p95 | ClickHouse SQL W4 p50 / p95 |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 1.122 / 1.378 | 0.952 / 1.049 | 1.194 / 1.490 | 1.074 / 1.404 |
| 32 | 2.072 / 2.358 | 1.126 / 1.281 | 1.368 / 1.977 | 1.158 / 1.561 |

| Positive marks | Fresh live total p50 / p95 | Fresh snapshot total p50 / p95 | Five live scans with one admission p50 / p95 | Five snapshot scans with one capture p50 / p95 |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 1.444 / 1.769 | 1.617 / 1.937 | 6.123 / 6.898 | 5.334 / 5.798 |
| 32 | 2.375 / 3.029 | 1.867 / 2.149 | 10.716 / 12.169 | 6.277 / 6.912 |

On 32 marks, repeat p50 falls 45.7% from live and median Boehm allocation
falls 19.8%, from 1,262,536 to 1,013,160 bytes. The snapshot p50 is 17.7%
below the one-reader native SQL median and 2.8% below the four-reader
median in this campaign. The 356,247-byte capture costs 0.310 / 0.415 ms
p50/p95 in the fresh arm. At four marks the 325,628-byte capture costs
0.268 / 0.361 ms. It raises first-use p50 by 12.0%, with the first-use
comparison favoring the live path in each block. Five-scan p50 favors
the snapshot in each block on both layouts. Repeated four-mark allocations
fall from 692,176 to 635,936 bytes.

The focused Release verification passes 71 examples with execution
contexts and 62 in the single-threaded build. The snapshot lifetime guards
reject a changed same-size source before capture and expose only the healthy
prefix on a late frame-checksum error. After capture, live-source changes
leave the captured result intact. A callback error allows a fresh scan with
reset transport credits in the same session.

| Production replay evidence | SHA-256 |
| --- | --- |
| Sample groups and pre/post reader witnesses | `6b45bf8f7e9d3ad9e7b2e0429a61a7e600eb863e7958115e81d9a85defc0eeeb` |
| Logged native mark and frame counters | `fdf2cdc8e71bdbb6d2ff975b15768983c74d38209b368783f9d38f060a01cf9d` |
| Crystal worker source and executable | `5ff3f8927771b06930876139c9fd3dbc56d09a0dc79ecc1c4aefa33fa0e9882c`, `263e8cd7bdd2646d7ed301b4093a20cc996a99535d4e42f01eff858e997bbed5` |
| Production `src/` tree | `b89266db99d13daf3655698cb16357ccc0f8c06d6ea0920e81b0a27cdd9a7fe6` |

#### Compact event baseline on ClickHouse 26.12.1.1524

Revision `70a8f44` uses one reader for both Crystal event routes. The live
timer starts after opening the selected table and includes ordered RowBinary
serialization. The repeat snapshot timer starts after capture and warmup.
ClickHouse reports buffered server elapsed time for `SELECT id, events
ORDER BY id FORMAT RowBinary` with checksums enabled and the decoded cache
disabled. These measurements include each engine's output path. A matching
nested `readRows` storage-only comparison remains open.

Both layouts have 8,192 rows. The physical `data.bin` and `data.mrk4`
match the fixtures above. Pre- and post-run witnesses confirm one and four
active ClickHouse readers, four or 32 selected positive marks, and 12 or 64
decoded frames, respectively. Each witness reads 628,062 decompressed bytes.
Both `CHECK TABLE` runs pass and all 13 part files retain their hashes.
Each latency cell contains 400 scored observations across eight blocks with
each of two seeds, with default Boehm settings. Every result matches the
436,913-byte native RowBinary oracle.

| Positive marks | Crystal live W1 p50 / p95 (ms) | Crystal snapshot W1 p50 / p95 (ms) | ClickHouse SQL W1 p50 / p95 (ms) | ClickHouse SQL W4 p50 / p95 (ms) |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 1.100 / 1.189 | 0.892 / 0.992 | 0.977 / 1.051 | 0.788 / 0.874 |
| 32 | 2.466 / 3.441 | 1.114 / 1.331 | 1.327 / 1.614 | 1.011 / 1.282 |

The live open and scan together take 1.688 / 1.975 ms at four marks and
3.227 / 4.323 ms at 32 marks. Live median Boehm allocation is 693,080
and 1,264,328 bytes. The warm snapshot uses 636,480 and 1,011,712 bytes.

The live route opens the current source independently for the key and event
lanes. A macOS probe with an unprivileged user kept an open descriptor,
removed file permissions with `chmod 000`, and confirmed that no-follow
`stat` and reading the old descriptor still succeeded. A fresh read-only
open failed. This rules out using descriptor identity and file geometry to
replace the second live open while preserving current source errors. The
owned snapshot provides a separate source lifetime for repeated scans.

| Replay evidence | SHA-256 |
| --- | --- |
| Official ClickHouse executable, build `B131F14A62F13FAEB35675E5733344A6` | `a9cd00490a8ac08f9400d9a3eac0f2a20229cc80d41a6d35bde419994cc0a055` |
| Crystal runner and Release executable | `a5c8c0d06538f70940511c3a16261ac83ecfb2041f9162f4e65402c2ec5be835`, `95d400cc4b984536a5874dcae774a4f10af2db59a7ce8986c10d7ccc911d99da` |
| Sample groups at four and 32 marks | `998f09ebf31b73faff41e28c4882d753a406c02849e7bf0885846dd5defbf123`, `1a046656903d7da0cf8693d6a04eb9065c2e42d57622aa877323111b13683520` |

##### Static role roster trial

The exact event decoder reconstructs a `BinaryBulkTypePlan` and its sorted
lane names for every selected mark. The trial substitutes a fixed tuple of
role names once the decoder has validated the exact declaration. It keeps
descriptor traversal, role membership and grid checks, codec budget
charges, workspace accounting, and the physical checksum path. The
direct-mark suite verifies both String profiles. A separate probe rejects
a renamed role, an extra role, and a size-stream profile mismatch.

The same fixtures and byte oracle ran under six balanced arms in 24 blocks
across two seeds, with 600 observations per cell and default Boehm. The
part manifests, `CHECK TABLE`, and reader witnesses pass before and after
timing. The Crystal routes use one reader and report scan time without
open or snapshot capture. ClickHouse SQL includes its output pipeline.

| Positive marks | Route | Crystal stock p50 / p95 (ms) | Static roster p50 / p95 (ms) | Lower trial block median |
| ---: | --- | ---: | ---: | ---: |
| 4 | Live | 1.031 / 1.138 | 1.022 / 1.116 | 15 / 24 |
| 4 | Snapshot | 0.876 / 0.959 | 0.872 / 0.955 | 14 / 24 |
| 32 | Live | 2.125 / 2.437 | 2.122 / 2.464 | 12 / 24 |
| 32 | Snapshot | 1.046 / 1.136 | 1.037 / 1.131 | 15 / 24 |

The paired ClickHouse SQL controls take 0.900 / 1.080 ms at one reader
and 0.735 / 0.847 at four readers with four marks. At 32 marks they take
1.005 / 1.188 and 0.797 / 0.934 ms. The 32-mark trial saves 26,496 median
Boehm bytes in the live path and 26,960 in the warm snapshot. Its live
median gains 0.003 ms and p95 increases by 0.027 ms. Keep the generated
roster while investigating costs with a larger latency contribution.

| Replay evidence | SHA-256 |
| --- | --- |
| Trial source and Release executable | `7e9a68ad13aba7a58ebacd9cd36b3049abffc6e36f7b437995808c34cb4bccae`, `c97184c6e165fecc176b3a6ef30c7c1c75bf11f37f03d3d51832e9e9c98f9c3d` |
| Six-arm samples at four and 32 marks | `7ca13ff3586abf13e8972f930f12553a7fb4404b38e1d334a59e1804e99b8ebc`, `3c5bdef95f90de7d93860592b2798cd23685074f06a6ddf60476259bffd447f7` |

##### LZ4 repeat fill transfer check

The event scanner shares the LZ4 decoder with the
[eight-byte repeat fill](PARALLEL_TYPED_SCAN_FRONTIER.md#eight-byte-lz4-matches-at-distance-one).
A separate six-arm replay uses the
original Crystal event program, the same four- and 32-mark parts, and
600 observations per cell with default Boehm. The Crystal scans use one
reader. ClickHouse SQL includes its output pipeline with checksum checks
and the decoded cache off. All output matches the 436,913-byte oracle.
Before and after timing, manifests, `CHECK TABLE`, and native reader and
frame witnesses pass.

| Marks | Route | Crystal stock p50 / p95 (ms) | Crystal fill p50 / p95 (ms) | ClickHouse W1 p50 / p95 (ms) | ClickHouse W4 p50 / p95 (ms) |
| ---: | --- | ---: | ---: | ---: | ---: |
| 4 | Live | 1.025 / 1.133 | 1.023 / 1.136 | 0.945 / 1.004 | 0.756 / 0.830 |
| 4 | Snapshot | 0.867 / 0.953 | 0.876 / 0.946 | 0.945 / 1.004 | 0.756 / 0.830 |
| 32 | Live | 2.100 / 2.378 | 2.108 / 2.412 | 1.060 / 1.112 | 0.806 / 0.860 |
| 32 | Snapshot | 1.052 / 1.139 | 1.047 / 1.135 | 1.060 / 1.112 | 0.806 / 0.860 |

Live p50 changes sign between seeds on both parts, with 11 of 24 lower
trial block medians each. At 32 marks the event live route remains about
twice native one-reader p50 while the snapshot p50 is comparable. The
fill executable has SHA-256
`56662d13f13d0cadfaa3cfa7ee65037edecabe8f6c60b23e86ed2f433e9ddcbf`.
The four- and 32-mark sample tables have SHA-256
`ae94d9b68dde48cf97461bda003cd7e24eddaac9e7a93d84993927e542b78b84` and
`eb240210bf269ab467b63bb391ba8fd24d9fa80aabd4e31182ae0a3e916ea23e`.

##### Checked word loads for Compact event lanes

The exact event decoder used eight individually checked byte reads to
load each `UInt64` after an extent check. This reached the traversal and
preflight loops for tuple counts, tuple values, and String lengths. One
extent check followed by Crystal's little-endian decoder supports unaligned
lanes with the existing truncation error. The Release ARM64 build emits a
single `ldr` for the tuple value and one for the String size. The bulk
normalizer's separate `sum_u64_values` loop already used a word load.

The focused tests check every byte alignment, the last complete word of a
lane, truncation, and negative offsets. The threaded and serial Release
suites cover both String profiles and callback lifetimes. A separate probe
corrupts the checksum of a late frame in a captured snapshot, observes the
healthy prefix, restores the bytes, and retries successfully.

The 26.12.1.1532 replay uses two native LZ4 parts with the same 8,192 rows
and 19,115 event tuples at four and 32 positive marks. Each reader opens
the native active part directory. Every sample emits the same 436,913
RowBinary bytes, with SHA-256
`16402f3ea8ad48f484ff06a3a48a82e6be9e0aa9b83646d79a4ca75b470ef769`.
The native witness queries read 12 or 64 compressed frames, respectively,
with 628,062 decoded bytes, `checksum_on_read=1`, and one or four readers
with positive row counts. `CHECK TABLE` and the part manifests match
before and after timing.

The `3202e86` baseline and the word-load variant use Crystal 1.22.3
`--release --no-debug --single-module --threads 2 -Dpreview_mt
-Dexecution_context` with Boehm enabled and one scan reader. Both time
the scan and buffered RowBinary. Live table open and lexical snapshot
admission are separate. ClickHouse times buffered ordered SQL and
RowBinary via `X-ClickHouse-Summary`, with the decoded cache off and
parallel read ordering optimization disabled. A 4 MiB HTTP buffer holds
the entire response in memory. Eight shuffled blocks across two seeds
give 400 scores per cell after two warmups per arm per block.

| Marks | Route | Crystal stock p50 / p95 (ms) | Word load p50 / p95 (ms) | ClickHouse W1 p50 / p95 (ms) | ClickHouse W4 p50 / p95 (ms) | Lower word-load block median |
| ---: | --- | ---: | ---: | ---: | ---: | ---: |
| 4 | Live | 1.044 / 1.161 | 0.903 / 1.018 | 0.903 / 1.106 | 0.728 / 0.834 | 8 / 8 |
| 4 | Snapshot | 0.895 / 0.983 | 0.750 / 0.848 | 0.903 / 1.106 | 0.728 / 0.834 | 8 / 8 |
| 32 | Live | 2.168 / 2.421 | 2.087 / 2.404 | 0.987 / 1.202 | 0.848 / 1.102 | 7 / 8 |
| 32 | Snapshot | 1.242 / 1.379 | 1.108 / 1.222 | 0.987 / 1.202 | 0.848 / 1.102 | 8 / 8 |

Median Boehm bytes are effectively flat. At 32 marks they change from
1,181,128 to 1,181,728 on live scans and from 1,012,272 to 1,012,040 on
warm snapshots. The corresponding total collections across 400 scores
are 525 to 545 and 753 to 754. With table open, the word-load live p50/p95
is 1.455 / 1.716 ms at four marks and 2.690 / 3.079 ms at 32 marks. The
32-mark stock live p95 including open is 3.049 ms. Word-load snapshot
open and capture take 1.070 and 1.225 ms at the median of the block setups.
The single measured first scan with open and capture takes 1.619 ms at
four marks and 2.322 ms at 32 marks.

ClickHouse reports build ID `3766CCC05DEF3883BC298EE45E16A831`.

| Replay evidence | SHA-256 |
| --- | --- |
| ClickHouse macOS ARM64 executable | `505c31cbb0e89b788150fc97d046c494a1f52a842186ae633a7fddf4837dd984` |
| Stock and trial Crystal executables | `00dabea567f35173365eb1fb678fdb8e6db6933d966ef3d919d74ac5f329da7b`, `f5a386287150ad3d3ed8217cdb8d8a8f4c31e4a93e2b18bbe6b12b90f72a8870` |
| Four-mark `data.bin` and `data.mrk4` | `d92029c69466d8bfc75f4f7a4300386369cb836ba594ced17f1569883ce91b82`, `021edfda6c7b576917e0bb263dc0e4c6ae6715cce69fff063b20e688b388db5a` |
| 32-mark `data.bin` and `data.mrk4` | `ed19050d76454c30990439ecfd0ecf761e9d46bb0138c9282c8718abbdf634bc`, `a5a460209d7b57aa981200ed4e4651468c6873880eac55ed21b5068b72574ee4` |
| Samples and randomized order | `cf2640fbbe45da867303719fc4e0933a1d4021cd3bb5f2b1ce01afef5cf389c8`, `0e118725d5b6b7c50a2871a3c0c08bf26ee4cb956783cf6a3ecfc0ac6ce003c7` |

##### Decoded frame reuse within a Compact event snapshot

After its first checked read, an explicit event snapshot may reuse a
read-only slice of a complete LZ4 or ZSTD event frame. Each hit checks
the compressed frame against both its current checksum and the first
decode's fingerprint. It still reserves the same transport credits,
normalizes the four MRK4 lanes, and validates the view before delivering
the mark. The key is read on each scan. The cache is limited to 256 KiB
per frame and 4 MiB per session, including its index. The existing
64 MiB logical mark workspace limit also covers the retained readers,
compressed snapshot, and worst one-mark key and event workspace. The
ordinary snapshot path handles marks and sessions that exceed these bounds.

The paired baseline is `6b9d41e`. The 4- and 32-mark parts and RowBinary
oracle are the same as in the word-load replay. The independent 64-mark
layout has the same 8,192 rows, 19,115 tuples, and 436,913 output bytes.
The three layouts read 12, 64, and 128 LZ4 frames, respectively, for
628,062 decoded bytes each. All four-mark event intervals span multiple
frames and skip the cache. The 32- and 64-mark layouts have one eligible
frame per event interval, retaining 562,526 decoded payload bytes each.

The Crystal release build uses one reader with Boehm enabled. The timed
scan includes buffered RowBinary. Byte equality is checked after each
sample. ClickHouse 26.12.1.1532 runs buffered `ORDER BY id` SQL and
RowBinary with the same 4 MiB HTTP buffer and `checksum_on_read=1`.
Both native read-in-order optimizations are enabled for this replay.
Eight paired blocks across two seeds give 400 scored scans per cell
after two warmups per arm per block. Native query and thread logs confirm
the selected marks and exactly one or four readers with positive row
counts. The four-reader cells each read 2,048 rows per reader. Native
part file sizes and digests and `CHECK TABLE` agree before and after timing.

| Marks | Snapshot baseline p50 / p95 (ms) | Frame reuse p50 / p95 (ms) | ClickHouse W1 p50 / p95 (ms) | ClickHouse W4 p50 / p95 (ms) | Baseline → trial Boehm bytes per scan | Collections across 400 scans |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 0.740 / 0.807 | 0.739 / 0.810 | 0.952 / 1.060 | 0.766 / 0.840 | 636,072 → 635,792 | 400 → 400 |
| 32 | 1.102 / 1.212 | 0.689 / 0.795 | 1.042 / 1.122 | 0.803 / 0.869 | 1,011,888 → 449,032 | 755 → 251 |
| 64 | 1.476 / 1.619 | 0.933 / 1.158 | 1.148 / 1.211 | 0.842 / 0.942 | 1,457,200 → 895,024 | 1,094 → 549 |

The table uses native `use_uncompressed_cache=0`. At 32 marks, frame reuse
cuts snapshot p50 by 37.5%, p95 by 34.4%, and median Boehm bytes by 55.6%.
At 64 marks it cuts p50 by 36.8% and p95 by 28.4%. Both layouts improve
p50 in all eight paired blocks. The 64-mark snapshot is 18.8% below
one-reader native p50 and 10.8% above four-reader native p50. Its p95 is
23.0% above the four-reader reference. The live control remains around
0.895, 2.040, and 3.528 ms p50 with 4, 32, and 64 marks. The native
timers include the SQL pipeline. A matching storage-only `readRows`
comparison for this event shape is still open.

With ClickHouse's uncompressed cache warm, the native log shows 12 or 64
hits, zero misses, and zero compressed frames read. This route also skips
the compressed-frame checksum on a hit. At four marks the Crystal snapshot
is 0.747 / 0.815 ms versus 0.830 / 0.967 ms (W1) and 0.737 / 0.816 ms (W4).
At 32 marks it is 0.662 / 0.788 ms versus 0.916 / 0.990 ms (W1) and
0.776 / 0.867 ms (W4). Crystal checks the captured compressed frames in
both campaigns.

First scan and setup were measured in 24 fresh process pairs per layout,
with no scan warmup. Candidate setup (open and capture) p50/p95 is
1.012 / 1.446 ms at four marks and 0.972 / 1.202 ms at 32 marks. Including
setup and the first scan, the baseline and candidate take 1.631 / 2.015 ms
and 1.661 / 2.132 ms at four marks, and 2.277 / 2.598 ms and
2.051 / 2.283 ms at 32 marks. Crystal's repeated-scan lead is a result
within a reused session.

The focused guards exercise an oversized complete frame beside a cached
small mark and a late checksum failure before callback. A separate probe
alters a captured native LZ4 payload, computes a valid checksum for it,
and proves that both selection orders reject the new fingerprint after
exactly 31 healthy marks and allow a restored retry. The near-cap probe
uses a writer-legal 4,096-byte column name and injects a retained-reader
charge to exercise the 64 MiB decision. It rejects optional cache
admission while the original one-mark snapshot remains readable. A native
part with column-level `CODEC(ZSTD(1))` and the admitted LZ4 default
metadata passes `CHECK TABLE` and cold and warm RowBinary equality.

| Replay evidence | SHA-256 |
| --- | --- |
| Candidate Crystal executable | `ab4d8defeee45a7d37f227258d1a59849eb6c7b8a0c25ea3749fe18941cdbd8f` |
| 64-mark `data.bin` and `data.mrk4` | `03eba22235ec30c5e1044fe36bae6659d612c8225a4ae2edc20db4aab6d6ebf5`, `2d2fe51ea28aa0c44db53edaa902dee73410e5adba1f4b70e5ecde11825153f5` |
| Native cache-off samples and order | `2b097cd02298ac8c8a6de49c9da2d3ae7940772640d3d4e3954b41d156d4ef10`, `9b482049a46bfce7acb04c5456aeaaaedcac48978f452ebf308dd22e8447fe82` |
| Native warm-cache samples and order | `dcb4d66c103e408394d66901d235e8eb41a33d32a98e5936002d8384c4b2220b`, `d45d9b67254419abeb3ae7638cb696ddb25052355e2f4b0913df713165b60864` |
| 64-mark holdout samples and order | `e694e45aeb974cc18a6c5069b1d7cc97c4a510a7891303cdae0519432331c618`, `44b7a31e3fd4fd20e7f8860cbba331f97012744e1b4230140d9f4b5565e416b0` |
| First-scan samples | `8941d08a7887d351da165f0a0a5f07d4bd49e5a6f22eb44ae6b23a41e6b32844` |

##### Phase profile of the 64-mark event snapshot

A diagnostic Release build of `4978c7d` timed the same 64-mark part after
warming the snapshot, with Boehm enabled. Each scan matched all 436,913
RowBinary bytes over 64 callbacks, 8,192 rows, and 19,115 tuples. The full
profile recorded 64 event range-cache hits, 128 frame checksum checks,
and 64 LZ4 decodes of key frames per scan.

| Stage | Median per scan (µs) |
| --- | ---: |
| Authenticated event window | 41 |
| Event normalization and parent grid validation | 523 |
| Typed event view preparation | 72 |
| View traversal and buffered RowBinary emission | 284 |

The full profile has 30 samples and a 1.000 ms scan median. All frame
checksum checks together took 29 µs, within the event and key reads. A
replay with additional hooks measured a 1.547 ms scan median versus
1.126 ms in its uninstrumented control. Normalization accounted for
about half of time in both profiles. Use the phase measurements for
prioritization and the replay above for the ClickHouse comparison.

A separate 20-sample-per-arm check timed only the key read and its LZ4
decode. Key reads took 40 µs, including 24 µs of LZ4. Whole scan p50/p95
was 1.011 / 1.364 ms with these timers and 1.008 / 1.265 ms in the
uninstrumented control. The remaining reader work is concentrated in
normalization, which constructs recursive plans, lane builders, and
stream and offset containers on every mark.

##### Direct authenticated lanes for Compact event views

For the ordinary Compact MRK4 `Array(Tuple(a UInt64, b String))` profile
with a separate String size stream, the reader binds four callback slots
at admission. The per-mark path borrows read-only slices from the detached
physical window and validates the size, value, String size, and String
payload extents in serializer order. It passes the bounded tuple and
String byte counts to the shared typed view publisher. This removes the
generic per-mark role plan, lane builders, and offset grids while keeping
the same codec charges, logical workspace checks, and authenticated reads.
The window owns the bytes through the callback. Owned scans and other
physical layouts keep their existing readers.

The Release differential with `b338d0d` matched 2,008 outcomes across
live and snapshot reads in both column orders. It includes correctly
resealed malformed frames, domain and workspace limits, observer faults,
and a last-moment budget charge at publication. A separate test checks a
resealed extra String byte in the second granule and requires both modes
to deliver only the first granule. The partial-frame test retains String
bytes through a nested scan and GC, then checks that the outer view
expires at the end of its callback. The focused suites passed 147 Release
examples with execution contexts and 57 with `-Dwithout_mt`.

The paired replay uses Crystal 1.22.3 (LLVM 23.1.6) in Release with
default Boehm on an Apple M2 Max. Each arm reads the same live part as
ClickHouse 26.12.1.1535. The 4-, 32-, and 64-mark layouts reproduce the
preceding replay's compressed data and marks byte for byte. Each has
8,192 rows, 19,115 tuples, and a 436,913-byte ordered RowBinary oracle.
Crystal times one serial scan plus writes to a reused, preallocated
RowBinary buffer. It checks the result after every sample. Each live
sample opens a fresh table before the timer so the retained reader's
cumulative file credits start clean. A snapshot opens and captures once
per block, then reuses that session for the first scan, warmups, and
timed repeats. Admission and first scan have separate receipts.

ClickHouse times ordered SQL and its buffered RowBinary output using
the server's `elapsed_ns` with `wait_end_of_query=1` and a 4 MiB HTTP
buffer. Both read-in-order settings and `checksum_on_read=1` are enabled.
The primary replay disables the native uncompressed cache. The 32- and
64-mark Crystal snapshots can reuse decoded event frames while checking
their compressed checksums and fingerprints on hits. The four-mark
layout has multi-frame event intervals and uses no decoded event cache.
`CHECK TABLE` and part hashes agree before and after timing. Untimed
native query and thread logs witness the exact marks, 12/64/128 frames,
628,062 decoded bytes per layout, and one or four readers with positive
row counts. Eight shuffled blocks over seeds 31 and 47 give 400 measured
scans per cell after two warmups per arm per block. Percentiles use
nearest rank.

| Marks | Crystal route | Baseline p50 / p95 (ms) | Direct lanes p50 / p95 (ms) | ClickHouse W1 (ms) | ClickHouse W4 (ms) | Boehm bytes per scan | Collections across 400 scans |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | Live | 0.951 / 1.081 | 0.916 / 1.029 | 0.972 / 1.223 | 0.758 / 0.985 | 689,296 → 643,136 | 358 → 345 |
| 4 | Warm snapshot | 0.795 / 0.882 | 0.752 / 0.849 | 0.972 / 1.223 | 0.758 / 0.985 | 637,072 → 587,552 | 400 → 398 |
| 32 | Live | 2.169 / 2.595 | 1.917 / 2.174 | 1.075 / 1.299 | 0.806 / 0.972 | 1,181,568 → 796,864 | 541 → 429 |
| 32 | Warm snapshot | 0.714 / 0.880 | 0.400 / 0.628 | 1.075 / 1.299 | 0.806 / 0.972 | 449,688 → 65,184 | 207 → 27 |
| 64 | Live | 3.683 / 4.059 | 3.273 / 3.597 | 1.117 / 1.307 | 0.813 / 0.978 | 1,915,216 → 1,144,880 | 810 → 769 |
| 64 | Warm snapshot | 1.010 / 1.268 | 0.438 / 0.691 | 1.117 / 1.307 | 0.813 / 0.978 | 894,936 → 126,032 | 554 → 88 |

Both percentiles improve in all eight paired blocks for all Crystal
routes and layouts. The 64-mark warm snapshot cuts p50 by 56.6%, p95 by
45.5%, and median allocated bytes by 85.9%. Relative to the four-reader
native cache-off query, its p50 and p95 are 46.1% and 29.3% lower. The
four-mark warm snapshot is within 0.8% at pooled p50 and changes sign
between seeds against that reference. The 64-mark live p50 is 2.93× the
one-reader and 4.03× the four-reader native p50. It still opens and
validates current descriptors for both the key and events on each mark.
A matching nested storage-only `readRows` comparison remains open.

| Marks | Live admission p50 / p95 (ms) | Live admission + scan p50 / p95 (ms) | Snapshot admission + capture + first scan p50 / p95 (ms) |
| ---: | ---: | ---: | ---: |
| 4 | 0.650 / 0.772 | 1.533 / 1.754 | 2.266 / 2.304 |
| 32 | 0.674 / 0.816 | 2.576 / 2.827 | 2.345 / 2.507 |
| 64 | 0.699 / 0.838 | 3.950 / 4.330 | 2.228 / 2.414 |

The live totals sum admission and scan for each measured sample. The
snapshot totals use eight unwarmed first scans after capture per layout.

The second replay primes ClickHouse's 16 MiB uncompressed cache for
each 32- and 64-mark block. It uses the same candidate binary and
byte-identical native parts. Sixteen cold primes read 64 or 128 frames
and decode 628,062 bytes each. Sixty-four native witnesses before and
after the scored cells report 64 or 128 cache hits, zero compressed
frames or bytes read, and one or four readers with positive row counts.
ClickHouse keeps `checksum_on_read=1` throughout. On a cache hit it
serves decoded bytes without reading or checksumming the compressed
frame again. Crystal still checks the compressed checksum and the
first-decode fingerprint before reusing a decoded event frame.

| Marks | Crystal warm snapshot p50 / p95 (ms) | ClickHouse warm cache W1 (ms) | ClickHouse warm cache W4 (ms) | Crystal p50 / p95 reduction vs W4 |
| ---: | ---: | ---: | ---: | ---: |
| 32 | 0.373 / 0.568 | 0.863 / 0.976 | 0.694 / 0.781 | 46.2% / 27.3% |
| 64 | 0.408 / 0.648 | 0.927 / 1.055 | 0.723 / 0.827 | 43.5% / 21.6% |

All 2,400 scored results match the exact RowBinary oracle. Both Crystal
percentiles are lower than the corresponding native percentiles in
all eight blocks on both layouts. The first Crystal snapshot reads
including admission and capture take 2.305 / 2.424 ms on 32 marks and
2.199 / 2.308 ms on 64 marks. This comparison measures buffered SQL
with a warm native cache against repeated scans inside a Crystal
snapshot. A cold or live scan has a different cost.

| Replay evidence | SHA-256 |
| --- | --- |
| ClickHouse 26.12.1.1535 executable, build `FCA6A84367F03A0CA1C8B03D145F1E33` | `2ced719566dcf47a4d285947db5b7a75ef5947fc57e57d908be812891e332e48` |
| Baseline and candidate Crystal executables | `b3754ed0029db495e84fbfa9ce83cd0eeaa4b04205120c7e2974ed621941c007`, `693c9fb5c5a0e7686c06bd70f29a97754e12eabb51b079771e39f5284ddde2b8` |
| Production diff against `b338d0d` | `d72a2302495533bf73985ce5c223430309322ff3b3545eb020bb78b6d03604fd` |
| Candidate source tree (sorted paths, NUL, big-endian UInt64 file length, bytes) | `b0bff80c7c1f41110b1c3eb43156b96f3717f99ec2b5d5a7905fd8816813c7d6` |
| RowBinary oracle | `16402f3ea8ad48f484ff06a3a48a82e6be9e0aa9b83646d79a4ca75b470ef769` |
| Cache-off samples and paired order | `635301a8e7ffe9e3b573469685dcefbdf760caa3771a7407204237ec372f7619`, `32cddd09801a98d7a0dfd4b2e7a3da9d380ae79ed0671188c2883dd767ba16b7` |
| Native cache-off mark and reader witnesses | `cee962963adb40b4c83c907780de729e0483c50bd9ae1f0f1199bb211a4e5b49` |
| Warm-cache samples and paired order | `258277e6a11798689012697b02976bd2a1b2cc6f659027153b8d573b664ccb50`, `df51d7971a5d378045f52c8c0714fb48298794f359b4360261cfe1836b5935a1` |
| Native warm-cache witnesses | `d412902ab15f045df05d74af412d625fb1a9e134fcc41a5fdbcd4ba0affed45f` |
| Matched Release differential transcript | `35b9533bfe27c68d88a73b4ed3f2a9c06e86a7f7310d1ef5d5cc866e155b0817` |

##### Fresh Compact scalar reads with one full-frame descriptor

A fresh scalar range read checks and charges every frame header in file
order. When the range exactly matches a complete LZ4 or ZSTD frame, the
reader keeps only that frame's geometry and decodes it into the detached
result after checking its checksum. A partial, empty, multi-frame, or
MULTIPLE interval uses the full index built after the same header pass.
Expected-index reads retain their existing geometry checks. The fresh
file open and file-byte charge occur at the same boundaries.

The Release differential against `2c42a01` matches all 1,731 scalar
transport outcomes and 2,008 event-reader outcomes. It verifies result
bytes, budget charges, and the delivered prefix, including a malformed
late header competing with a selected-frame checksum failure, record
and byte limits, and valid same-size geometry changes through a retained
mapping. The focused suites pass 144 Release examples with execution
contexts and 83 with `-Dwithout_mt`.

The paired replay keeps the same 8,192 rows, 436,913 RowBinary bytes,
and three part layouts as the preceding section. The native comparator
is checksum-enabled ordered SQL on ClickHouse 26.12.1.1535, with its
decoded cache off. The untimed reader receipts confirm 4, 32, or 64
selected marks, 12, 64, or 128 compressed frames, and one or four active
readers. Crystal uses one reader with default Boehm. The scan timer
includes buffered RowBinary, and fresh table admission is measured
separately. Eight shuffled blocks over seeds 31 and 47 give 400 scored
scans per cell. Every output matches the oracle, and the part manifests
and native `CHECK TABLE` agree before and after the campaign.

| Marks | Crystal before p50 / p95 (ms) | Crystal one descriptor (ms) | ClickHouse W1 (ms) | ClickHouse W4 (ms) | Boehm bytes per scan | Collections across 400 scans |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 0.880 / 0.955 | 0.878 / 0.961 | 0.914 / 1.002 | 0.722 / 0.772 | 642,696 → 641,088 | 354 → 339 |
| 32 | 1.807 / 2.011 | 1.746 / 1.973 | 0.998 / 1.101 | 0.760 / 0.812 | 796,048 → 712,496 | 402 → 307 |
| 64 | 3.159 / 3.438 | 2.831 / 3.099 | 1.079 / 1.157 | 0.785 / 0.845 | 1,144,712 → 812,840 | 801 → 414 |

At 64 marks, both percentiles improve in all eight paired blocks. Pooled
p50 and p95 fall 10.4% and 9.9%, and median allocated bytes fall 29.0%.
At 32 marks the pooled median falls 3.4%. Its p95 improvement varies by
seed. The four-mark control has a flat median and its pooled p95 rises
0.7%, with opposite directions across seeds. The 64-mark live scan
including fresh admission takes 3.473 / 3.754 ms, down from
3.814 / 4.082 ms. Its scan-only p50 remains 2.63× the one-reader
ClickHouse p50 and 3.60× the four-reader p50. The two routes here are
Crystal live scan with buffered RowBinary and ClickHouse buffered SQL.
The snapshot timings above come from a separate campaign.

| Replay evidence | SHA-256 |
| --- | --- |
| Candidate executable and sorted source tree | `264cddca2ecfd4d5466dc6c2530d7d9794df464e81fbac05c1c63497a2eea7ed`, `a11ce49ca9bcea5e4b4536227b470b1290fd37a60bfea65840a123d0a9e0d57e` |
| Production diff against `2c42a01` | `e353c12552506632fc13ebd002c7a3ede8a8df557dfce629d783b5da58679266` |
| Scored sample log and paired order | `e66bb59425e4c8ddd040a27c82b802d40595d940bf25b889fcce37d6a049f656`, `d3ea0c138ba01bd1dda77d274a9142ddc95bc974f023b18c6ce883bc881a08ae` |
| Native mark and reader witnesses | `cb80f54ad5f1df1a5fb33987c75af668b4f98b02be947c42fd8c5c5ff967f79d` |
| Transport and integrated event differential transcripts | `d347fb377afe375f417e989eaf5d01afad4486098ec858b7c516ddaf511e889f`, `35b9533bfe27c68d88a73b4ed3f2a9c06e86a7f7310d1ef5d5cc866e155b0817` |

### Small metadata fingerprints in filtered Compact JSON

An instrumented `79c145c` replay made 49 metadata file fingerprint reads
per scan across preparation and ordered batch delivery. At one and four
workers, these took about 1.03 and 1.04 ms at the median. The metadata
checks accounted for about 74% of the recorded delivery validation time.

On Unix, the Advanced JSON plan now reads regular metadata files of 1–4,096
bytes into a bounded stack buffer. A single no-follow path lookup rejects
symlinks, and an open-descriptor check confirms the file type and size.
Each check still reads the current file and computes its full CityHash.
Larger files use the bounded mmap path. Revalidation runs at the same
preparation and delivery boundaries. The callback regression edits
`count.txt` without changing its length, observes the first healthy
batch, and requires failure before the next batch. Restoring the source
allows an exact retry.

On 2026-12-02, the Apple M2 Max replayed the same
[overflow part and spread predicate](#refreshed-comparison-with-clickhouse-2611-and-2612).
All 13 fixture files retained their hashes after attach and across the
campaign. The official full ClickHouse 26.12.1.932 binary comes from build
commit `617bfef0160a16f36d197f9e7b7d225aa7d6f802`, with its own hash below.
Logging probes before and after confirmed `checksum_on_read=1`, four
selected marks, 12 compressed blocks, and positive reader row counts of
`[8192]` and `[2048, 2048, 2048, 2048]`. Both `CHECK TABLE` runs passed.

Crystal 1.22.3 used `--release --no-debug -Dpreview_mt -Dexecution_context
-Dcompact_json_scan_copy_workspace` with Boehm enabled. Its timer includes
filter preparation, decoding, validation before delivery, and buffered
RowBinary. The ClickHouse server timer includes SQL filtering, ordering,
and buffered RowBinary. The Crystal processes are admitted outside the
timer and reused for one block at a time. The timer comparison covers
the filtered output on the same part. The two pipelines have different
preparation and validation work.

Each of seeds `1701` and `3817` ran 12 blocks per worker count with two
warmup and six timed triples per block. Each block used all six arm
orders. All 864 timed observations and 288 warmups matched the ordered
482,839-byte RowBinary oracle. The timed Crystal scans used lazy Copy
and also matched the selected source offsets. Separate controls at one
and four workers rejected a bad frame checksum in lazy mode and a
Copy/Data mismatch with valid frame checksums in strict mode.
The focused Crystal spec suite passed 50 examples with execution
contexts and the Copy workspace enabled.

| Filtered scan and RowBinary | Workers | p50 / p95 (ms) | Median Boehm read bytes |
| --- | ---: | ---: | ---: |
| Crystal `79c145c` | 1 | 6.678 / 7.762 | 6,592,488 |
| Crystal small metadata reads | 1 | 6.532 / 7.328 | 6,592,656 |
| ClickHouse 26.12.1.932 | 1 | 6.130 / 7.140 | |
| Crystal `79c145c` | 4 | 5.038 / 5.791 | 6,600,232 |
| Crystal small metadata reads | 4 | 4.858 / 5.532 | 6,599,113 |
| ClickHouse 26.12.1.932 | 4 | 5.820 / 6.234 | |

The table pools 144 timed observations per cell with nearest-rank
quantiles. Against `79c145c`, p50 fell 2.2% and 3.6% at one and four
workers. Pooled p95 fell 5.6% and 4.5%, with a 1.1% increase in the
four-worker p95 in seed `3817`. Median read allocations changed by
less than 0.02%. The candidate took 6.6%/2.6% longer than one-worker
ClickHouse and 16.5%/11.3% less time than four-worker ClickHouse.

| Evidence | SHA-256 |
| --- | --- |
| ClickHouse full executable | `c2ea48747fe5161e17e946a70466bf168e5e5b91975f060d58bf2c3543c63314` |
| Crystal baseline executable | `065e6bf189c2dd28728f89da9458426ed290ae85340b2989bfac24f00da6575e` |
| Crystal candidate executable | `780da2d16f21c97c00e6fe3184a113d958b72c837710f3683efce16c265be52b` |
| Timing samples, seeds `1701`, `3817` | `6e3e105b0c8760cbe4debacbf4f383afb762a0aa12c59e79b7ebc7d39278d2f4`, `80b3d0e68564dafdfa2e43ba9f0efcbed9987e35379cd2e7fc4ccbb0eca5dd98` |
| Baseline stage profile | `3a0fe9b65672e55dcfc76d3ea498e26786c370067a73290383e5df7a9f55b132` |

### Full Compact JSON scan without SharedData overflow

The 2026-12-02 replay on the Apple M2 Max used Crystal `fe0e2db`
and the official full ClickHouse 26.12.1.932 build above. The part was
generated with [`compact_json_scan_fixture.py`](../scripts/compact_json_scan_fixture.py)
using `--parts 1`, a version guard for 26.12.1.932, and an isolated table
name. It has 8,192 rows in four 2,048-row MRK4 marks plus an empty
terminal mark. Both the sum and maximum of `JSONSharedDataPaths(doc)`
were zero. All 13 source and active part files matched before and after
the run, and both `CHECK TABLE` runs passed.

The Crystal probe opened the typed table before timing, used
`scan_compact_json_filtered` with an always-true predicate and
`verify_copy_data: false`, and measured scan and buffered RowBinary
together. Crystal 1.22.3 used `--release -Dpreview_mt -Dexecution_context
-Dcompact_json_scan_copy_workspace`. The fresh arm created its writer
and output buffer per scan.
The retained arm reused both. The decode-only control checked mark
boundaries and row counts. The emitting arms matched 848,918 bytes of
ordered RowBinary on every run. Boehm was enabled. The ClickHouse
comparison timed buffered `SELECT id, toJSONString(doc) ... ORDER BY id
FORMAT RowBinary` using server elapsed time and `checksum_on_read=1`.
Separate logged probes with the same read settings confirmed positive
reads on one thread and four threads, four selected marks, and 12
compressed read-buffer blocks in each case.

The randomized diagnostic used three blocks per worker count with two
warmups and eight timed samples per arm in each block. The order was
sampled per cycle. Each cell below uses 24 timed samples with
nearest-rank quantiles.

| Path | Workers | p50 / p95 (ms) | Median Boehm bytes |
| --- | ---: | ---: | ---: |
| Crystal, retained writer | 1 | 4.503 / 5.288 | 4,831,272 |
| Crystal, fresh writer | 1 | 4.951 / 5.444 | 6,930,200 |
| Crystal, decode-only control | 1 | 3.143 / 3.673 | 4,827,008 |
| ClickHouse, ordered SQL and RowBinary | 1 | 7.077 / 7.638 | |
| Crystal, retained writer | 4 | 4.572 / 5.403 | 7,839,720 |
| Crystal, fresh writer | 4 | 5.339 / 6.218 | 9,939,256 |
| Crystal, decode-only control | 4 | 3.162 / 3.701 | 7,832,608 |
| ClickHouse, ordered SQL and RowBinary | 4 | 7.369 / 8.120 | |

The retained path took 36.4%/30.8% less time at p50/p95 with one worker
and 38.0%/33.5% less with four. Its allocation was about 2.1 MB lower per
scan than the fresh writer at both worker counts. The four-worker decode
control did not improve over the one-worker control on this part. This
diagnostic keeps full no-overflow JSON out of the laggard queue for the
measured buffered workload.

| Evidence | SHA-256 |
| --- | --- |
| Compact `data.bin` | `97a87a4451127e5c2132b61204afcb2e34549ec34c219045571739135c4f0d38` |
| Compact `data.mrk4` | `ccc4fbee4c0f11b3e53a6ed340f0f723dc897756b715d44f151418b078bcfeb5` |
| `id, doc` RowBinary | `23445f53dadbd87868504708018238132053838a0e0277a27254dac4c71a76b0` |
| Crystal probe | `dedf7813cd922b778c47626316454363fd2835036f041b40c082b9fc697d5259` |
| Timing samples | `9d9e95c0775657c54233490bacb3e67325d0afaa50b5b0fb7050804bcad90e41` |
| Logged native verification | `c5005ab346e4d3c0fc0241f78aae2672c38af6cdae002fa7e8168948c8eee867` |

### Spread filter on Compact JSON with SharedData overflow

The 2026-12-02 replay generated a single Compact part with
`compact_json_scan_fixture.py --shared-overflow --parts 1` and the pinned
ClickHouse 26.12.1.932 build. It has 8,192 rows in four 2,048-row marks
plus the terminal mark. The sum and maximum of `JSONSharedDataPaths(doc)`
were 24,576 and three. The filter `id % 4 = 0` selects 512 rows in every
mark, for 2,048 rows and 482,839 bytes of ordered `id, doc` RowBinary.
This part has different physical bytes from the preceding metadata replay
and produces the same logical filtered output.

Crystal runs the public `scan_compact_json_filtered_rows` with lazy Copy
and reuses its RowBinary writer and buffer. The timed scan includes
serialization, mark-order and source-offset assertions, and ID checks.
The reader opens and the exact output comparison runs outside that
timer. Crystal 1.22.3 builds use `--release --no-debug -Dpreview_mt
-Dexecution_context -Dcompact_json_scan_copy_workspace` with Boehm
enabled. ClickHouse reports buffered server elapsed time for
`SELECT id, toJSONString(doc) ... PREWHERE id % 4 = 0 ORDER BY id
FORMAT RowBinary` with `checksum_on_read=1` and caches for query results,
query conditions, uncompressed blocks, and deserialization prefixes
disabled. This arm includes the SQL pipeline. The logged native queries
each read 8,192 rows across four marks and 24 compressed buffer blocks.
`CompressedReadBufferBytes` counted 1,557,142 decoded bytes per query.
The query thread log recorded exactly one or four positive-read threads.

The initial selection ran twelve interleaved cycles at each worker count.
Borrowing authenticated filter key slices alone moved the median of
paired changes to +1.6% with one worker and -1.5% with four. Staging an
ID, length prefix, and JSON body for a single RowBinary write moved the
paired medians to +0.6% and +1.2%. Header staging adds reserve and
backfill work to each row.

A separate instrumented writer replay collected 14,336 string inputs
from this same result. All 137,216 input bytes used the ASCII fast path.
In a replay of those exact inputs, the escape predicate took about 0.10 ms
per complete corpus. Eliminating that work would cover about one quarter
of the measured 0.42 ms one-worker median gap. That ceiling falls below
the 0.15 ms probe threshold. Lazy and strict scans from the diagnostic
binary and its uninstrumented control both produced the exact RowBinary
output.

A retained table on this part uses a cumulative 64 MiB decoded-byte
budget. In a separate diagnostic, both builds at both worker counts
returned the exact oracle for 43 consecutive scans and rejected scan 44
with `compressed stream decoded-byte limit exceeded`. The timing blocks
open fresh tables before warmup and use the default budgets.

The accepted change transfers fresh dense range outputs into authenticated
shards, granules, and windows. The predicate and companion plan assembly
borrow read-only key slices from the dense capture. The completed plan
still owns a copy of its key data. Public snapshots remain detached, and
source fingerprints, touched-frame checksums, and budget charges follow
the original paths. On this part, the change removes five 64 KiB payload
copies across the four marks.

The confirmation used 12 blocks per seed and worker count, two warmups
per arm per block, and all six arm permutations for the six scored
cycles in each block. Each cell has 144 scored samples across seeds
739 and 911. The timing percentiles use nearest rank. The Boehm counters
cover the timed scan and serialization. Both builds also passed untimed
lazy and strict Copy/Data scans at both worker counts.

| Path | Workers | p50 / p95 (ms) | Median Boehm bytes | GC collections across scored scans |
| --- | ---: | ---: | ---: | ---: |
| Crystal baseline `8f98be3` | 1 | 7.079 / 7.655 | 7,156,128 | 453 |
| Crystal with owned range output and borrowed keys | 1 | 6.660 / 7.242 | 6,828,224 | 310 |
| ClickHouse ordered SQL and RowBinary | 1 | 6.238 / 6.867 | | |
| Crystal baseline `8f98be3` | 4 | 5.185 / 6.006 | 8,391,760 | 173 |
| Crystal with owned range output and borrowed keys | 4 | 5.175 / 6.041 | 8,064,512 | 171 |
| ClickHouse ordered SQL and RowBinary | 4 | 5.901 / 6.462 | | |

With one worker, the new Crystal path reduced p50/p95 time by 5.9%/5.4%
and won 124 of 144 pairs against baseline. The median paired changes were
-5.8% and -6.4% in the two seeds. At four workers, p50 changed by -0.2%,
p95 by +0.6%, and the median paired change was +0.1%. The middle 95% of
2,500 block-resampled p95 changes spans -7.3% to -2.3% at one worker and
-3.9% to +4.4% at four. Boehm allocated less in every pair at both
worker counts. Against ClickHouse, the new path uses 6.8%/5.5% more time
at one worker and 12.3%/6.5% less at four.
These deltas cover buffered output. A direct `readRows` comparison for
this shape remains open.

All scored and warmup outputs matched the ordered oracle. The Crystal
source-offset and mark-order checks passed on every scan. Every scored
ClickHouse query used the requested positive readers. At one worker,
one thread read 8,192 rows. At four workers, four threads read 2,048 rows
each. All 13 active native part files matched the source manifest at
both ends of the run, and both `CHECK TABLE` runs passed.

The five targeted Crystal spec files for physical window capture, the
Advanced JSON plan and columnar reader, the W259 physical context, and
W124 mark transport passed 87 examples with zero failures, errors, or
pending examples. This run used the two native fixtures, `-O 0 --no-debug`,
and the same execution-context and Copy-workspace flags as the Release
timing build. The tests include poisoning a reused decode workspace,
mutating detached public snapshots, and retaining a filtered plan across
a second capture and garbage collection.

| Evidence | SHA-256 |
| --- | --- |
| Compact `data.bin` | `542ce512d5502980106790f1ac071429a352c9a7a0ed1e0c2053b7ca0fe6818b` |
| Compact `data.mrk4` | `8c7f99179767ff653262c9fadb81865304d56b1778a6cdb70211327ce67ff046` |
| Filtered RowBinary | `527ac21142b66b1a4c51095218c19eab1061fdc365e978f79f9354386aa74dbb` |
| Initial selection | `a35272697d70572c5f9a18456128035566961f872ab6b40d05ab271abe64ed5b` |
| Writer diagnostic output transcript | `6252e3fa3b270fee53a0434317dbeefbc27de1d207526e62f8925354ce673cca` |
| Repeated-scan budget diagnostic | `b882f16fc1adbde808bbf1505a08470bae94cc71a8de4fcd9a79e588db39e6ad` |
| Crystal baseline executable | `49e692344f209521f710f20ae7e2409acdbb8d63ea0243c8d9f6f1f859d8ac4b` |
| Crystal candidate executable | `fad42287e50eb06c7f5c4b930e9a73dd670554e14c5d6bc229621a446cde99e7` |
| Block-scoped timing and native reader witnesses | `3989b6af856d9251371a82b3cf835d4b180c89528cb81935e164abfb68782ff3` |
