# ClickHouse Server performance notes

## 01 · RowBinary for one primitive numeric column

**First experiment in a ClickHouse checkout** · Test one contiguous write per
eligible chunk in `DB::BinaryRowOutputFormat::consume`. On Linux x86-64,
the 27.1 formatter took **162.6 µs** for 65,536 UInt64 values already in
memory. The same values took **13.2 µs** through the bulk serializer. Both
produced the same 524,288 bytes. The formatter still visits every row.

**Status** · Measured on stock code. The proposed formatter change and its
effect on query latency remain untested. The bulk control bypasses parts of
the formatter, so the gap is a reason to run the experiment. It does not
predict the speedup of a patched server.

### Evidence that points to per-row work

Keep 65,536 rows fixed and change the element width. Linux x86-64, 27.1,
one Wide mark, medians in µs.

| Type | Output bytes | Formatter | Bulk |
|---|---:|---:|---:|
| UInt8 | 65,536 | 155.4 | 1.4 |
| UInt16 | 131,072 | 161.2 | 2.6 |
| UInt32 | 262,144 | 162.1 | 6.1 |
| UInt64 | 524,288 | 162.6 | 13.2 |

Output size grows eightfold while formatter time changes by less than 5%.
This supports a per-row cost hypothesis. It leaves the contributions of
dispatch, individual writes, buffering and framework overhead unresolved.
Vary rows at constant total bytes in a follow-up to separate these effects.

### Direct C++ measurements

One UInt64 column, 65,536 rows. Each cell is p50 / p95 in **µs**.
Read time is separate. The three writers receive the same materialized
column in each scan. The final column summarizes within-scan differences.

| Host | Source | MergeTree read | Formatter | Per value | Bulk | Formatter − bulk |
|---|---|---:|---:|---:|---:|---:|
| Linux x86-64 | 26.12 | 79.7 / 89.3 | 421.8 / 432.4 | 107.3 / 121.8 | 13.3 / 14.4 | 409.0 / 419.1 |
| Linux x86-64 | 27.1 | 69.0 / 82.9 | 162.6 / 181.7 | 107.3 / 121.8 | 13.2 / 14.2 | 149.8 / 168.1 |
| macOS arm64 | 26.12 | 69.9 / 93.8 | 313.2 / 321.6 | 140.0 / 146.1 | 8.2 / 9.8 | 304.8 / 311.8 |
| macOS arm64 | 27.1 | 68.9 / 190.0 | 140.6 / 150.0 | 139.8 / 145.9 | 8.2 / 9.6 | 132.4 / 141.8 |

The [C++ harness](../benchmarks/clickhouse_read_rows/read_rows.cpp)
runs `compareMatrixWrites` with `--matrix-write-compare 1`. It times
`IOutputFormat::write(Block)` once per data mark and finalization, the
original `serializeBinary` per-value loop, and `serializeBinaryBulk` once
per mark. Each arm has its own pre-sized memory sink. Setup and byte
verification are outside timing. Formatter handoff and chunk handling
remain inside. Six fresh processes discard six warmups each, then record
12 scans each. All six writer orders occur twice per measured process.

### Independent check on official servers

Same UInt64 data, loopback HTTP. Each cell is p50 / p95 in **µs** from
`X-ClickHouse-Summary.elapsed_ns`. Each delta is computed within a pair
before taking quantiles. A query also reads the ordering key and incurs
pipeline, buffering and scheduling costs. The delta cannot isolate CPU in
`consume`. The HTTP and direct times should never be added together.

| Host | Server | RowBinary | Null | Paired RowBinary − Null |
|---|---|---:|---:|---:|
| Linux x86-64 | 26.12.3.7 | 1,581.4 / 1,698.5 | 1,117.7 / 1,236.4 | 466.1 / 515.2 |
| Linux x86-64 | 27.1.1.2425 | 1,322.4 / 1,381.1 | 1,136.3 / 1,188.7 | 192.0 / 232.3 |
| macOS arm64 | 26.12.3.7 | 1,207.0 / 1,432.0 | 814.1 / 1,091.8 | 408.5 / 530.9 |
| macOS arm64 | 27.1.1.2425 | 991.5 / 1,101.7 | 819.1 / 899.6 | 169.8 / 261.5 |

The [HTTP probe](../scripts/mergetree_rowbinary_server.py) attaches a
copy of each Wide part, checks the `.bin` and `.mrk2` hashes and alternates
the two formats. It discards six warmup pairs and records 40 pairs per
case. It checks read rows, bytes, result rows and the entire response.
Use HTTP to exercise the server formatter. Rendering a Native response
in a client would move the work under test into the client.

```sql
SELECT v FROM fixture ORDER BY pk
SETTINGS max_threads = 1, max_block_size = 8192, checksum_on_read = 1,
         output_format_parallel_formatting = 0, use_query_cache = 0,
         use_query_condition_cache = 0, use_uncompressed_cache = 0,
         merge_tree_use_deserialization_prefixes_cache = 0,
         log_queries = 0, log_query_threads = 0
FORMAT RowBinary
```

Replace `fixture` with the attached table. Repeat with `FORMAT Null`.
Use `POST /?wait_end_of_query=1&buffer_size=2097152` and consume the
whole response. A 65,536-row storage mark does not imply a single HTTP
output chunk. Record actual chunk sizes in a separate instrumented run.

### Where to look in ClickHouse

| Series | Direct C++ source | Official HTTP binary and build commit |
|---|---|---|
| 26.12 | [26.12.4.1 · 4eee6cb](https://github.com/ClickHouse/ClickHouse/tree/4eee6cbf676da4861116da8b739389ae5e73c9a6) | [26.12.3.7 · 0d6d668](https://github.com/ClickHouse/ClickHouse/tree/0d6d6687454bc41200e042634eb386d1bb6313fc) |
| 27.1 testing | [27.1.1.1 · 5990dba](https://github.com/ClickHouse/ClickHouse/tree/5990dbacadd0f1d4cfbc52e5301140dd274fb90a) | [27.1.1.2425 · dc79849](https://github.com/ClickHouse/ClickHouse/tree/dc798493df4fcd61e9c13a697366dfb1f3fdb331) |

For each series, the three files below matched byte for byte between the
direct source and the official build commit. Other files and build flags
can differ. The version comparison alone cannot establish causality.

- In 26.12, [IRowOutputFormat.cpp](https://github.com/ClickHouse/ClickHouse/blob/4eee6cbf676da4861116da8b739389ae5e73c9a6/src/Processors/Formats/IRowOutputFormat.cpp#L22-L37)
  walks rows and fields. [BinaryRowOutputFormat.cpp](https://github.com/ClickHouse/ClickHouse/blob/4eee6cbf676da4861116da8b739389ae5e73c9a6/src/Processors/Formats/Impl/BinaryRowOutputFormat.cpp#L54-L57)
  delegates each field to its serializer.
- In 27.1, [BinaryRowOutputFormat.cpp](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Processors/Formats/Impl/BinaryRowOutputFormat.cpp#L57-L129)
  checks endianness and exact vector/serializer types once per column.
  The inner loop still selects a width and writes one field at a time.
- In [SerializationNumber.cpp](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/DataTypes/Serializations/SerializationNumber.cpp#L400-L420)
  the little-endian bulk path writes a contiguous range in one call.

### First patch and rejection criteria

Start in the target ClickHouse checkout. If the implementation has changed,
use the current unmodified checkout as the new baseline and check whether
the proposed branch already exists.

```sh
git rev-parse HEAD
git grep -nE 'rawValueSize|BinaryRowOutputFormat::consume|serializeBinaryBulk' -- \
  src/Processors/Formats/Impl/BinaryRowOutputFormat.cpp \
  src/DataTypes/Serializations/SerializationNumber.cpp
```

1. **Preserve the existing eligibility check.** After
   `updateSerializationsIfNeeded` and the raw-width calculation, consider
   only one column with a nonzero raw width of 1, 2, 4 or 8. Keep the exact
   `ColumnVector<T>` and `SerializationNumber<T>` checks and little-endian
   guard. Fixed width alone cannot establish RowBinary compatibility.
   Leave 128- and 256-bit types on the existing path until tested.
2. **Write one logical span.** For a nonempty eligible chunk, verify that
   the logical span covers exactly the row count at the selected width
   without size overflow. Pass it to `WriteBuffer::write` once, exclude
   padding, set `first_row = false` after success and return. Preserve state
   on empty chunks. Keep prefix, finalization and every fallback intact.
   Two columns need row interleaving even if both satisfy the raw checks.
3. **Attack byte correctness first.** Compare the complete stream with the
   stock build across all ten measured types, integer limits, signed zeros,
   infinities and NaN payloads. Include empty and split chunks, small
   buffers that force flushes, header variants with both type encodings,
   mixed columns, constants, Nullable, LowCardinality, Bool, Date, Decimal
   and Tuple. Exercise parallel formatting separately. Reject any byte,
   header, exception or state mismatch.
4. **Measure the actual patch.** Use two Release builds from the same SHA
   with identical compiler, flags, allocator and affinity. Change only the
   formatter. Alternate baseline and candidate process order. Repeat the
   direct formatter and HTTP tests on the same checked parts. Compare
   paired p50/p95, per-process medians and CPU cycles per row. Keep
   profiling separate. Include tiny chunks, multi-column fallbacks and a
   held-out data distribution. If Null shifts similarly, check host noise.
   If only the direct writer improves, restrict the claim to that writer.
   Drop the branch if the gain vanishes there or repeatable fallback
   regressions outweigh it.

### Byte smoke test without CrystalClick

Set `BASE` and `CANDIDATE` to absolute paths to two `clickhouse` binaries.
This checks an independent little-endian oracle and interleaving using
`clickhouse local`. It does not measure time or prove which branch ran.
Use a formatter-level test to force specific chunk boundaries.

```bash
python3 - "$BASE" "$CANDIDATE" <<'PY'
import struct, subprocess, sys, tempfile

for exe in sys.argv[1:]:
    with tempfile.TemporaryDirectory() as work:
        def query(sql):
            return subprocess.check_output([exe, "local", "--query", sql], cwd=work)

        version = query("SELECT version() FORMAT TSVRaw").decode().strip()
        for n in (0, 1, 8191, 8192, 8193, 65536):
            for two in (False, True):
                expr = "toUInt8(number % 251), number" if two else "toUInt64(number % 251)"
                sql = (f"SELECT {expr} FROM numbers({n}) SETTINGS max_threads=1, "
                       "max_block_size=8192, output_format_parallel_formatting=0 FORMAT RowBinary")
                expected = b"".join(struct.pack("<BQ", i % 251, i) if two
                                    else struct.pack("<Q", i % 251) for i in range(n))
                if query(sql) != expected:
                    raise SystemExit(f"{exe} byte mismatch for {expr}, rows={n}")
        print(version, "12 byte checks passed")
PY
```

## 02 · Wide reader call granularity

**Open question** · How much does the number of `readRows` calls cost?
For Linux 27.1 UInt64, the C++ read took 45.3 µs versus 22.5 µs for the
Crystal typed range at 8,192 rows. At 65,536 rows the order reversed to
69.0 µs versus 87.7 µs. The small fixture has four 2,048-row marks. The
large one has one mark. C++ calls `readRows` once per mark and Crystal
reads one range. Row count and geometry changed together.

In `scanMatrixOnce`, compare four calls with one contiguous range on the
**same four-mark part**. Hold total rows, reader setup, checksums and
output work constant. Check returned row counts, continuation offsets
and ordered bytes. Record calls, allocations and decompressed bytes
outside the plain timing run. Repeat on more marks at the same row count.
If the difference disappears, keep the conclusion local to the harness.
Check actual server read ranges before proposing a MergeTree change.

## 03 · Output ownership in the single-mark control

In the [follow-up study](mergetree-wide-direct.md), Linux x86-64 with
the 27.1 reference read one 65,536-row UInt64 mark in **68.6 µs** at
p50 in C++. CrystalClick took **80.6 µs** with a fresh result array
and **38.2 µs** with a caller-supplied buffer. These are read intervals
before serialization. Matching the part and number of calls still
leaves different output ownership contracts.

### Measured with a reusable column

The [matched experiment](mergetree-wide-ownership.md) now compares
both modes in the same [harness](../benchmarks/clickhouse_read_rows/read_rows.cpp).
The control gives `readRows` an empty slot. The reuse path reserves one
typed column before warmup and resets its logical length inside the
read interval. In 19,200 calls including warmups, the column object,
data pointer, capacity and allocated size survived the read and three
writers. The harness required unique ownership at handoff and recovery.
All 15,360 measured reuse calls used the same ordered-byte and checksum
controls as the fresh path.

One 65,536-row UInt64 mark. Each cell is read p50 / p95 in µs,
excluding reader preparation and serialization.

| Host | Source | Empty slot | Reused column |
|---|---|---:|---:|
| Linux x86-64 | 26.12 | 78.8 / 94.4 | 78.5 / 94.4 |
| Linux x86-64 | 27.1 | 68.3 / 83.2 | 66.9 / 79.1 |
| macOS arm64 | 26.12 | 70.9 / 114.2 | 70.8 / 232.3 |
| macOS arm64 | 27.1 | 69.5 / 292.9 | 68.1 / 275.2 |

Across ten types, two hosts and two revisions, the median reused/fresh
p50 ratio was **0.989**. Reuse won 28/40 pooled medians and 208/320
round medians. It won at least five of eight rounds in 17/20 Linux
and 9/20 Mac cases. The direction of the p95 effect varied. On the
shared Mac, even a small median gain could accompany a much higher p95.

For Linux 27.1 UInt64, the C++ read plus write took **80.0 µs** at p50
with bulk serialization and **229.7 µs** with the RowBinary formatter
when reusing the column. The matched CrystalClick scan took **51.3 µs**
with a supplied slice. For read alone, that slice beat the reusable
column at p95 in all 20 Linux cases. With fresh results on both sides,
C++ won all 20 Linux read p95 comparisons. This is a warm, single-mark
comparison. Separate loopback queries on official servers verified the
fixtures and output. No server code was modified.

The [phase study](mergetree-wide-phases.md) below measures internal
allocations even while the output address stays stable. Before considering
a server change, measure how often the pipeline can return an exclusive
column when consumers queue blocks. A reader with downstream aliases
must keep their results intact.

See the [case CSV](../benchmarks/mergetree_types/wide-ownership.csv),
[raw samples](../benchmarks/mergetree_types/wide-ownership.json.gz)
and [replay instructions](mergetree-wide-ownership.md#reproduce).

## 04 · First-use stream setup in readRows

**Start with the mark cache.** The earlier 27.6 µs Linux gap reproduced
at **27.75 µs** with the same ordinary binaries and part. The
[harness](../benchmarks/clickhouse_read_rows/read_rows.cpp#L686-L760)
creates a reader for every scan, supplies no mark cache, loads marks
synchronously and disallows reading without marks. The OS cache is warm.
In 27.1, [stream initialization](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/MergeTreeReaderStream.cpp#L72-L148)
calls the [range estimator](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/MergeTreeReaderStream.cpp#L723-L749),
which loads marks on this path. CrystalClick already parsed marks when
it opened the part, outside its read timer.

One LZ4 Wide mark, 65,536 UInt64 values, reusable output, µs per mark.
Read columns are ordinary p50s. The last three are exclusive p50s in
the lightly instrumented C++ build. The estimate excludes nested
`pread` time and includes work beyond loading the marks.

| Host | Source | C++ read | Crystal read | Range estimate | Buffer creation | LZ4 |
|---|---|---:|---:|---:|---:|---:|
| Linux x86-64 | 26.12 | 79.44 | 39.31 | 22.89 | 7.18 | 32.67 |
| Linux x86-64 | 27.1 | 67.28 | 39.53 | 22.18 | 7.27 | 24.96 |
| macOS arm64 | 26.12 | 62.75 | 39.08 | 23.00 | 14.29 | 21.12 |
| macOS arm64 | 27.1 | 63.06 | 38.04 | 22.52 | 14.29 | 20.54 |

For an additive comparison, use the [mean differences](mergetree-wide-phases.md#accounting-for-the-mean-difference).
On Linux 27.1 the **27.76 µs** ordinary mean gap includes **17.38 µs**
for the range estimate, buffer creation and `pread` after subtracting
CrystalClick's file operations and mapping. LZ4 accounts for another
**5.46 µs**. The rest comprises the checksum difference (−0.03 µs),
compressed staging (+0.14 µs), other reader work (+5.76 µs) and the
adjustment back to ordinary timings (−0.94 µs). These intervals group
different operations. No single counter measures a realizable saving.

- **Check integrity throughout.** Eight CityHash calls took under 1 µs
  at p50. On both hosts 27.1 decoded all 524,288 bytes directly into
  the column. In 26.12 the last 64 KiB took the buffered path. Its
  copy cost 1.63 µs on Linux and 0.71 µs on macOS.
- **Keep allocation measurements separate.** On Linux 27.1, reuse removed
  a 1 MiB allocation request and reduced ordinary read p50 by 1.67 µs.
  Per-request timers measured 9.98 µs for the remaining allocator calls
  and raised read p50 by 9.35 µs over the lighter probes. Adding allocator
  time to the phase totals would also count that work twice.
- **Keep preparation visible.** Including each harness's own setup
  changes the Linux 27.1 medians to 82.83 µs in C++ and 161.35 µs in
  CrystalClick. C++ starts from an attached, loaded part. CrystalClick
  reopens and validates a path. Neither timing models a typical SQL query.

The next [cache comparison](mergetree-wide-first-use.md#mark-cache-and-first-read)
tests a fresh reader on the same loaded part. First versus continuing
reads over multiple marks remain open.

The [method and replay commands](mergetree-wide-phases.md#reproduce),
[phase CSV](../benchmarks/mergetree_types/wide-phases.csv) and
[raw samples](../benchmarks/mergetree_types/wide-phases.json.gz) cover
direct builds 26.12.4.1 and 27.1.1.1. Official 26.12.3.7 and 27.1.1.2425
testing servers verified the parts and output separately over HTTP.

## 05 · Verified MarkCache hits and LZ4 match copying

**Check the cache before changing range estimation.** A verified hit
reduced 27.1 UInt64 `readRows` p50 by **16.01 µs on Linux** and
**21.08 µs on macOS** versus a null cache. In the independent 26.12
control the reductions were 15.38 and 19.04 µs. Each comparison won
all 12 paired rounds, including preparation. This explains why the
[phase study](mergetree-wide-phases.md) saw a large first-use interval.
It does not make that whole interval recoverable on a normal cache hit.

In a pilot a non-null cache still loaded one file per scan.
[MergeTreeMarksLoader](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/MergeTreeMarksLoader.cpp#L434-L453)
uses `getWithoutMetrics` when `save_marks_in_cache` is false. Enable
insertion for this benchmark and require the first miss, then one hit
and zero `LoadedMarksFiles` per measured scan. Empty-cache scans must
load one file each. Do not infer a production hit rate from this setup.
The official server query reads two columns. Its query log recorded
two hits or two misses and 16 compressed blocks in every case.

**Test short matches and long overlap separately.** On this value
stream 1,972 matches have one literal, distance eight and length seven.
Only eight long repeats generate 96.9% of output. The
[generated experiment](../scripts/benchmark_wide_match_copy.py) changes
two sites in the [27.1 decoder](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Compression/LZ4_decompress_faster.cpp#L273-L357).
Short copies eight bytes at a safe distance under the padded contract.
Grow seeds one period and expands the initialized prefix in disjoint
copies for long overlaps. All timings below are µs at p50.

| 27.1 and scope | Stock | Short | Grow | Both |
|---|---:|---:|---:|---:|
| Linux decoder | 24.483 | 22.252 | 20.852 | 18.139 |
| Linux cached read | 51.47 | 49.00 | 51.13 | 48.18 |
| Mac decoder | 20.269 | 16.837 | 18.279 | 14.633 |
| Mac cached read | 46.69 | 42.12 | 41.88 | 38.79 |

Both won all 12 linked-reader rounds on each platform. Grow alone
saved just 0.33 µs inside the Linux reader, despite a 3.63 µs isolated
gain. Short alone hurt isolated Linux p50 on all seven narrower types.
The isolated executable and linked reader differ in runtime, layout
and destination buffers. Neither experiment measures a patched SQL
server. The official library setting also changed direction by platform.

**Next experiment in a ClickHouse checkout.** Match the reader's
runtime and output alignment in the standalone probe, then vary the
fraction of short matches independently of repeat length. Include
incompressible and string data, different block sizes and multiple
marks per reader. Test truncation, invalid offsets, exact-end matches
and padding under sanitizers before considering an upstream patch.
Reject a change that loses on representative non-target data or only
wins in isolation. Measure server queries with matched priming.

The [method, p95 and replay](mergetree-wide-first-use.md),
[CSV](../benchmarks/mergetree_types/wide-first-use.csv) and
[raw samples](../benchmarks/mergetree_types/wide-first-use.json.gz)
include the SDK open comparison and official 26.12 and 27.1 controls.

## Evidence and replay

The following archive covers sections 01 and 02.

[Full method and build commands](mergetree-wide-rowbinary.md) ·
[Per-case CSV](../benchmarks/mergetree_types/wide-rowbinary.csv) ·
[Raw samples and build records](../benchmarks/mergetree_types/wide-rowbinary.json.gz)

CrystalClick commit `af69584bb9a6bc93901f88e95fb5ac936dd3a6fc` contains
the measurements. The matrix covers signed and unsigned 8/16/32/64-bit
integers and Float32/64, two Wide LZ4 geometries, two hosts and two
revisions. Inputs are compressible synthetic values with a warm OS cache.
p50 is the median, p95 uses nearest rank, and no samples were trimmed.
Direct controls rejected both checksum corruption and a wrong byte oracle.

Linux used AMD EPYC 9R14, Clang 22.1.8 and jemalloc for the C++ reference,
with CPU 8 for direct runs and CPUs 8–9 for HTTP. macOS used Apple M2 Max,
Clang 23.1.8, the system allocator and shared scheduling. Treat tails on
the shared Mac cautiously. Rebaseline on the target host before making
a performance claim about a different revision or workload.

The SHA-256 of `wide-rowbinary.json.gz` is
`ba9736ce499713ebff813acf00fd49837dade46ff7c65e1e136b112410fdc076`.

From the archive root, run `python3 -B scripts/report_wide_rowbinary.py --check`.
Expect eight campaigns, 80 matched cases and 3,200 HTTP pairs. In the full
measured checkout, add `--check-source` to validate source fingerprints.
These checks rederive the report from saved samples. A new performance
claim requires a fresh run.
