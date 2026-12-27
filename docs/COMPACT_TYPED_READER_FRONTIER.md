# Compact typed reader frontier

Document status: W260 VERIFIED within the finite static Compact/plain-mark
typed-reader target; root adversary ROBUST within scope (2026-10-11).
Baseline RED at `62f0e2cdf320d0900a91aebe470a38b127a68981` is retained below.
The complete types, MV/projection and subsequent performance goal remains
ACTIVE. This slice is typed reading of existing Compact parts, not Compact
writing, new type semantics or speed qualification.

## Anchor and discriminating evidence

W259 provides detached physical windows for actual top-level Compact parts
with plain adaptive `.mrk3` or `.mrk4` marks and an explicit zero-row EOF
record. Its raw shards are not typed values. `BinaryBulkColumnReader` still
owns Wide role-addressed `.bin`/`.mrk2` inputs; putting a Compact path into
that reader is not a transport adapter.

The root built `scripts/check_compact_typed_w260.cr` at the baseline and ran
the resulting executable against the W259 independently captured native
parts. The Wide control passed literal full/middle values and the exact
`[2, 2, 2, 2]` real-mark row grid. The same existing typed API rejected:

- `.mrk3`: `columns_substreams.txt is required for multi-column parts`;
- `.mrk4`: `selected numeric stream files not found`.

The helper exited 1. Its first compilation failure was a helper rescue-path
type error, repaired before this run; it is not the behavioral RED.
Native parts are under
`/private/tmp/crystal-click-w259-native-debug-sealed.inObat/stores/native/store/`:
Wide `ec1/ec15f773-1409-4713-b1a7-8c1cb96688bf/all_1_1_0`,
mrk3 `d47/d47b9550-241a-42b6-8cd7-4140e1b81b2f/all_1_1_0`, and
mrk4 `ede/ede94186-d8e5-4766-8a2a-d64ae9a9696d/all_1_1_0`.
These captures are the initial discriminator, not a substitute for fresh
W260 qualification.

Comparison source: `ed30948f095ecb70679986d7d60e27ad770ae27a` in
`/private/tmp/clickhouse-w254-upstream.AqeqyC`. Runtime provenance is separate:
stock 26.10.1.1201, build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`,
executable SHA-256
`bb321871f53f215d1e9d1b72cc4c92473816a10d3d49b715b1e0db1c832a79e2`.
No assertion of latest upstream or source/runtime equivalence is made.

## Selected UInt32 JSON paths

On top-level Compact MRK4 parts, `TypedPartTable` can select a declared
top-level `UInt32` JSON field by its exact physical substream name. The
result is a borrowed `Slice(UInt32)` in the existing typed batch API.

```crystal
table = CrystalClick::TypedPartTable.open_selected_typed(parts, ["id", "doc.tenant_id"])
table.scan_typed do |batch|
  tenants = batch.values_for("doc.tenant_id", UInt32)
  tenants.each { |value| puts value }
end
```

Admission checks the declared path type, slot identity, and exact width
on every mark. Each selected mark checks the current frame geometry and
authenticates its touched payload frames before yielding values. The scope
is top-level Compact MRK4 data with an explicit `UInt32` path and supported
serialization metadata. An ordinary column present in `columns.txt` takes
precedence over the path interpretation.

## Direct typed rows for the exact Compact events array

The serial typed scan for `Array(Tuple(a UInt64, b String))` in plain Compact
MRK3 and MRK4 parts builds owned rows and Strings from checked normalized
lanes. Callbacks borrow slices of the nested carrier in mark order at their
original source offsets. The standalone flat reader returns its own offset,
value, and payload buffers.

Both paths authenticate source frames and apply the same codec and lane
checks before yielding output. The typed scan applies its shape limits and
reserves space for other selected columns and both original workspace
phases. Direct construction checks the combined size of the physical-window
estimate, normalized lanes, and nested carrier. A flat conversion can use
the original two phases if direct construction exceeds that bound.

The typed regression exercises arbitrary String bytes, empty arrays, sliced
batches, mixed selections, and checksum rejection before the affected mark's
first callback. This path uses one reader. The
[public typed benchmark](COMPACT_JSON_SCAN_BENCHMARK.md#direct-nested-carrier-for-id-events)
compares the same output and marks with ClickHouse 26.11 and 26.12.

### Callback-scoped event views

`scan_typed_event_views` accepts one ordinary Compact MRK4 part with a
selection of one `UInt64` column and one exact
`Array(Tuple(a UInt64, b String))` column with the separate String size lane.
Column names and selection order can vary. Each callback covers one complete
mark in source order.

```crystal
table = CrystalClick::TypedPartTable.open_selected_typed([part], ["id", "events"])
table.scan_typed_event_views do |batch|
  ids = batch.values_for("id", UInt64)
  batch.array_tuple_uint64_string_view_for("events").each_row do |index, row|
    row.each_tuple do |number, bytes|
      consume_event(ids[index], number, bytes)
    end
  end
end
```

Traverse the single-pass view and row handles on the callback's fiber.
Each `Bytes` value is a read-only slice of the detached decoded mark. Use
it inside the batch callback and copy it when it must outlive that scope.
The scanner completes checksum, lane and traversal validation before
delivery. Use `scan_typed` for owned arrays and Strings.

### Repeated event scans from an owned snapshot

`TypedPartTable#with_compact_event_snapshot` captures the compressed
`data.bin` of one admitted part for repeated scans with the same selection.
The snapshot validates the captured bytes against the admitted file checksum
and frame index. The selected key and event ranges must contain only complete
LZ4 or ZSTD frames. A scan checks each touched frame and decodes only the
selected ranges into the normal callback views. Typed Compact admission
requires `CODEC(LZ4)` in the part's default-codec metadata. An admitted part
can still contain individual ZSTD frames.

```crystal
table.with_compact_event_snapshot do |snapshot|
  2.times do
    snapshot.scan do |batch|
      consume_batch(batch)
    end
  end
end
```

Each session charges its retained image and mark materialization against the
existing 64 MiB logical workspace limit. Each scan starts with the admission
and capture charges and delivers one complete mark per callback. Use the
session sequentially on the fiber that opened it. The session closes when the
block exits. Copy any keys or event bytes that must outlive the callback.

If the entire event interval for a mark is one LZ4 or ZSTD frame of at most
256 KiB decoded, the session may keep its decoded bytes after the first read.
The optional cache is capped at 4 MiB, including its mark slots and payloads.
Admission leaves room for the existing key, event normalization, and view
workspace. Marks spanning several frames or exceeding the frame cap decode on
each scan. A session with insufficient workspace uses the ordinary snapshot
reader. A cache hit still checks the compressed frame in the captured image
against the checksum recorded on its first decode and takes the usual transport
and codec charges before delivering the mark.

The capture remains stable if the original files change after capture.
Call `scan_typed_event_views` to read live files, including layouts with
partial frames. See the [scope and replay](COMPACT_JSON_SCAN_BENCHMARK.md#owned-snapshot-for-compact-event-views).

## Shared Advanced JSON part plan

The scan builds one plan per admitted Compact MRK4 part for a selected
top-level JSON column with Advanced SharedData v2 or v3 and two buckets.
The selection can include ordinary `UInt64` columns. The plan keeps an
authenticated callback schedule and the selected payload for all granules.
Every participating worker uses the same plan for its assigned granules and
owns its codec operation, assembly workspace and decoded output values.
The part plan lives for one scan or candidate-mark operation. Other Compact
JSON layouts keep the existing serial path.

Complete-grid source and schedule admission must finish for every selected
part before the first callback. The delivery loop checks the current source
binding before each callback, including a split granule and a result queued
by another worker. A changed authenticated source invalidates the plan for
that operation. Reopened paths must take part in the check, so a replaced
file and an in-place edit have the same failure boundary. Selected payload
retention and read operations stay subject to the existing logical limits.
Parallel admission requires a plan for every selected part within the
64 MiB shared retention allowance. Per-mark checks also include the retained
plan. Serial reads can fall back to per-mark preparation if the shared
workspace does not fit.

The acceptance cases cover ordered W1/W4 output, corruption before the first
batch and between batches, a valid replacement with different bytes, and
empty/nested scans. The benchmark measures the whole read including plan
construction and compares exact RowBinary with ClickHouse `readRows` on the
same mark assignments. See the [Compact JSON benchmark](COMPACT_JSON_SCAN_BENCHMARK.md).

## Borrowed columnar JSON batches

`TypedPartTable#scan_compact_json_columnar` reads the same Advanced MRK4
selection into sparse columns keyed by raw JSON path. Each mark is decoded
into a reusable buffer. Typed, Dynamic, and shared-data paths keep their
existing value semantics without assembling an `ObjectDocument` for each
root row. Ordinary selected `UInt64` columns are available in the same
batch as aligned slices.

A declared ordinary `Nullable(UInt32)` path such as `rank` exposes two
aligned views when `column.nullable_uint32_lane_active?` is true.
`column.nullable_uint32_values` returns `Slice(UInt32)` and
`column.nullable_uint32_nulls` returns `Slice(UInt8)` for the current
callback window. A mask byte of `1` marks NULL and `0` marks a value.
Read the value only for a row with mask byte `0`. `value_at` remains
available for callers that need an owned `BinaryValue`.

Each SharedData chunk binds its Copy dictionary ordinals to the batch's
sparse columns. The Copy decoder appends values to those columns. The
reader verifies each path's presence and value against its independently
decoded Data stream. Chunk-relative rows are translated to their mark row
offsets before callback windows are applied.

```crystal
table = CrystalClick::TypedPartTable.open_selected_typed(parts, ["id", "doc"])
table.scan_compact_json_columnar(workers: 4, batch_rows: 2048) do |batch|
  ids = batch.uint64_column("id")
  if path = batch.column_for("tenant_id")
    ids.each_with_index do |id, row|
      if value = path.value_at(row)
        puts "#{id}\t#{value.type.name}"
      end
    end
  end
end
```

An absent path or cell is represented by `nil`. A present value can carry
its own nullable state. The callback runs on the calling fiber in source
order and can receive a bounded window of one mark. The batch, its columns,
and read-only slices borrow the worker's storage until the
callback returns. Call `batch.snapshot` inside the callback to retain the
current window. The entire selected schedule is admitted before output,
and the source binding is checked again before every callback.

The scan apportions its logical workspace limit between the admitted plans
and the worker buffers. Each buffer accounts for its high-water cell slots
as it moves between marks. The limit measures logical storage. Allocator
capacity and resident memory have separate accounting. See the
[benchmark methodology](COMPACT_JSON_SCAN_BENCHMARK.md).

## Recursive columnar marks

Open `CompactBinaryBulkColumnReader` with `columnar: true` to prepare a schema
plan for an ordinary MRK4 column. `read_columnar_mark` binds its normalized lanes
to plan slots and validates the column tree in bulk. Arrays record element
ranges, tuples bind their children by field index, and a nullable lane validates
its null bytes and physical child even under NULL. A mark and its views retain
the storage behind their read-only leaf slices across later mark reads.

The first slice admits recursive `Array`, nonempty `Tuple`, and `Nullable`
over `Int8` through `Int64`, `UInt8` through `UInt64`, `Float32`, `Float64`,
and `String` with `WithSizeStream`. The existing reader supplies checked
physical frames and normalized lanes. The opt-in open validates the recursive
profile and callback roster. The default open applies its established
typed-carrier admission. A corrupt selected mark raises before any of its
values are returned. Each mark pays the existing logical node, edge, and byte
limits, so large marks can require explicit `BinaryCodecLimits`.

```crystal
type = CrystalClick::StaticBinaryBulkColumnDeclaration.parse(
  "Array(Tuple(x UInt32, y Nullable(Int32)))",
).not_nil!
reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "items", type, columnar: true)
mark = reader.read_columnar_mark(0)
xs = mark.root.array_values(0).tuple_child(0)
xs.count.times do |i|
  puts IO::ByteFormat::LittleEndian.decode(UInt32, xs.leaf_bytes(i))
end
```

Use `each_columnar_mark(first_mark, mark_count)` to read a contiguous mark
window in physical order. The block can retain marks and their views after
the scan returns.

```crystal
output = IO::Memory.new
reader.each_columnar_mark(0, reader.mark_count) do |mark|
  mark.write_row_binary(output)
end
```

Qualification uses `crystal spec spec/compact_columnar_mark_spec.cr` with real
MRK4 data, nested compositions, exact ordered RowBinary, a retained view, and
bad-input controls. The key falsifier is a nested mark with valid checksums
but an invalid physical lane or a failed logical limit. A successful view in
either case would invalidate the boundary. Removing the opt-in reader method
and its decoder rolls back the slice independently of the existing paths.

The recursive mark transport may read adjacent physical lanes as one interval
and split the detached result into read-only lane views. Nonadjacent ranges use
the existing range reader. A coalesced read must validate all current frame
headers, verify the checksums of exactly the touched frames, and account for
the original lane records and bytes. In particular, an unrelated malformed
header still rejects the read, an unrelated bad payload checksum stays lazy,
and a retained mark remains valid through subsequent reads and collection.

Single-mark columnar normalization may borrow read-only lane slices from
that detached window. The existing recursive walk must validate and consume
one complete callback per admitted role, including empty callbacks. The
result retains its physical window. The same mark must consume the same
codec budget and report malformed callbacks at the same stage as detached
normalization. Any new admitted role must have wire bytes identical to its
normalized lane before it can use this path. Reverting the columnar reader
to detached normalization restores its previous allocation behavior.

Measure a checked single-reader scan with buffered RowBinary against
`read_marks` over the same marks. Both routes open with `columnar: true` to
admit the same shape and prepare the schema outside the scan timer.
See [direct lane binding](#direct-compact-lane-binding-and-scan-local-slabs)
and the [single-reader comparison](#direct-nested-readrows-comparison).
The nested SQL measurements below include the SQL pipeline.

### Matched Crystal probe on native parts

Generate an 8,192-row part with `clickhouse local --path "$store" --multiquery`
using the statements below. Repeat in a separate store with `index_granularity`
set to 2048 for the four-mark layout. The 128-row layout has 64 positive marks.
Export `SELECT items FROM native_items ORDER BY pk FORMAT RowBinary` as the
oracle and get the active part path from `system.parts`. Both layouts produce
176,096 oracle bytes with SHA-256
`96f428fe80fe2e843924fc8c4733b45d4d61d4d889a0c27b1a9095d96e0b3ca5`.

<details>
<summary>ClickHouse fixture SQL</summary>

```sql
CREATE TABLE native_items (pk UInt64, items Array(Tuple(x UInt32, y Nullable(Int32))))
ENGINE = MergeTree ORDER BY pk
SETTINGS index_granularity = 128, index_granularity_bytes = 10485760,
  enable_mixed_granularity_parts = 1, min_rows_for_wide_part = 1000000,
  min_bytes_for_wide_part = 104857600, min_level_for_wide_part = 0,
  compress_marks = 0, compress_primary_key = 0, write_final_mark = 1,
  write_marks_for_substreams_in_compact_parts = 1, min_compress_block_size = 0,
  max_compress_block_size = 4096, ratio_of_defaults_for_sparse_serialization = 1.0,
  default_compression_codec = 'LZ4', serialization_info_version = 'with_types',
  propagate_types_serialization_versions_to_nested_types = true,
  nullable_serialization_version = 'basic';

INSERT INTO native_items
SELECT number, CAST(arrayMap(i -> (
    toUInt32(number + i),
    if((number + i) % 5 = 0, CAST(NULL AS Nullable(Int32)),
       toNullable(toInt32(i) - toInt32(number)))
  ), range(toUInt32(number % 6))) AS Array(Tuple(x UInt32, y Nullable(Int32))))
FROM numbers(8192) SETTINGS max_threads = 1, max_insert_threads = 1;

CHECK TABLE native_items;
SELECT path FROM system.parts WHERE database = 'default' AND table = 'native_items' AND active;
```

</details>

```sh
crystal build --release benchmarks/compact_columnar_mark_probe.cr -o "$run/probe"
"$run/probe" "$part" items "$oracle" 200
```

The probe ran on Apple M2 Max with Crystal 1.22.3 `--release`, one reader,
and Boehm enabled, on an interactive host without CPU isolation. Each layout
used six warmup pairs and 200 measured pairs with alternating order. Both
arms used the same one-million node and element caps and the same 64 MiB
byte cap. Each arm opened a fresh reader outside its
timers, read one mark at a time, and retained the marks until writing to an
equal-capacity memory sink. A forced GC before each arm and the final oracle
comparison were outside the timers. Combined latency is the sum of read
and write time. Boehm totals also include the allocation of the output sink.

| Marks | Reader | Read p50 / p95 (ms) | Read + RowBinary p50 / p95 (ms) | Median Boehm read bytes | Median Boehm total bytes |
| ---: | --- | ---: | ---: | ---: | ---: |
| 4 | `read_marks` | 21.680 / 24.899 | 23.178 / 27.145 | 48,085,736 | 48,262,264 |
| 4 | `read_columnar_mark` | 0.457 / 0.552 | 1.173 / 1.292 | 1,145,296 | 1,321,408 |
| 64 | `read_marks` | 24.468 / 28.308 | 26.148 / 30.125 | 49,515,760 | 49,691,872 |
| 64 | `read_columnar_mark` | 2.895 / 3.216 | 3.678 / 3.989 | 2,469,304 | 2,645,680 |

Every sample matched the same 176,096 bytes. The probe rejected a same-size
oracle with one modified byte. These timings compare the two Crystal paths
on the same native parts. A matched ClickHouse 26.12 storage timing remains
open for this schema.

The pinned fixture writer and RowBinary oracle were ClickHouse 26.11.1.2919.
Both Crystal routes also matched native output for `Tuple(strings
Array(Nullable(String)))` and for an `Array(Array(Tuple(...)))` of all ten
admitted numeric types. The string control contained NULLs, empty arrays and
strings, and embedded NUL and `0xff` bytes. `CHECK TABLE` passed for all four
parts and every part file matched its pre-run SHA-256.

### Same-part replay on ClickHouse 26.12

ClickHouse 26.12.1.1590-testing (`d8d8150260a9f460d7b2b80856e27fdecd1cefd4`)
wrote the two fixtures above. `CHECK TABLE` passed. The server and both
Crystal readers read the same part files. Each scan returned the same 176,096
RowBinary bytes, verified against an independent encoder. All original part
file hashes held through the run.

Each arm ran 200 measured scans in alternating blocks of 20 on an interactive
Apple M2 Max. Crystal ran with `--release`, one reader, and Boehm enabled. Its scan
and RowBinary timers follow the probe boundaries above. ClickHouse ran
`SELECT items FROM native_items FORMAT RowBinary` with `max_threads=1`,
`max_block_size` set to the rows per mark, `preferred_block_size_bytes=0`, and
`checksum_on_read=1`. The query, query condition, uncompressed, and filesystem
caches were disabled. Server timing came from `X-ClickHouse-Summary.elapsed_ns`
with `wait_end_of_query=1` and a 1 MiB response buffer. It covers the SQL
pipeline and RowBinary output. [Pinned HTTP handler](https://github.com/ClickHouse/ClickHouse/blob/d8d8150260a9f460d7b2b80856e27fdecd1cefd4/src/Server/HTTPHandler.cpp)

| Positive marks | Crystal legacy read + RowBinary p50 / p95 (ms) | Crystal columnar read p50 / p95 (ms) | Crystal columnar read + RowBinary p50 / p95 (ms) | ClickHouse SQL p50 / p95 (ms) | Crystal legacy / columnar median Boehm read bytes |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 25.293 / 33.886 | 0.483 / 0.616 | 1.251 / 1.674 | 0.816 / 1.206 | 48,085,808 / 1,146,576 |
| 64 | 27.611 / 33.381 | 2.947 / 3.566 | 3.726 / 4.537 | 2.073 / 2.865 | 49,515,056 / 2,472,152 |

Separate logged queries confirmed one selected part, 8,192 rows from the
main reader, and 4 or 64 selected marks and compressed blocks. In independent
part copies, both Crystal read paths and ClickHouse rejected the same checksum
byte flip in a selected frame. ClickHouse returned the exact original bytes
with its checksum check disabled for that control. The Crystal columnar path
also skipped a corrupted `pk` frame when it read the first `items` mark.

A third native part used
`Array(Tuple(samples Array(Nullable(Float64)), labels Array(Nullable(String))))`
with `WithSizeStream`. Both readers matched all 5,204 RowBinary bytes across
eight marks with signed zero, a NaN payload, NULLs, empty arrays, and binary
strings. Retained marks and out-of-order reads also matched on all three
fixtures. The direct C++ `readRows` comparison remains open pending a matching
`dbms` build and a nested schema in the harness.

### Coalesced adjacent lanes

Replay the same fixture SQL with ClickHouse 26.12.1.1601
(`8390a3a54742e6e06a73af9dc55332f8aec05ecb`) and compare the recursive mark
probe at baseline `91c8838` and with lane coalescing. The same two original
parts were used throughout. Each selected `items` mark spans one complete LZ4
frame. Coalescing lets the existing whole-frame path expand it directly into
one detached buffer, with read-only slices for the lanes. Every read still scans
all the current frame headers. The recursive normalizer still builds and copies
its output lanes.

Crystal 1.22.3 ran with `--release`, one reader, and Boehm enabled on an
interactive Apple M2 Max. Each arm collected 200 samples in alternating blocks
of 20, with six warmup pairs per block. Reader open and admission, the forced
GC before each sample, sink creation, and the final oracle comparison were
outside the timers. Both builds returned the same 8,192 rows and 176,096
RowBinary bytes in every sample.

ClickHouse timed `SELECT items FROM default.native_items FORMAT RowBinary`
in a separate run on the same host. It used `max_threads=1`,
`max_block_size` equal to the rows per mark, `preferred_block_size_bytes=0`,
and `checksum_on_read=1`. The query, query condition, uncompressed, and
filesystem caches were disabled. Each layout used 20 warmups and 200
measured queries. The same independent oracle verified row order on every
response. The SQL timer came from `X-ClickHouse-Summary.elapsed_ns` with
`wait_end_of_query=1`. It includes the SQL pipeline and RowBinary.
[Pinned server timer](https://github.com/ClickHouse/ClickHouse/blob/8390a3a54742e6e06a73af9dc55332f8aec05ecb/src/Server/HTTP/WriteBufferFromHTTPServerResponse.cpp#L61-L66)

| Marks | Crystal read p50 / p95 before (ms) | Crystal read p50 / p95 after (ms) | Crystal read + RowBinary p50 / p95 before (ms) | Crystal read + RowBinary p50 / p95 after (ms) | ClickHouse SQL p50 / p95 (ms) | Median Boehm read bytes before → after |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 0.379 / 0.446 | 0.356 / 0.425 | 1.031 / 1.143 | 0.996 / 1.100 | 1.358 / 1.672 | 1,146,512 → 891,328 |
| 64 | 2.325 / 2.645 | 2.143 / 2.412 | 3.002 / 3.344 | 2.830 / 3.098 | 2.242 / 3.042 | 2,470,816 → 1,787,576 |

The logged control selected 4 or 64 marks and read all 8,192 rows from one
reader. ClickHouse counted 8 or 128 compressed buffer blocks in its SQL
pipeline. A direct storage comparison for this schema still requires a
nested `readRows` probe.

Both parts and an eight-mark `WithSizeStream` control matched their
independent oracles after reading marks in reverse order, dropping the
reader, and collecting garbage. In part copies, a changed checksum in the
selected LZ4 frame rejected the read. A changed checksum in an unrelated
frame stayed lazy, and a malformed header in that frame rejected the same
read even with the modification time restored. The two measured parts passed
`CHECK TABLE` again afterward, and all three part manifests matched. The 89
focused columnar, compressed transport, and physical context specs passed in
default and release builds.

### Borrowed normalized lanes

The one-mark reader passes its admitted columnar plan to the existing
normalizer. Each normalized lane can use the checked read-only callback
slice and retain the detached physical window. The normalizer still visits
one complete callback per role and accounts for every wire byte.

ClickHouse 26.12.1.1603-testing (`0cd88db4d764b8e4fba8890a8c41baba42b64ab1`)
wrote fresh four- and 64-mark parts with the documented fixture SQL. Both
Crystal builds used those same parts and matched the 176,096-byte oracle in
every sample. Each selected `items` mark occupied one complete LZ4 frame.
The probe used one reader, Crystal 1.22.3 `--release`, and Boehm on an
interactive Apple M2 Max. It alternated builds in blocks of 20 for 200
measured samples per build and layout. Reader admission, forced GC before
each sample, sink creation, and the final oracle comparison were outside
the timed regions.

ClickHouse used the same SQL settings as the coalesced-lane run, with 20
warmups and 200 measured queries per part. Every response matched the
independent oracle. The diagnostic query logs confirmed one reading thread
and 8,192 rows on each part, with one compressed block per selected mark
(four or 64).
Its server timer includes SQL execution and RowBinary.
A direct storage-engine comparison still requires a nested `readRows` probe.
[Pinned server timer](https://github.com/ClickHouse/ClickHouse/blob/0cd88db4d764b8e4fba8890a8c41baba42b64ab1/src/Server/HTTP/WriteBufferFromHTTPServerResponse.cpp#L62-L67)

| Marks | Crystal read p50 / p95 before → after (ms) | Crystal read + RowBinary p50 / p95 before → after (ms) | ClickHouse SQL p50 / p95 (ms) | Median Boehm read bytes before → after |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 0.370 / 0.443 → 0.333 / 0.435 | 1.023 / 1.143 → 0.972 / 1.112 | 0.601 / 0.665 | 891,912 → 335,016 |
| 64 | 2.197 / 2.388 → 2.140 / 2.327 | 2.879 / 3.083 → 2.818 / 3.008 | 1.677 / 1.761 | 1,784,720 → 1,127,296 |

Against baseline `f142f0d`, the median Boehm allocation during reading fell
62.4% and 36.8%. The read median fell in all ten paired blocks at four marks
and in eight of ten at 64 marks. With RowBinary included, the Crystal p50
used 1.62× and 1.68× the time of the corresponding ClickHouse SQL run.

A release build also read both parts in reverse mark order, dropped the
reader, forced a GC, and serialized the retained marks in original order.
The same check matched an independent 672-byte oracle for a four-mark native
`Array(Tuple(label String, score Nullable(Float64)))` part with
`WithSizeStream`, NULLs, empty arrays and strings, and binary strings.
The focused spec verifies lane address and owner identity, including
ownership of empty lanes. Both ownership assertions fail on `f142f0d`.
A checksummed malformed String size callback still raises the same
truncation error on the legacy and columnar readers. All 114 focused columnar,
transport, physical-context, and marked-read specs passed in default and
release builds.

### Prepared columnar normalization

A reader opened with `columnar: true` keeps the validated physical plan,
logical roles, ordered callbacks, and setup workspace bound for its selected
column. Only the reader's original columnar plan can use that setup. The
normalizer detaches callback names returned to callers and includes the
prepared setup in its retained workspace estimate. Each read still validates
the live frame headers and selected checksums, visits the callback events in
order, and charges the operation's codec and transport budgets.

An instrumented `abe9b92` build constructed one physical plan and callback
roster at open and rebuilt both for every mark. On the 64-mark part those
rebuilds took about 214 µs of a 2.916 ms diagnostic read, and the repeated
metadata census took another 10 µs. The throughput builds omit those timers.

ClickHouse 26.12.1.1606-testing (`e0ecc807c076201dd4653bd2f4c3faed4688d4d9`)
wrote fresh four- and 64-mark parts with the same fixture SQL. Each selected
mark occupied one LZ4 frame. Both builds read 8,192 rows and matched the same
176,096-byte independent RowBinary oracle on every sample. The single-reader
probe used Crystal 1.22.3 `--release` with Boehm on an Apple M2 Max, with 200
samples per build and layout in alternating 20-sample blocks. It timed each
fresh open separately. Forced GC before open and read, sink allocation, and
oracle comparison were outside the latency intervals. Open plus read uses
each sample's summed intervals before computing percentiles.

| Marks | Read p50 / p95 before → after (ms) | Open + read p50 / p95 before → after (ms) | Read + RowBinary p50 / p95 before → after (ms) | Median Boehm read bytes before → after |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 0.363 / 0.441 → 0.338 / 0.417 | 0.698 / 0.836 → 0.655 / 0.780 | 1.077 / 1.215 → 1.103 / 1.241 | 333,720 → 305,528 |
| 64 | 2.304 / 2.620 → 2.100 / 2.533 | 2.664 / 2.974 → 2.434 / 2.899 | 2.996 / 3.362 → 2.859 / 3.406 | 1,128,592 → 726,376 |

Read p50 fell in eight of ten paired blocks at four marks and ten of ten at
64 marks. The median write interval rose from 0.711 to 0.754 ms at four marks
and from 0.695 to 0.758 ms at 64. The four-mark open plus read plus RowBinary
median stayed near 1.42 ms. At 64 marks it fell from 3.367 to 3.206 ms and
its p95 rose from 3.693 to 3.819 ms.

A diagnostic release build toggled the prepared setup at open in one
executable. Across 100 oracle-checked samples per mode and layout, writer p50
changed by +0.17% and +0.26% at 4 and 64 marks. Read plus RowBinary p50 fell
by 1.92% and 7.55%, respectively. The larger writer increase in the separate
builds did not reproduce with the same machine code. Its cause remains open.

The same ClickHouse build served the two parts over HTTP after `ATTACH PART`.
All 11 original files matched their fixture hashes, and `CHECK TABLE` passed
before and after the run. `SELECT items ... FORMAT RowBinary` used
`max_threads=1`, `checksum_on_read=1`, and 20 warmups followed by 200 samples per
layout. The query log reported 8,192 rows and exactly 4 or 64 decompressed
frames per query. Every response matched the independent RowBinary oracle.

| Marks | ClickHouse SQL + RowBinary p50 / p95 (ms) | Crystal read + RowBinary latency / ClickHouse (p50 / p95) |
| ---: | ---: | ---: |
| 4 | 0.717 / 0.755 | 1.54× / 1.64× |
| 64 | 2.005 / 2.153 | 1.43× / 1.58× |

The ClickHouse interval uses the server's `X-ClickHouse-Summary.elapsed_ns`
with `wait_end_of_query=1` and a 1 MiB output buffer. It includes server SQL
execution and RowBinary formatting. Crystal starts its measured interval
with an open reader. A direct comparison with `readRows` for this nested
type remains open. [ClickHouse response timer](https://github.com/ClickHouse/ClickHouse/blob/e0ecc807c076201dd4653bd2f4c3faed4688d4d9/src/Server/HTTP/WriteBufferFromHTTPServerResponse.cpp#L62-L67)

The 114 focused specs passed in default and release builds. They cover live
header and checksum errors, retention after GC, and exact budget boundaries.
The roster isolation assertion rejects a control that copies the array but
shares its String payloads.

### Scoped columnar mapping

`each_columnar_mark` holds a shared `data.bin` mapping across a selected
window. Each mark opens and checks the current descriptor, scans the live
frame headers, and checksums the touched payloads. The cache reuses pages
only for the same file identity, size, and modification time. A same-size
replacement disables reuse for the rest of the window. Decoded marks own
their buffers and can outlive the mapping. The mapping closes on exit from
the scan scope.

On the 64-mark fixture, diagnostic instrumentation attributed 0.720 ms of
the independent scan's 1.960 ms median to `File.open`, 0.337 ms to live
header checks, and 0.194 ms to mapping and unmapping. Combining the two
adjacent size loads in the header pass gave inconsistent results in the
throughput runs. The scoped mapping targets repeated mapping work.
The diagnostic run at 64 marks dropped from 64 maps and unmaps to one of
each, with 64 file opens, stats, and LZ4 decodes. A callback that raised on
the first mark left one map and one unmap and propagated its exception.

ClickHouse 26.12.1.1610-testing (`5e73a1d380dd408b03fba301e1d2085414d36610`)
wrote both 8,192-row layouts using the fixture above. Each selected
mark occupied one LZ4 frame. Each trial used one Crystal 1.22.3 release
executable and ran 50 measured pairs per block in `independent`, `scoped`,
`scoped`, `independent` order for each layout, with six warmup pairs per
block and Boehm enabled. Each scan matched the 176,096-byte independent
RowBinary oracle. The reader opens are outside the timers. Both trials
ran on an interactive Apple M2 Max host.

```sh
crystal build --release benchmarks/compact_columnar_mark_probe.cr -o "$run/probe"
for mode in independent scoped scoped independent; do
  "$run/probe" "$part" items "$oracle" 50 "$mode"
done
```

| Trial | Marks | Read p50 / p95 independent → scoped (ms) | Read + RowBinary p50 / p95 independent → scoped (ms) | Median Boehm read bytes independent → scoped |
| --- | ---: | ---: | ---: | ---: |
| Prototype | 4 | 0.320 / 0.391 → 0.300 / 0.379 | 0.996 / 1.084 → 0.978 / 1.072 | 308,576 → 309,120 |
| Prototype | 64 | 1.967 / 2.155 → 1.482 / 1.654 | 2.648 / 2.838 → 2.169 / 2.350 | 723,664 → 722,248 |
| Final | 4 | 0.332 / 0.397 → 0.302 / 0.374 | 1.028 / 1.120 → 0.998 / 1.085 | 307,408 → 310,552 |
| Final | 64 | 2.191 / 2.637 → 1.851 / 2.042 | 2.916 / 3.514 → 2.717 / 2.965 | 722,864 → 724,720 |

At 64 marks, read p50 fell by 24.7% in the prototype trial and 15.5% in
the final trial. The measured RowBinary write median at 64 marks was close
in the prototype trial (0.681 and 0.684 ms) and differed in the final trial
(0.726 and 0.867 ms). The cause of that difference is open.

The same parts were attached to a local ClickHouse server and passed
`CHECK TABLE` before and after 200 timed queries per layout. The query log
confirmed 8,192 rows and 4 or 64 decompressed frames. Every query used
`max_threads=1` and `checksum_on_read=1` and returned the same RowBinary.

| Marks | ClickHouse SQL + RowBinary p50 / p95 (ms) | Prototype Crystal / ClickHouse (p50 / p95) | Final Crystal / ClickHouse (p50 / p95) |
| ---: | ---: | ---: | ---: |
| 4 | 0.641 / 0.714 | 1.53× / 1.50× | 1.56× / 1.52× |
| 64 | 1.717 / 1.832 | 1.26× / 1.28× | 1.58× / 1.62× |

ClickHouse measures server SQL execution and formatting via
`X-ClickHouse-Summary.elapsed_ns` with `wait_end_of_query=1` and a 1 MiB
output buffer. The server queries ran in a separate time slot. The direct
nested `readRows` comparison remains open.
[ClickHouse response timer](https://github.com/ClickHouse/ClickHouse/blob/5e73a1d380dd408b03fba301e1d2085414d36610/src/Server/HTTP/WriteBufferFromHTTPServerResponse.cpp#L62-L67)

All 137 focused examples passed in default and release builds. The mark
window test crosses the signed 8-bit boundary, reenters the reader, compares
transport charges, and retains results through GC. The same-size, same-mtime
replacement test fails when the cache's file identity guard is removed.

### RowBinary from validated columnar lanes

The recursive serializer walks the mark's validated Array and String offsets
and exact-width numeric lanes directly. The constructor admits those extents
before a mark can be serialized. RowBinary keeps the ordered `IO` calls,
including empty strings, VarUInt lengths, and Nullable flags. A NULL omits its
child bytes. The separately exposed columnar views check caller-supplied
indices and ranges.

ClickHouse 26.12.1.1629-testing (`9fef8bbd8b3ce200c02121eac0ab57813941a422`)
wrote the four- and 64-mark Compact parts from the same fixture SQL. Each
selected mark occupies one LZ4 frame. Both parts match the independent
176,096-byte RowBinary oracle for 8,192 rows.

The writer experiment used both serializers in one Crystal 1.22.3 release
executable with Boehm enabled and one reader. Each pair used fresh columnar
readers and balanced the route order across adjacent groups of four pairs.
The scan uses `each_columnar_mark`. Reader admission, the forced GC before
each sample, sink allocation, and oracle verification are outside the
latency intervals. The per-sample total adds scan and writer intervals. The
writer receives the whole decoded mark sequence and an equally sized
`IO::Memory` sink in both arms. Every sample checks the complete oracle.
The 200-pair run processed 64 marks first. A separate 50-pair run processed
four marks first and reproduced the reduction for both layouts.

| Marks | RowBinary p50 / p95 before → after (ms) | Read + RowBinary p50 / p95 before → after (ms) | Median Boehm read bytes before → after |
| ---: | ---: | ---: | ---: |
| 4 | 0.707 / 0.740 → 0.635 / 0.667 | 0.969 / 1.017 → 0.899 / 0.945 | 311,416 → 311,224 |
| 64 | 0.744 / 0.837 → 0.667 / 0.747 | 2.333 / 2.654 → 2.273 / 2.536 | 725,936 → 726,072 |

The writer was faster in 200 of 200 pairs at four marks and 196 of 200 pairs
at 64 marks. Read p50 was 0.261 → 0.260 ms at four marks and 1.561 → 1.574 ms
at 64 marks. A separate 30-sample diagnostic on the baseline reader measured
2.155 ms median read time at 64 marks. The median stage times were 1.067 ms
for `File.open`, 0.367 ms for path preflight, 0.114 ms for all live frame
headers, 0.027 ms for selected payload checksums, and 0.155 ms for LZ4. Each
scan opened and checked 64 descriptors and used one mapping. This diagnostic
adds stage timers and is separate from the latency comparison.

The parts passed `CHECK TABLE` on the same ClickHouse build before and after
200 timed queries per layout with 20 warmups. The timed queries projected
only `items` with one reader, `checksum_on_read=1`, `pread`, a warm mark
cache, `log_queries=0`, and query result, query condition, uncompressed,
and filesystem caches disabled. The block row limit matched the granule
size. Every response matched the same RowBinary oracle. A logged control
per layout confirmed a mark cache hit, 8,192 rows, and 249,820 reported read
bytes. The control selected and decompressed the same 4 or 64 frames as the
Crystal scan.

| Marks | ClickHouse SQL + RowBinary p50 / p95 (ms) | Crystal / ClickHouse (p50 / p95) |
| ---: | ---: | ---: |
| 4 | 0.656 / 0.751 | 1.37× / 1.26× |
| 64 | 1.769 / 2.225 | 1.28× / 1.14× |

Server timing used `X-ClickHouse-Summary.elapsed_ns` with
`wait_end_of_query=1` and a 1 MiB response buffer in a separate time slot.
Direct nested C++ `readRows` latency remains unmeasured. With the mark cache
disabled and query logging enabled together, server p50 / p95 were
1.029 / 1.335 ms at four marks and 2.812 / 3.575 ms at 64 marks.
[ClickHouse HTTP response buffering](https://clickhouse.com/docs/concepts/features/connect-to-clickhouse/protocols/http#response-buffering)

All 137 focused examples passed in default and release builds. Native-part
checks exercised an injected `IO` failure after a partial row, checked the
emitted prefix and read-only slices, and verified that closed and read-only
memory sinks raise. The focused specs also exercise nested strings, multi-byte
VarUInt lengths, empty arrays, and selected-frame checksum failures.

### Fresh descriptors for scoped Compact mappings

On Unix, the scoped reader gets type and size from one non-following path
lookup before charging file bytes. It then opens a fresh read-only descriptor
for each mark. `O_NOFOLLOW` protects the final path component at open time,
and `O_NONBLOCK` keeps a substituted FIFO from blocking before `fstat` rejects
it. In this earlier version, a link substituted after the path lookup could
consume its file-byte reservation before open rejected it. See the updated
[scan accounting](#scan-budgets-and-frame-cursor) below. The scan uses the
descriptor directly for `fstat`, mapping, and close.
Mapping reuse still requires matching descriptor identity, size, and mtime.
The scan checks live frame geometry and each selected frame's checksum before
decoding. A file made unreadable between callbacks fails the next open.

The measurement used the same four- and 64-mark Compact MRK4 parts and the
same independent 176,096-byte RowBinary oracle as the preceding experiment.
The parts contain 8,192 rows of `Array(Tuple(x UInt32, y Nullable(Int32)))`.
Two Crystal 1.22.3 release executables with Boehm enabled compared `86da576`
with scoped descriptors. They used one reader and balanced baseline and
candidate order over ten process pairs per layout, with six warmups and 20
samples per process. Each sample checked the mark and row counts and the full
RowBinary output. Fresh reader admission, forced GC, sink allocation, and
oracle comparison were outside the scan and writer timers.

| Marks | Read p50 / p95 before → after (ms) | Read + RowBinary p50 / p95 before → after (ms) | Median Boehm read bytes before → after |
| ---: | ---: | ---: | ---: |
| 4 | 0.243 / 0.320 → 0.236 / 0.289 | 0.814 / 0.893 → 0.810 / 0.868 | 302,832 → 302,064 |
| 64 | 1.420 / 1.592 → 1.292 / 1.489 | 2.008 / 2.196 → 1.904 / 2.158 | 726,536 → 704,568 |

Repeating the run with four marks first gave 64-mark read p50 / p95 of
1.382 / 1.493 → 1.252 / 1.371 ms and read + RowBinary of 1.962 / 2.093 →
1.832 / 1.956 ms. Four-mark read + RowBinary p50 changed by less than 1% in
both runs, with p95 moving in opposite directions. Reader admission p50 in
the primary candidate run was 0.240 ms at four marks and 0.277 ms at 64.

A separate 60-sample diagnostic per arm on 64 marks counted 64 opens, 64
descriptor stats, 64 checksum checks, 64 LZ4 frames, one mmap, and one unmap
per scan. The single-reader diagnostic shares its counters across OS threads
so a fiber that resumes on another thread after a syscall keeps recording
the same scan. Median path preflight decreased from 0.212 to 0.131 ms.
Opening the files remained the largest measured stage at 0.664 ms on the
candidate.

The pinned ClickHouse 26.12.1.1629-testing server read both parts with one
thread, `checksum_on_read=1`, `pread`, warm mark cache, and query logging and
result, condition, uncompressed, filesystem, and userspace page caches
disabled. Both parts passed `CHECK TABLE` before and after the timed runs.
Each layout ran 20 warmups and 200 measured queries with exact RowBinary
comparison. A logged control per layout confirmed the mark-cache hit, 8,192
rows, 249,820 logical read bytes, and the same 4 or 64 compressed blocks.
The server timer used `X-ClickHouse-Summary.elapsed_ns` with buffered HTTP
responses. The ratios use Crystal's primary read + RowBinary result and
ClickHouse's SQL + RowBinary response. Direct nested C++ `readRows` timing
remains open.
[ClickHouse response timer](https://github.com/ClickHouse/ClickHouse/blob/9fef8bbd8b3ce200c02121eac0ab57813941a422/src/Server/HTTP/WriteBufferFromHTTPServerResponse.cpp#L62-L67)

| Marks | ClickHouse SQL + RowBinary p50 / p95 (ms) | Crystal / ClickHouse (p50 / p95) |
| ---: | ---: | ---: |
| 4 | 0.685 / 0.803 | 1.18× / 1.08× |
| 64 | 1.764 / 1.879 | 1.08× / 1.15× |

All 151 focused examples passed in default and release builds. The direct
symlink-open example fails on the baseline and passes with the scoped
descriptor. Separate checks exercised permission revocation between marks,
FIFO replacement under a bounded watchdog, invalid frame data, reentry, and
the order of file-byte charges. The recursive scan also passed the compiler's
no-codegen check for Linux x86-64.

### Scan budgets and frame cursor

For a contiguous `each_columnar_mark` scan, a retained `data.bin` mapping
costs its file size once, in addition to reader admission. The charge occurs
after the scoped descriptor opens and passes validation, before mapping.
An open failure consumes no mapping bytes. A replacement that disables
mapping reuse and each subsequent fallback mapping incur a fresh charge.
A nested or later invocation owns another cursor and mapping. The reader's
budget remains cumulative, including work charged before errors. Independent
`read_columnar_mark` calls retain their per-call charges.

For coalesced lanes the cursor keeps at most one private decoded LZ4 or ZSTD
frame across callbacks. Ordered disjoint intervals can overlap a prior frame
only at the prior interval's trailing edge. Each mark reopens the path,
validates all live frame headers and checks the selected payloads, including
cache hits. Reuse requires matching physical and logical bounds, method and
verified CityHash128. A valid rewrite with a new checksum triggers a decode.
Marks own detached results. The cursor charges decoded bytes for misses,
including nested work for Multiple, and keeps per-mark result and record
charges. Multiple and nonadjacent ranges do not use decoded frame reuse.
The cache is scoped to a scan and provides no concurrent-write snapshot.

Run the deterministic work probe with a writable scratch directory in
`TMPDIR`.

```sh
crystal run benchmarks/compact_frame_cursor_probe.cr -Dwithout_mt -Dread_rows_profile
```

The probe constructs 15 Compact MRK4 layouts for
`Array(Tuple(x UInt32, y Nullable(Int32)))`, computes touched frames from
the physical stride, and checks exact ordered RowBinary against a separate
encoder. All 15 passed under the original 256 MiB file and 64 MiB decode
limits. At 65,536 rows and 256 marks, the baseline stopped after 169 marks
at the file limit for all three frame sizes. With only that limit raised,
the 256 KiB case stopped after 252 marks at the decode limit. The table
uses complete baseline runs with limits raised where necessary. Charges
exclude admission.

| Rows / marks | Frame size | LZ4 calls before → after | File bytes before → after | Decoded bytes before → after |
| ---: | ---: | ---: | ---: | ---: |
| 8,192 / 256 | 256 KiB | 256 → 1 | 50,272,512 → 196,377 | 50,069,504 → 195,584 |
| 65,536 / 256 | 16 KiB | 319 → 96 | 402,784,256 → 1,573,376 | 5,210,112 → 1,564,672 |
| 65,536 / 256 | 64 KiB | 271 → 24 | 402,286,592 → 1,571,432 | 17,678,336 → 1,564,672 |
| 65,536 / 256 | 256 KiB | 261 → 6 | 402,166,784 → 1,570,964 | 68,075,520 → 1,564,672 |

With shared frames, a separate release timing run used the same scoped
reader and independent oracle as the work probe, with the timers from
`compact_columnar_mark_probe`. Four alternating process pairs gave 80
measured samples per arm per layout after six warmups per process.
Both layouts have 8,192 rows, 256 marks and 64,512 output bytes. Every
sample retained the marks and checked the full serialized result.

| Frame size | Read p50 / p95 before → after (ms) | Read + RowBinary p50 / p95 before → after (ms) | Median Boehm read bytes before → after |
| ---: | ---: | ---: | ---: |
| 64 KiB | 20.939 / 25.456 → 9.821 / 12.447 | 21.353 / 25.925 → 10.286 / 12.987 | 18,615,008 → 2,056,408 |
| 256 KiB | 48.444 / 60.356 → 17.341 / 18.418 | 48.849 / 60.905 → 17.809 / 18.845 | 51,972,352 → 2,056,584 |

These synthetic layouts test cross-mark sharing. The native controls below
use different physical boundaries and do not measure this speedup.

#### Native one-reader comparison

ClickHouse 26.12.4.8 regenerated the two 8,192-row fixtures above. A dense
64-mark control changes the array length to `number % 5 + 8` and sets both
compression block sizes to 1 MiB. All three layouts have separate frames
for successive marks. The server and Crystal inputs matched by SHA-256 for
both `data.bin` and `data.mrk4`. The server passed `CHECK TABLE` before and
after the queries. Every sample matched ordered RowBinary (176,096 bytes
for the standard parts, 679,913 bytes for the dense control).

Crystal 1.22.3 used the release build of `compact_columnar_mark_probe`
in `scoped` mode with Boehm enabled, comparing the source of `1800f46`
with the cursor. Five alternating process pairs per layout used six warmups
and 20 measured samples per process. Reader admission, forced GC, sink
construction and the output comparison are outside the timers. The server
ran `SELECT items FROM table_name FORMAT RowBinary` with one thread,
`checksum_on_read=1`, pread, uncompressed and query caches disabled,
`wait_end_of_query=1` and a 1 MiB response buffer. Each layout used 20
warmups and 200 samples of the HTTP summary's `elapsed_ns`. The server timer
includes SQL execution and response formatting. These numbers do not
isolate the C++ storage reader.

| Marks | Crystal read p50 / p95 before → after (ms) | Crystal read + RowBinary before → after (ms) | CH SQL + RowBinary p50 / p95 (ms) |
| ---: | ---: | ---: | ---: |
| 4 | 0.362 / 0.454 → 0.371 / 0.520 | 1.132 / 1.323 → 1.155 / 1.366 | 0.988 / 1.233 |
| 64 | 1.700 / 1.981 → 1.694 / 1.922 | 2.480 / 2.888 → 2.492 / 2.797 | 1.388 / 3.576 |
| 64 dense | 2.209 / 2.543 → 2.062 / 2.329 | 5.055 / 5.737 → 4.767 / 5.130 | 2.517 / 2.797 |

The standard four-mark control regressed in this run. At 64 marks the
standard read median moved by less than 1%. Median read allocations rose
from 307,464 to 309,704 bytes, 703,136 to 708,320 bytes and 1,261,400 to
1,268,648 bytes respectively. In that version the cursor checked geometry twice
to distinguish an index refresh from a charged validation. Rechecking a
shared payload after every callback also remains part of this API.

#### One live header pass per mark

The scoped MRK4 reader seeds the cursor with the frame index admitted at
open. Each coalesced mark validates the live headers against that index in
one charged pass, starting with the first mark. The cursor reuses the index
only on a complete match. It never modifies the reader's admitted index.
The strict validator for callers that require a particular geometry still
rejects mismatches.

On a mismatch the cursor rebuilds its own index from the live mapping.
This exceptional path can revisit headers. The records already inspected
through the first mismatch count once, unused reservations are returned,
and the fresh scan charges any remaining headers in order. Custom frame
sizes outside the packed descriptor range also use the rebuild path.
A successful header check does not replace the checksum of a selected frame.

A separate instrumented build counted frame-index header reads during
`each_columnar_mark` against `fd0f603`, excluding reader admission and
codec-internal reads. All three scans matched their RowBinary oracles.

| Marks | Physical frames | Header reads before → after | Selected checksums, both | Transport records, both |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 8 | 64 → 32 | 4 | 84 |
| 64 | 128 | 16,384 → 8,192 | 64 | 9,024 |
| 64 dense | 128 | 16,384 → 8,192 | 64 | 9,024 |

A differential check compared the original and updated cursor on six
literal LZ4 frames. It varied the record limit from 6 through 14, testing
the unchanged stream, four changed layouts and a one-byte mutation at
each of 186 offsets. All 1,719 cases matched on output or exception class
and message, consumed records, decoded bytes and result bytes.
`spec/compact_scan_frame_cursor_spec.cr` covers the budget boundary,
replacement geometry, a malformed later header and mutated seed descriptors.

The uninstrumented release runs used the three 26.12.4.8 layouts and
timer boundaries above. The second run reversed layout order and initial
arm. Each run had five alternating process pairs per layout, six warmups
and 20 measured samples per process. The table pools 200 samples per
Crystal arm and layout. The server used the same data and marks, compared
byte for byte. The server run used a persistent HTTP connection, 20
warmups and 200 measured queries per layout. Every response matched the
oracle. Timings are milliseconds, p50 / p95.

| Marks | Crystal read before → after | Crystal read + RowBinary before → after | CH SQL + RowBinary |
| ---: | ---: | ---: | ---: |
| 4 | 0.312 / 0.411 → 0.306 / 0.371 | 0.963 / 1.163 → 0.952 / 1.060 | 0.733 / 0.900 |
| 64 | 1.411 / 1.597 → 1.380 / 1.678 | 2.068 / 2.277 → 2.037 / 2.467 | 0.819 / 0.962 |
| 64 dense | 1.811 / 2.152 → 1.743 / 2.058 | 4.094 / 4.752 → 4.033 / 4.752 | 1.563 / 1.738 |

Median read allocations fell from 311,024 to 307,784 bytes at four marks,
708,424 to 703,584 bytes at 64 marks and 1,267,536 to 1,262,632 bytes on
the dense part. Dense read medians improved in nine of ten process pairs.
The standard layouts improved in six of ten each, with median effects
changing sign between runs. The standard 64-mark read p95 rose by 5.1%.
Halving header visits does not establish a general latency improvement.

#### One geometry pass per immutable scan

For an ordinary Compact MRK4 reader opened with `columnar: true`, the
default remains strict. It reopens the current path and checks live frame
geometry for each mark. Opt in only when the caller can keep the admitted
part and its metadata unchanged for the entire call, including callbacks.

```crystal
reader.each_columnar_mark(0, reader.mark_count, immutable: true) do |mark|
  mark.write_row_binary(output)
end
```

Each nonempty call binds a new read-only mapping to a private copy of the
admitted frame descriptors. It checks the complete geometry before the
first callback, even for a subrange. Subsequent marks use that mapping
without reopening the path. Never truncate or modify a mapped file during
the scan. Path replacement need not be detected and the mapping provides
no snapshot isolation. An empty selection opens nothing.

Both modes verify the checksum of each touched frame, including a cached
boundary frame. Untouched payloads remain lazy. Nested calls have separate
cursors and share the reader's cumulative transport budget. Returned marks
own their data beyond the callback. The work probe above checks both modes
on 15 layouts, including shared frames. It requires one mapping, exact
file and record charges, the expected LZ4 count and decoded bytes, and
identical RowBinary.

On the three native 26.12.4.8 parts above, a separately instrumented build
counted frame-index header reads after admission. The four-mark scan went
from 32 to 8 header reads and 84 to 60 transport records. Both 64-mark
scans went from 8,192 to 128 header reads and 9,024 to 960 records.
Selected checksums stayed at 4, 64 and 64 respectively. The hashes of
`data.bin`, `data.mrk4` and the RowBinary oracles matched the previous run.

For the uninstrumented comparison, build the release probe above and run
`compact_columnar_mark_probe PART items ORACLE 20 compare`. It alternates
strict and immutable on fresh readers after admission. Set
`PROBE_REVERSE=1` to reverse the initial order. Two runs in opposite layout
order used five processes each per layout with six warmup pairs and 20
measured pairs per process (200 samples per mode and layout). Mapping,
descriptor copy and validation are timed. Boehm remained enabled.
The server used the same query, settings and HTTP summary timer as above,
with 20 warmups and 200 measured responses per layout. The last two
columns compare output-producing paths with different boundaries.
The server includes SQL execution and the Crystal timer excludes reader
admission. All timings are p50 / p95 in milliseconds.

| Marks | Strict read | Immutable read | Strict + RowBinary | Immutable + RowBinary | CH SQL + RowBinary |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 0.314 / 0.360 | 0.256 / 0.292 | 1.103 / 1.187 | 1.043 / 1.115 | 0.749 / 0.946 |
| 64 | 1.778 / 2.171 | 0.526 / 0.887 | 2.618 / 3.063 | 1.398 / 1.764 | 0.956 / 1.213 |
| 64 dense | 1.987 / 2.279 | 0.822 / 0.921 | 4.808 / 5.214 | 3.632 / 3.836 | 1.977 / 2.321 |

Read medians improved in all ten processes per layout. Median read
allocations rose from 310,272 to 311,736 bytes, 705,640 to 713,016 bytes
and 1,261,536 to 1,270,512 bytes respectively. The immutable path trades
a scan-local copy of the frame descriptors for fewer path opens and
geometry checks. It still trails the server on median latency including
RowBinary on all three layouts. Treat the server gaps as run-specific.
An earlier control during development had server medians of 1.889, 1.151
and 1.642 ms, showing substantial host variability.

#### Recursive RowBinary output from Compact marks

`CompactColumnarMark#write_row_binary(io)` consumes validated numeric,
string, null-map and offset slices. The previous writer already used
these lanes. Its remaining overhead included a separate IO operation for
each scalar, length byte and null flag. The new writer interleaves fields
in a 4 KiB stack buffer shared by the recursive calls for one mark. It
writes numeric roots directly, copies adjacent numeric array elements as
a run, and sends payloads of at least 4 KiB directly to the sink after
draining pending bytes. No schema-specific tuple layout is required.

Use a synchronous `IO` implementation. A custom sink that queues data for
later must copy the supplied bytes before returning from `write`. The
writer leaves the sink open and never flushes the caller's IO. It does
not roll back bytes the sink accepted before a failure. Repeating the
operation on a fresh sink serializes the complete mark again.

The benchmark compares the writer in `5231c0f` with this implementation.
Build the same `benchmarks/compact_columnar_mark_probe.cr` against each
source tree with `crystal build --release`, then run
`compact_columnar_mark_probe PART items ORACLE 20 immutable`. Each
sample uses a fresh reader with admission outside the timers, retains
the marks and writes all rows to a preallocated `IO::Memory`. The write
timer and allocation delta exclude sink creation. Total time sums the
read and write intervals. Total Boehm bytes include the sink. Every
output is compared byte for byte outside the timed section.

A separate synchronous counting sink compared every chunk with the
corresponding bytes from ClickHouse. On both strict and immutable scans,
IO write calls fell from 65,525 to 44 for four marks, 65,525 to 64 for
64 marks and 237,560 to 192 for the dense control. These counts include
the old sink's default handling of `write_byte`. Frame checksums and mark
validation remain in the reader.

The three native ClickHouse 26.12.4.8 layouts above matched the previous
`data.bin`, `data.mrk4` and RowBinary hashes. Two balanced runs reversed
process and layout order, each with ten process pairs per layout, six
warmups and 20 measured iterations per process. Tables pool 400 samples
per arm and layout. ClickHouse ran the same single-threaded SQL query
with checksums, pread and buffered HTTP responses as above. Each server
run used 20 warmups and 200 measured requests per layout. The server
timer covers SQL and formatting. It cannot isolate C++ serialization or
`readRows`. All latencies below are p50 / p95 in milliseconds.

| Marks | Write before | Write after | Read + write before | Read + write after | CH SQL + RowBinary |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 1.081 / 1.540 | 0.749 / 1.107 | 1.439 / 2.050 | 1.105 / 1.576 | 1.048 / 1.287 |
| 64 | 1.098 / 1.577 | 0.767 / 1.144 | 1.743 / 2.502 | 1.749 / 2.360 | 1.225 / 1.561 |
| 64 dense | 3.761 / 5.604 | 2.507 / 3.926 | 4.854 / 7.075 | 3.643 / 5.518 | 2.322 / 2.895 |

The write median fell in 19 of 20 process pairs on each layout. Read
p50 / p95 moved from 0.355 / 0.514 to 0.348 / 0.465 ms on four marks,
0.643 / 0.936 to 0.926 / 1.287 on 64 marks and 1.068 / 1.571 to
1.114 / 1.575 on dense data. The ordinary 64-mark total median was
effectively flat. The reader code was unchanged and the cause of that
read-time increase remains unresolved.

With Boehm enabled, the write-only allocation delta was 0 / 48 bytes
(p50 / p95) for both writers across all layouts. The gain comes with
fewer sink calls and no measurable reduction in median write allocations.
The table gives total Crystal allocation deltas in bytes and the server's
HTTP summary memory_usage in bytes. The latter measures tracked query
memory and cannot establish cumulative allocation traffic in ClickHouse.

| Marks | Crystal bytes before | Crystal bytes after | CH query memory |
| ---: | ---: | ---: | ---: |
| 4 | 494,912 / 500,784 | 489,264 / 497,904 | 5,316,780 / 5,316,780 |
| 64 | 896,744 / 897,104 | 886,992 / 893,568 | 5,316,844 / 5,316,844 |
| 64 dense | 1,952,256 / 1,954,640 | 1,948,864 / 1,953,264 | 5,628,031 / 5,628,031 |

#### Prepared RowBinary program and cursors

The reader now compiles the validated schema into a read-only sequence
once when constructing `CompactColumnarPlan`. Tuple fields appear in
order without a tuple instruction. A NULL skips the whole child program.
A nullable numeric leaf combines the flag and conditional scalar write.
Each array loop uses absolute child offsets and reuses a cursor at its
nesting depth. Numeric arrays retain the contiguous copy path. Compilation
walks the schema recursively, while execution iterates over instructions
without recursive calls per value.

Each call to `write_row_binary` owns its positions and end offsets. They
are reused across rows and sibling arrays. The first 64 cursor levels fit
on the stack. Programs requiring more levels use two arrays sized at
admission and allocated per invocation. A nested write from a synchronous
IO callback has its own state, and retry starts from the first row. The
reader still validates hidden children of NULLs and authenticates frames.

The matched release probe above compared `2060b48` with the prepared
program on Crystal 1.22.3, with Boehm enabled. Both runs used the same
three native 8,192-row parts, mark files and independent RowBinary bytes
as the previous measurements. Each layout used two opposite process
orders with ten alternating process pairs each, six warmups and 20
measured samples per process. Each arm produced 400 measured outputs per
layout. Every output matched byte for byte. Times are median / nearest-rank
p95 in milliseconds. The Crystal total sums immutable read and write time,
excluding reader admission and sink construction.

| Marks | Write before | Write after | Read + write before | Read + write after | CH SQL + RowBinary |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 0.557 / 0.595 | 0.265 / 0.287 | 0.812 / 0.884 | 0.519 / 0.579 | 0.763 / 0.908 |
| 64 | 0.568 / 0.642 | 0.275 / 0.332 | 1.086 / 1.576 | 0.831 / 1.259 | 0.975 / 1.222 |
| 64 dense | 1.800 / 1.940 | 0.921 / 1.015 | 2.698 / 2.918 | 1.812 / 2.029 | 1.864 / 2.187 |

Write medians improved in all 20 pairs per layout. Total medians improved
in 20, 15 and 20 pairs respectively. Read p50 moved from 0.256 to 0.259,
0.505 to 0.545 and 0.852 to 0.877 ms. Compare against the contemporaneous
baseline because absolute times varied substantially between sessions.

| Marks | Write bytes before → after | Total bytes before | Total bytes after |
| ---: | ---: | ---: | ---: |
| 4 | 0 / 48 → 0 / 0 | 490,880 / 497,744 | 489,616 / 497,264 |
| 64 | 0 / 0 → 0 / 0 | 891,736 / 895,984 | 890,104 / 897,296 |
| 64 dense | 0 / 48 → 0 / 48 | 1,949,296 / 1,955,136 | 1,950,160 / 1,954,976 |

Boehm allocation deltas include the sink only in the total column.
The writer reduced execution time with essentially unchanged allocation
traffic. A separate release control constructed the five-node plan from
the parsed type with a shared profile and limits. Ten alternating process
pairs each ran two warmup batches and ten timed batches of 1,000 plans.
Median construction time rose from 2.57 to 2.93 µs per plan, median
allocated bytes from 3,008 to 3,248, and the retained workspace census
from 516 to 636 bytes. This isolates plan construction from opening files.

ClickHouse 26.12.4.8 ran the same one-thread SQL and buffered HTTP
settings as above with checksum verification. Two runs in opposite layout
order each used 20 warmups and 200 measured requests per layout. All
`CHECK TABLE` results passed before and after each run. Reported query
memory was 5,316,908 bytes for both ordinary layouts and 5,628,159 bytes
for dense data at both percentiles. This metric is not cumulative allocated
bytes. Separate strict and immutable scans also matched each oracle.

The pooled Crystal p50 was lower on all three layouts, with a 3% higher
p95 on 64 ordinary marks. The server's two p50 values were 0.671 and
0.794 ms, 0.793 and 1.095 ms, and 1.702 and 1.969 ms respectively.
On both 64-mark layouts the Crystal median falls between the two server
medians. Only the four-mark advantage survives both comparisons. SQL
timing includes query execution and formatting. A matched nested C++
`readRows` measurement is still needed for a storage-only comparison.

#### Direct Compact lane binding and scan-local slabs

The ordinary MRK4 columnar reader resolves physical callback names to
plan slots at admission. Each mark checks the ordered roster and parent
row count, retains the authenticated window and binds read-only slices
without per-mark role hashes, lane builders or normalized stream wrappers.
The columnar traversal checks extents, occurrence limits, NULL flags and
logical budgets before delivery. Both wire accounting stages remain in
place. The general materializing reader still uses the normalizer.

Each strict or immutable scan has separate append-only Int32 slabs for
node metadata and Array/String prefix offsets. Each published mark owns
disjoint ranges. Nested scans start new workspaces. A retained mark can
pin a slab of up to 32,768 entries per pool, even if it uses a small
fraction. Larger reservations and independent reads use exact-sized
storage. The scan shares storage capacity, never the contents of offset
tables from different granules.

The baseline was `8610afd`. The release probe used Crystal 1.22.3 with
Boehm enabled and the three native 8,192-row parts above. Each layout
had 20 alternating process pairs, six warmups and 20 immutable scans per
process, giving 400 samples per arm. Each scan retained all marks until
serialization. Total time adds read and RowBinary write time, excluding
reader admission, sink construction and byte comparison. Total allocated
bytes include the sink. Tables show median / nearest-rank p95.

| Marks | Read before (ms) | Read after | Total before | Total after | CH SQL + RowBinary |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 0.220 / 0.249 | 0.186 / 0.226 | 0.430 / 0.466 | 0.413 / 0.476 | 0.654 / 0.801 |
| 64 | 0.715 / 0.849 | 0.263 / 0.302 | 0.944 / 1.092 | 0.487 / 0.540 | 0.749 / 0.867 |
| 64 dense | 0.736 / 0.824 | 0.546 / 0.607 | 1.477 / 1.582 | 1.296 / 1.385 | 1.433 / 1.639 |

| Marks | Read bytes before | Read bytes after | Total bytes before | Total bytes after |
| ---: | ---: | ---: | ---: | ---: |
| 4 | 312,480 / 319,520 | 295,960 / 301,808 | 488,592 / 495,632 | 472,072 / 477,920 |
| 64 | 712,400 / 718,720 | 417,056 / 425,088 | 888,512 / 894,832 | 593,168 / 601,200 |
| 64 dense | 1,271,088 / 1,276,544 | 968,848 / 974,992 | 1,951,008 / 1,956,496 | 1,648,768 / 1,654,912 |

Read medians improved in 19, 20 and 20 of the 20 pairs respectively.
Total medians improved in 18, 20 and 20 pairs. The four-mark total p95
rose by 2.1%. Write-only p50 / p95 moved from 0.207 / 0.228 to
0.224 / 0.258 ms, 0.224 / 0.279 to 0.221 / 0.245 ms and 0.735 / 0.799
to 0.744 / 0.809 ms. A separate bounded Slice(Int32) variant failed to
recover the four-mark write median (0.209 to 0.239 ms). Keep the simple
owner and start index. The ordinary 64-mark baseline read median varied
from 0.516 to 0.715 ms between runs, so use contemporaneous controls.

ClickHouse 26.12.4.8 ran the same buffered one-thread HTTP query as above
with checksum verification, pread and both caches disabled. Two runs in
opposite layout order each had 20 warmups and 200 measured requests per
layout. All 12 pre/post `CHECK TABLE` results passed. The data and marks
matched the native controls byte for byte. Every response and Crystal
sample matched the ordered RowBinary oracle. Separate strict and immutable
replays also passed. Server query memory at both percentiles was 5,316,892
bytes for ordinary parts and 5,628,143 for dense. This metric cannot be
compared directly with cumulative Boehm allocations. Crystal total p50
was 36.8%, 35.0% and 9.6% below server elapsed time. The server includes
SQL execution and formatting. These results cannot establish relative
storage-only performance against nested C++ `readRows`.

#### Direct nested readRows comparison

The [reproduction guide](../benchmarks/clickhouse_read_rows/NESTED.md)
compares the immutable Crystal reader at `9f78bcb` with a Release build of
ClickHouse commit `4eee6cbf676da4861116da8b739389ae5e73c9a6`, the source
revision reported by 26.12.4.8. The official binary generated the fixtures
and RowBinary oracles. The timed C++ code links the storage engine directly.
This run used an Apple M2 Max, Crystal 1.22.3 with Boehm and a single reader
per side. Only `items Array(Tuple(x UInt32, y Nullable(Int32)))` was selected.
Each scan retained all 8,192 rows by mark. Each layout had 20 alternating
process pairs, six warmups and 20 timed scans per process (400 samples
per reader). Times are median / nearest-rank p95 in milliseconds.

| Marks | Crystal read | CH readRows | Crystal write | CH write | Crystal read + write | CH read + write |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 0.177 / 0.202 | 0.119 / 0.133 | 0.219 / 0.240 | 0.216 / 0.234 | 0.396 / 0.439 | 0.336 / 0.368 |
| 64 | 0.231 / 0.264 | 0.237 / 0.256 | 0.212 / 0.235 | 0.235 / 0.255 | 0.444 / 0.493 | 0.473 / 0.504 |
| 64 dense | 0.490 / 0.549 | 0.364 / 0.416 | 0.739 / 0.783 | 0.785 / 0.845 | 1.230 / 1.324 | 1.150 / 1.251 |

Allocation deltas in bytes per scan, median / p95. Total includes the
pre-sized sink even though sink construction is outside both timers.
Crystal measures Boehm cumulative bytes. C++ counts process-wide system
allocator requests in a separate replay. Their coverage differs.

| Marks | Crystal read | CH read | Crystal total | CH total | CH read requests p50 / p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 296,440 / 302,832 | 731,487 / 731,487 | 472,552 / 478,944 | 907,599 / 907,599 | 256 / 256 |
| 64 | 415,656 / 424,192 | 752,629 / 752,629 | 591,768 / 600,304 | 928,741 / 928,741 | 2,537 / 2,537 |
| 64 dense | 969,920 / 976,896 | 1,674,614 / 1,674,614 | 1,649,840 / 1,656,816 | 2,354,534 / 2,354,534 | 2,537 / 2,537 |

A second full run regenerated all three parts with identical data, marks
and oracle hashes. Crystal read medians relative to C++ moved from +48.8%
to +46.6%, −2.3% to −2.9%, and +34.5% to +34.8%. On ordinary 64 marks
Crystal won 15/20 and 18/20 paired read medians, with a higher read p95
in both runs. It won all 40 paired read-plus-write medians there. ClickHouse
won every paired read median on the other two layouts. Both readers rejected
a damaged final frame checksum and a wrong final oracle byte on each layout.
All measured outputs matched byte for byte, and pre/post `CHECK TABLE` passed.

The four-mark and dense deficits are concentrated in reading. Profile
decompression, physical lane validation and retained buffer copies separately
before changing serialization. This comparison covers warm single-reader,
one-call-per-mark scans of this schema. It does not predict larger native
batches, concurrent scans or query latency.

#### Nested Compact stage profile

The [profiling procedure](../benchmarks/clickhouse_read_rows/NESTED.md#stage-profiling)
keeps the single-reader contract above. The 26.12.4.10 fixture generator
reproduced all nine hashes from 26.12.4.8. Both C++ builds use the same
26.12.4.8 source pin as the direct comparison. Two independent sets of
parts ran in opposite layout order. Each run had 20 balanced rounds and
400 measured scans per binary per layout on an Apple M2 Max. Background
CPU load varied. Compare within rounds, especially for ordinary 64 marks.

Read p50 / p95 in **microseconds**. Plain runs establish relative latency.
Profile runs expose the cost of instrumentation and code layout changes.

| Marks | Crystal plain | CH plain | Crystal profiled | CH profiled |
| --- | ---: | ---: | ---: | ---: |
| 4 | 259.88 / 292.33 | 172.60 / 230.42 | 258.02 / 293.83 | 173.15 / 219.88 |
| 64 | 431.33 / 534.71 | 461.73 / 646.83 | 448.94 / 575.50 | 471.96 / 612.54 |
| 64 dense | 838.69 / 1047.04 | 631.88 / 858.42 | 868.33 / 1127.96 | 679.98 / 902.58 |

Profiled stage p50 / p95 in microseconds, first run. Row medians are
computed independently. The residual is calculated per sample.

| Stage | 4 | 64 | 64 dense |
| --- | ---: | ---: | ---: |
| Crystal LZ4 | 136.77 / 151.29 | 189.42 / 251.21 | 521.08 / 689.04 |
| Crystal CityHash128 | 22.21 / 27.29 | 31.08 / 41.09 | 73.15 / 96.54 |
| Crystal interval copies | 0.00 / 0.00 | 0.00 / 0.00 | 0.00 / 0.00 |
| Crystal size checks and offsets | 25.12 / 27.96 | 34.02 / 45.67 | 33.26 / 45.09 |
| Crystal NULL flag checks | 9.29 / 10.17 | 14.50 / 18.25 | 45.87 / 62.12 |
| Crystal physical lane binding | 1.04 / 4.17 | 14.46 / 22.84 | 14.50 / 23.46 |
| Crystal residual | 60.27 / 83.42 | 157.45 / 216.13 | 183.63 / 265.16 |
| CH LZ4 | 62.71 / 71.25 | 80.44 / 104.83 | 232.08 / 287.71 |
| CH CityHash128 | 6.87 / 7.50 | 10.42 / 13.88 | 23.83 / 28.92 |
| CH buffered numeric copies | 3.58 / 4.42 | 9.54 / 13.88 | 31.69 / 76.83 |
| CH array sizes and offsets | 34.63 / 46.33 | 81.57 / 108.25 | 96.04 / 135.49 |
| CH Tuple size checks | 0.12 / 0.17 | 2.20 / 2.71 | 2.04 / 2.67 |
| CH Nullable probes and sizes | 0.21 / 0.29 | 4.34 / 5.46 | 4.05 / 4.96 |
| CH residual | 61.92 / 97.04 | 280.04 / 370.30 | 283.08 / 379.54 |

* Crystal decoded all 249,820, 249,820 and 802,789 bytes directly into
  result buffers. No partial interval copies occurred. The C++ buffered
  numeric transfers covered 184,284, 184,284 and 737,253 bytes. Array
  sizes account for the other 65,536 bytes per scan.
* All 120 paired process medians favored ClickHouse for both LZ4 and
  CityHash128. Across both runs Crystal took 2.18–2.35 times as long for
  LZ4 and 2.89–3.39 times as long for hashing. The largest measured
  absolute gap is LZ4. Investigate the exact-output decoder on these
  frame payloads first, keeping the same checksum and bounds checks.
* The validation scopes differ. Crystal checks every NULL flag. ClickHouse
  checks for an all-zero map and compares sizes. Its array timer includes
  scalar size reads. Non-position-independent offset validation was inactive.
  Crystal's lower residual on 64 marks offsets much of its codec cost.
  The residual alone cannot distinguish allocation, dispatch and I/O.
* The second run reproduced the plain read median deficits on 4 marks
  (+49.3%) and dense 64 (+34.0%). Ordinary 64 moved from −6.6% to −0.5%
  and Crystal won only 23 of 40 paired process medians. Avoid a general
  speed claim. Profiled read medians differed from plain by −0.7% to
  +7.6% across these runs.
* All four binaries rejected corrupted checksums and incorrect final oracle
  bytes on both fixture sets. Every scan matched ordered RowBinary and
  post-run file hashes and table checks passed. Refresh the profile after
  changing codecs, frame boundaries, ownership or validation.

#### Exact LZ4 short matches

The [six-arm replay](../benchmarks/clickhouse_read_rows/NESTED.md#comparing-two-crystal-decoder-revisions)
compares `ea825fc`, the [exact decoder](../benchmarks/clickhouse_read_rows/LZ4_CODEGEN.md)
and direct ClickHouse 26.12.4.8 `readRows` on an Apple M2 Max. The
26.12.4.11 generator reproduced the nine pinned hashes twice. Each set
ran 24 balanced rounds with six warmups and 20 measured scans per process
(480 samples per arm and layout). The repeat reversed layout order. Boehm
stayed enabled. The single-reader immutable scan includes frame checksums
and excludes open, RowBinary serialization and byte comparison. Every scan
had to match the complete oracle. Every binary rejected a corrupt last
checksum and a changed oracle. Both fixture sets passed CHECK TABLE and
all hashes after timing.

Plain read p50 / p95 in microseconds. Compare within each row.

| Run | Marks | Baseline | Exact short matches | CH |
| --- | --- | ---: | ---: | ---: |
| First | 4 | 203.65 / 312.29 | 195.75 / 275.92 | 130.46 / 157.42 |
| First | 64 | 288.33 / 368.92 | 278.44 / 360.42 | 271.54 / 319.79 |
| First | 64 dense | 627.58 / 884.92 | 595.52 / 851.83 | 440.33 / 687.54 |
| Repeat | 4 | 203.44 / 259.25 | 192.00 / 249.46 | 130.23 / 157.08 |
| Repeat | 64 | 300.56 / 358.17 | 291.96 / 366.83 | 291.65 / 360.46 |
| Repeat | 64 dense | 569.15 / 727.46 | 553.08 / 699.46 | 401.17 / 537.33 |

Profiled LZ4 p50 / p95 in microseconds, from separate binaries.

| Run | Marks | Baseline | Exact short matches | CH |
| --- | --- | ---: | ---: | ---: |
| First | 4 | 104.27 / 129.62 | 99.77 / 122.13 | 49.54 / 58.37 |
| First | 64 | 119.38 / 139.54 | 115.07 / 132.33 | 50.86 / 60.00 |
| First | 64 dense | 365.64 / 532.58 | 358.92 / 499.05 | 165.96 / 241.04 |
| Repeat | 4 | 104.48 / 119.50 | 100.19 / 116.21 | 48.92 / 56.12 |
| Repeat | 64 | 127.16 / 146.75 | 122.67 / 151.70 | 55.13 / 67.38 |
| Repeat | 64 dense | 328.42 / 383.38 | 328.41 / 370.46 | 150.44 / 173.59 |

Plain read medians improved in 37, 37 and 36 of 48 paired rounds for
4, 64 and dense 64 marks respectively. Ordinary 64-mark p95 rose 2.4%
in the repeat. Dense LZ4 median was effectively unchanged in that run.
Timing a different binary cannot attribute all read gains to the codec.
Recheck after compiler, CPU, workload, decoder or reader changes.

#### Disjoint padded LZ4 decoding

The Compact scan cursor can reserve seven private bytes at the end of
a fresh result allocation when it owns at least one complete uncached
LZ4 frame. Read frames in ascending order. Any speculative writes into
the next frame must be overwritten before publication. Publish only the
logical slice and keep charging logical result and decoded frame sizes.
Partial frames, cached intervals, other codecs and ranges too large for
the extra capacity follow their existing paths. The public exact decoder
still permits aliased input and leaves the output tail untouched.

The [replay](../benchmarks/clickhouse_read_rows/NESTED.md#disjoint-padded-decoder-replay)
uses the same immutable single-reader boundary and hardware as above.
Compare `37eca55` with the new cursor and pinned CH 26.12.4.8 `readRows`.
Two independent fixture sets from 26.12.4.11 matched all nine hashes,
with reversed layout order on repeat. Each row uses 24 balanced rounds
of 20 samples per arm after six warmups per process. Checksums are timed.
Open, RowBinary serialization and full byte comparison are outside read
time. All six binaries rejected both corruption controls. CHECK TABLE
and all hashes passed after both runs.

Plain read p50 / p95 in microseconds, with Boehm enabled.

| Run | Marks | Exact | Disjoint padded | CH |
| --- | --- | ---: | ---: | ---: |
| First | 4 | 169.27 / 197.00 | 151.54 / 177.71 | 119.35 / 154.71 |
| First | 64 | 227.77 / 273.21 | 207.00 / 252.33 | 240.65 / 268.88 |
| First | 64 dense | 485.46 / 560.21 | 454.65 / 532.38 | 372.88 / 470.42 |
| Repeat | 4 | 167.81 / 193.79 | 150.75 / 173.67 | 119.21 / 138.04 |
| Repeat | 64 | 229.08 / 278.62 | 205.40 / 248.38 | 241.42 / 300.46 |
| Repeat | 64 dense | 486.88 / 564.04 | 459.71 / 551.54 | 378.71 / 473.33 |

Profiled LZ4 p50 / p95 in microseconds, separate binaries.

| Run | Marks | Exact | Disjoint padded | CH |
| --- | --- | ---: | ---: | ---: |
| First | 4 | 91.08 / 99.96 | 66.46 / 72.25 | 43.88 / 50.54 |
| First | 64 | 101.10 / 111.63 | 71.73 / 80.50 | 44.87 / 51.25 |
| First | 64 dense | 297.44 / 329.83 | 250.04 / 274.75 | 135.83 / 150.50 |
| Repeat | 4 | 91.12 / 100.54 | 66.37 / 74.04 | 43.71 / 49.13 |
| Repeat | 64 | 100.87 / 112.75 | 72.21 / 80.42 | 45.27 / 53.71 |
| Repeat | 64 dense | 300.79 / 325.55 | 251.67 / 269.96 | 138.54 / 151.46 |

Every candidate profile reports one padded decode and checksum per mark,
with zero interval copies. Crystal median read allocation changes were
under 1 KiB in either direction. Plain read medians beat the exact baseline
in 48/48, 47/48 and 46/48 rounds respectively. On ordinary 64 marks both
Crystal versions already had lower aggregate medians than CH in this run.
The candidate beat CH in 48/48 rounds on this layout and 0/48 on each
other layout. CH's isolated codec remained faster on all three.

A separate Crystal-only control kept the new destination handling and
switched to the pre-existing padded decoder. Its read medians were
172.90, 231.54 and 535.63 microseconds against 160.38, 210.21 and 454.31
for the new decoder in that series. Refresh after changes to frame
ordering, allocation ownership, codec, compiler, hardware or layout.

#### Four-byte LZ4 matches and short overlaps

The [items-only profile](../benchmarks/clickhouse_read_rows/NESTED.md#short-distance-and-overlap-replay)
found 70,970 matches in 64 dense frames. Only 1,986 had distance below
eight, including 1,624 zero tokens at distance one. At any distance,
3,475 overlapping matches accounted for 215,000 of 765,488 match bytes.
The padded fast loop could handle 34,589 zero tokens (no literals, four
match bytes). Specialize that token and share the four-byte primitive with
the exact loop. Copy four bytes directly at distances of at least four.
At distances one through three, each forward load can see prior stores.
Longer matches retain the existing algorithms.

Apple M2 Max, Crystal 1.22.3 release with Boehm, baseline `447e58b`,
CH 26.12.4.8 direct readRows and two 26.12.4.11 fixture sets. Use the
same single-reader, warm-cache, six-arm protocol as above. Each cell
reports p50 / p95 in microseconds over 24 rounds of 20 samples after
six warmups per process. Read includes checksum and excludes open and
RowBinary. Every scan compared ordered RowBinary bytes. Both corruption
controls passed for all six arms. CHECK TABLE and all nine fixture hashes
passed again for each set after measurement.

| Run | Marks | Baseline read | New read | CH readRows |
| --- | --- | ---: | ---: | ---: |
| First | 4 | 155.17 / 177.42 | 139.83 / 159.33 | 118.31 / 135.04 |
| First | 64 | 208.46 / 254.83 | 195.19 / 233.46 | 242.92 / 293.96 |
| First | 64 dense | 459.06 / 532.04 | 377.44 / 460.71 | 381.96 / 535.67 |
| Reverse | 4 | 155.62 / 177.96 | 140.58 / 160.96 | 119.71 / 150.54 |
| Reverse | 64 | 206.56 / 250.58 | 194.00 / 238.25 | 244.94 / 292.04 |
| Reverse | 64 dense | 458.42 / 531.21 | 380.21 / 441.54 | 380.00 / 501.75 |

| Run | Marks | Baseline LZ4 | New LZ4 | CH LZ4 |
| --- | --- | ---: | ---: | ---: |
| First | 4 | 67.75 / 71.04 | 54.92 / 57.62 | 45.00 / 49.12 |
| First | 64 | 73.25 / 80.62 | 60.65 / 69.17 | 45.75 / 51.34 |
| First | 64 dense | 250.42 / 270.75 | 180.17 / 197.41 | 136.06 / 149.42 |
| Reverse | 4 | 68.38 / 73.42 | 55.21 / 58.54 | 45.00 / 48.83 |
| Reverse | 64 | 73.94 / 80.75 | 60.75 / 68.22 | 46.04 / 51.37 |
| Reverse | 64 dense | 251.87 / 269.46 | 180.86 / 197.29 | 139.00 / 154.13 |

The new dense reader beat baseline in 48/48 rounds and CH in 25/48.
The dense median tie with CH does not establish a repeatable lead.
Ordinary 64 marks beat CH in 48/48 rounds, four marks in 0/48.
CH retained a lower median for the isolated codec on every layout.

A separate 24-round three-arm run isolated the overlap change. Dense read
medians were 455.77 µs at baseline, 386.38 µs with zero-token dispatch
alone and 378.96 µs with forward stores (17/24 wins over dispatch alone).
The last step changed ordinary read medians by less than 0.5 µs in either
direction. Most of the gain came from zero-token dispatch. Repeat after
changes to compiler, hardware, match mix, frame boundaries or decoder.

#### Extended LZ4 matches and zero-literal tokens

The disjoint padded decoder now reads the distance immediately for
zero-literal matches of 4 through 18 bytes inside the fast margins.
Length 19 and above requires the extension bytes. After validating the
distance and decoded length, copy extended matches at distance ≥ 16 in
16-byte steps while more than eight bytes remain. Finish a positive
remainder with an eight-byte copy. Each load ends before its own store
begins, even when the full match overlaps. Both stores can use up to
seven bytes of padding. The exact and original padded APIs are unchanged.

The [structural profile and replay](../benchmarks/clickhouse_read_rows/NESTED.md#sixteen-byte-match-replay)
counted 10,714 / 11,121 / 52,528 eligible zero-literal matches on 4 / 64 /
64 dense marks. Only 8 / 132 / 7,950 matches entered the wide loop.
In a separate four-way comparison using all 24 process orders twice,
extending wide copies to short matches as well increased median read time
by 3.59% / 2.26% / 0.62% versus zero-literal dispatch alone. Restricting
wide copies to extended matches changed it by +0.69% / +0.10% / −2.22%.
The restricted version won 24 / 24 / 35 of 48 rounds against dispatch
alone. Only the dense part showed a repeatable gain from widening.

Apple M2 Max, Crystal 1.22.3 release with Boehm, baseline `9e78e2a`,
direct CH 26.12.4.8 `readRows` at `4eee6cbf`. The 26.12.4.12 executable
generated two copies of the three pinned parts and ordered RowBinary.
Each cell is a pooled p50 / nearest-rank p95 in microseconds over 960
scans per arm and layout. Each run used 24 balanced rounds of six arms
with six warmups and 20 measured reads per process. The second run
reversed layout order. One prepared reader scanned 8,192 rows in order
with warm pages. Reads include checksum and exclude open and RowBinary.
Codec timings came from separate instrumented builds.

| Marks | Baseline read | New read | CH readRows | New p50 vs CH |
| --- | ---: | ---: | ---: | ---: |
| 4 | 133.48 / 208.17 | 123.96 / 176.79 | 116.63 / 122.46 | +6.29% |
| 64 | 183.75 / 263.83 | 173.67 / 259.29 | 231.58 / 240.21 | −25.01% |
| 64 dense | 357.33 / 502.58 | 342.61 / 480.42 | 351.54 / 365.08 | −2.54% |

| Marks | Baseline LZ4 | New LZ4 | CH LZ4 |
| --- | ---: | ---: | ---: |
| 4 | 50.13 / 53.92 | 42.21 / 46.25 | 43.08 / 45.08 |
| 64 | 54.98 / 61.25 | 45.92 / 51.12 | 44.11 / 45.46 |
| 64 dense | 164.27 / 179.67 | 153.67 / 167.87 | 132.91 / 136.30 |

The new reader beat baseline in 46 / 45 / 45 of 48 rounds and CH in
3 / 48 / 44. Both runs put the dense median below CH, by 2.65% and 2.41%.
CH had lower pooled read p95 on every part. Tail latency varied between
runs, especially on four marks (148.79 and 207.92 µs for Crystal).
The dense codec alone still took 15.62% longer at p50 than CH.

Each profiled Crystal scan decoded directly into the padded destination
with one checksum per selected frame and zero interval copies. All six
arms rejected a corrupt final checksum and a changed oracle. Every scan
matched the ordered RowBinary bytes. CHECK TABLE and all nine file hashes
passed again on both sets. Guard-page and differential checks covered
both release targets, including malformed extensions and overlapping
matches. Changing the wide loop guard to `>= 8` broke the trailing canary.

LLVM emitted ARM64 `ldr q` / `str q` and x86-64 `movups` with XMM
registers in the release reader. The old x86-64 build already used two
XMM copies per loop for some matches at distance ≥ 32 and length ≥ 33.
Paired x86-64 probes under Rosetta changed median read time by +1.42% /
−0.45% / −0.26% versus baseline. Native Intel performance remains open.
Repeat on the target hardware after compiler, match mix or layout changes.

#### Compact read latency outside LZ4

The recursive reader checks the exact NULL lane length, then ORs all
bytes and accepts only a result of zero or one. Any invalid byte sets
at least one higher bit, even in the last partial vector. The release
ARM64 reader used paired vector loads and `orr.16b`. Child validation
still runs under NULL. For immutable Unix scans without a prior source
identity, use one lstat and open a no-follow descriptor. Check its
identity, size and modification time before mapping that same descriptor.
Close it before exposing the mapping. Keep the existing budget, geometry,
frame checksums and detached result ownership. The caller must still
prevent in-place writes and truncation while an immutable scan is live.

The [tail replay](../benchmarks/clickhouse_read_rows/NESTED.md#compact-read-tail-replay)
compared `bf1f86b` and this change with CH 26.12.4.8 `readRows`
(`4eee6cbf`) on an Apple M2 Max, Crystal 1.22.3 release with Boehm.
The 26.12.3.7 executable generated two sets of the same three pinned
parts and independent RowBinary. Both sets passed CHECK TABLE and all
nine file hashes matched. Each of the six binaries rejected a damaged
final checksum and a changed oracle. Every scan matched every output byte.
Each profiled read verified 4 or 64 frames and both Crystal revisions
decoded directly into the padded destination with zero interval copies.

Times are pooled p50 / nearest-rank p95 in µs for 1,920 reads per cell,
two runs of 48 balanced rounds × 20 scans in opposite layout order.
One prepared reader scanned 8,192 rows with warm pages. The read timer
includes opening the Crystal scan mapping and retaining all marks. It
excludes reader preparation, the forced collection before each Crystal
sample, serialization, oracle comparison and SQL. The C++ part remains
loaded. Plain binaries supply the timings below.

| Marks | Baseline | Crystal | CH readRows | p95 vs baseline | p95 vs CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 127.79 / 160.92 | 119.77 / 153.79 | 119.27 / 139.67 | −4.43% | +10.11% |
| 64 | 179.79 / 221.29 | 170.81 / 211.50 | 237.04 / 272.54 | −4.42% | −22.40% |
| 64 dense | 354.04 / 426.17 | 326.94 / 399.38 | 362.38 / 428.13 | −6.29% | −6.72% |

Crystal improved on baseline p95 in both runs on all three parts.
Resampling matched 20-scan process rounds within each run (2,000 draws)
gave 95% intervals of [−8.32%, +3.26%], [−8.07%, −0.79%] and
[−8.57%, −3.65%] for the p95 change against baseline. Four marks remain
inconclusive. The dense comparison with CH changed sign across runs
(435.79 vs 424.50 µs, then 382.17 vs 430.71 µs). Remeasure on the target
machine before generalizing the pooled result.

NULL validation accounted for most of the reproducible gain. Its profiled
median fell from 6.04 / 7.25 / 25.00 µs to 0.42 / 1.04 / 1.91 µs on
4 / 64 / 64 dense marks. LZ4 medians changed by at most 0.3%. Median
Boehm bytes per read changed by less than 0.1% on each part. In a separate
48-round comparison of all four combinations, dense p95 was 470.79 µs
at baseline, 484.67 with just the mapping change, 449.75 with just the
NULL change and 448.46 with both. Mapping alone has no consistent tail win.

In the candidate profiles, comparing the same scans by total read rank
(45–55% vs 92.5–97.5%), the mean read grew by 42.76 / 50.47 / 78.95 µs.
Of that increase, opening the scan mapping accounted for 21.39 / 18.68 /
29.09 µs, allocating output buffers for 0.74 / 2.86 / 14.87 µs, and LZ4
for 5.07 / 6.77 / 7.81 µs. The mapping interval includes path and
descriptor operations. These observations do not isolate kernel mmap
time.

A separate diagnostic sampled Boehm's collection number across each
read, with 480 measured reads per revision and layout. Neither ordinary
part recorded a change. On dense arrays 22 baseline reads and 12 new
reads overlapped a collection. Respectively 19 and 12 were in the
slowest 24 reads. These counts do not measure pauses or establish a
reduction in GC frequency. Recheck the tail after changing file lifetime,
allocation policy, reader preparation or the frame distribution.

#### Reusing a Compact mapping

For a reader opened with `columnar: true`, use
`reader.with_reused_columnar_mmap { |session| ... }` for repeated scans
of a single immutable MRK4 part on Unix. Inside that block,
`session.each_columnar_mark(first, count)` accepts a contiguous range.
The session allows one active scan on the creating fiber. A captured
session or a copy expires at block exit. Retained marks own their output
lanes and survive both unmapping and collection.

The caller must exclude writes, replacement and truncation for the whole
scope. The reader opens a regular file through a no-follow descriptor,
checks its identity, size and modification time, maps it read-only and
closes the descriptor. It checks the live source stamp, including change
time, before reading and on normal scan exit. These checks cannot make
concurrent truncation safe. The mapping is released on every exit,
including a callback exception.

Each nonempty scan rechecks full frame geometry against its own detached
index, charges the same cumulative transport budget as
`each_columnar_mark(immutable: true)` and authenticates the selected
frames. A scan starts with fresh cursors and workspaces. No decoded
frames or successful checksum decisions are reused across scans. The
per-mark strict reader and single-scan immutable API remain available.

The [replay](../benchmarks/clickhouse_read_rows/NESTED.md#repeated-immutable-mapping-replay)
uses `items Array(Tuple(x UInt32, y Nullable(Int32)))` on the same three
native parts as the preceding study. The baseline is `23aa30d`.
The direct C++ comparator uses `4eee6cbf`, the source revision of
ClickHouse 26.12.4.8. The local CMake build identifies as 26.12.4.1.
The official 26.12.3.7 executable generated two sets of pinned fixtures
and RowBinary. On Apple M2 Max with Crystal 1.22.3 release and Boehm, a
single reader visits 8,192 rows in order with warm pages. Both readers
retain every mark until serialization. The read timer includes checksum
and excludes reader admission, serialization, byte comparison and SQL.
The baseline includes mapping and unmapping per read. The candidate
prepares the mapping once before the first warmup and closes it after
the last sample. C++ keeps the part loaded and prepares its reader
outside the timed interval.

Pooled p50 / nearest-rank p95 in µs for plain reads after six warmups.
Each cell has 1,920 scans across two runs in opposite layout order,
48 balanced process rounds per run and 20 measured scans per process.
Each Crystal sample follows a forced Boehm collection outside the timer.
Negative changes mean lower latency.

| Marks | Fresh mapping | Reused mapping | CH readRows | Change vs fresh | Change vs CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 120.04 / 152.71 | 93.42 / 109.88 | 119.42 / 145.17 | −22.18% / −28.05% | −21.77% / −24.31% |
| 64 | 169.92 / 215.62 | 140.23 / 162.71 | 237.88 / 278.00 | −17.47% / −24.54% | −41.05% / −41.47% |
| 64 dense | 323.98 / 422.42 | 286.54 / 337.62 | 365.46 / 426.21 | −11.56% / −20.07% | −21.59% / −20.78% |

On every layout the session had a lower median and p95 than both
comparators in all 96 paired rounds. Resampling matched 20-scan rounds
within each run (2,000 draws) gave 95% intervals for p95 change vs CH
of [−26.81%, −21.59%], [−43.36%, −40.18%] and [−23.31%, −18.76%],
respectively. These intervals describe this warm-page workload on one
host. Refresh them after changing the reader lifetime, OS, compiler,
data distribution or granule size.

Preparation and first use are separate costs. The first read below
is the first warmup in each process. It includes any initial page faults
and allocation costs. Its latency varied by executable and reader state.

| Marks | Session setup p50 / p95, µs | First read p50 / p95, µs | Median Boehm bytes per warm read, fresh → reused |
| --- | ---: | ---: | ---: |
| 4 | 36.46 / 56.25 | 120.75 / 143.17 | 298,144 → 294,280 |
| 64 | 33.46 / 58.71 | 399.08 / 511.17 | 416,256 → 438,304 |
| 64 dense | 33.04 / 68.62 | 620.90 / 717.67 | 969,960 → 990,784 |

The main baseline opens a fresh reader outside each sample. To isolate
mapping lifetime, a second release executable opened one reader per
process in **both** modes and used default transport limits. The two
modes alternated order for another 96 process pairs per layout with
the same parts, warmups, GC policy and byte checks.

| Marks | Remap p50 / p95, µs | Reuse p50 / p95, µs | Change p50 / p95 | Median Boehm bytes, remap → reuse |
| --- | ---: | ---: | ---: | ---: |
| 4 | 120.67 / 157.33 | 96.12 / 115.71 | −20.34% / −26.46% | 294,992 → 297,360 |
| 64 | 172.48 / 213.38 | 149.62 / 178.92 | −13.25% / −16.15% | 416,560 → 435,192 |
| 64 dense | 328.92 / 429.21 | 298.73 / 357.42 | −9.18% / −16.73% | 969,472 → 988,080 |

For one scan, prefer the existing immutable call. In the same-reader
control, adding setup and eventual teardown to the first read increased
median cost by 12.01%, 10.58% and 4.05%. Across the first four reads
the corresponding median totals fell by 11.95%, 8.08% and 5.36%.
These are estimates using the actual teardown after scan 26. They
exclude serialization and the forced collections between scans. The
64-mark controls used about 18 KiB more Boehm bytes per scan with reuse.
The [allocation follow-up](#retained-mapping-path-allocations) traces
this increase to detached path strings.

Both fixture sets passed CHECK TABLE and matched all nine pinned hashes.
All six executables rejected a damaged last checksum and a changed
last oracle byte. Every successful scan matched the entire RowBinary
oracle. The candidate profiles recorded one mapping at setup, zero
remaps during scans, and 4 or 64 checksum and LZ4 calls per read.
Separate lifecycle probes checked exactly one mmap and munmap per
session, repeated rejection of a bad final frame and ordered output
from retained marks after session exit and collection.

#### Retained mapping path allocations

`CompactPartPhysicalContext#data_path` intentionally returns a fresh
string so callers cannot modify the admitted path. In `25a0df5` the
retained image requested it twice per selected mark on these MRK4
parts. The end-of-scan stamp check requested it once more. The image
already owns a detached path and size bound to the physical context.
After the context identity check, validate the retained mapping against
that pair. The session now captures its own path once and still reads a
fresh file stamp on completion. A regression test replaces `data.bin`
with an identical copy in the final callback and requires rejection
both on return and on the next scan.

A separate diagnostic counted Crystal allocation requests before Boehm
rounding. Across prefix and suffix ranges, the removed string count was
`2 × selected marks + 1`, including one for an empty range. The two
64-mark layouts had 120-byte paths in the first set and 121-byte paths
in the replay. Path allocations fell from 130 to one per full scan,
saving 17,157 and 17,286 requested bytes respectively. The remaining
copy belongs to the scan image. Varying the path length from
83 to 234 bytes moved the affected allocation size from 96 to 247 bytes
with the same count reduction. Occasional separate 40-byte requests
also appeared in the remapping controls. These diagnostic builds were
excluded from timing.

The [matched reuse comparison](../benchmarks/clickhouse_read_rows/NESTED.md#comparing-two-versions-with-mapping-reuse)
ran the old and new release builds with identical reader and mapping
lifetimes. On an Apple M2 Max with Crystal 1.22.3, each process read
`items Array(Tuple(x UInt32, y Nullable(Int32)))` from 8,192 rows on one
worker. The C++ arm used ClickHouse 26.12 `readRows` at `4eee6cbf67`.
Both sets of generated parts passed CHECK TABLE and matched the nine
pinned hashes for data, MRK4 marks and RowBinary. Two runs in opposite
layout order each used 48 balanced process rounds, six warmups and 20
timed scans per process. This gives 1,920 plain reads per cell. Boehm
stayed enabled, with a forced collection before each Crystal read.
Preparation, collection, serialization and byte comparison are outside
the read timer. The C++ part was already loaded.

| Marks | Old reuse p50 / p95, µs | New reuse p50 / p95, µs | CH p50 / p95, µs | Change vs old | Change vs CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 96.29 / 115.33 | 95.63 / 112.83 | 119.38 / 142.21 | −0.69% / −2.17% | −19.90% / −20.66% |
| 64 | 153.79 / 181.33 | 152.10 / 177.67 | 238.92 / 279.00 | −1.10% / −2.02% | −36.34% / −36.32% |
| 64 dense | 321.81 / 367.63 | 319.83 / 362.46 | 363.75 / 419.29 | −0.61% / −1.41% | −12.07% / −13.55% |

Median setup costs for the new mapping were 40.25, 40.52 and 42.85 µs.
First reads took 128.29, 191.17 and 684.92 µs respectively. Each
profiled Crystal process mapped once and recorded zero remaps in scans.
All profiled readers checked and decoded 4 or 64 selected frames per
scan. All six binaries rejected a bad last checksum and a changed last
oracle byte. Every successful scan matched the full RowBinary oracle.

The latency effect of removing these allocations was small. The new
build won 49, 64 and 62 of 96 paired process medians against the old
one. Resampling matched rounds within each run (2,000 draws) gave 95%
intervals for the p95 change of [−4.16%, −0.44%], [−3.34%, −0.62%]
and [−2.84%, −0.17%]. These estimates apply to warm repeated reads
on this host. Repeat after changing the compiler, allocator, file
layout or reader lifetime.

Median Boehm bytes per plain read are shown below. The separate
four-arm control kept a single reader open with default transport
limits for both mapping policies on each build. It used the same
number of samples and balanced all four execution orders. Deltas in
the last two columns are reuse minus remap within that control.

| Marks | Main comparison, old → new | Control, old → new reuse | Old delta | New delta |
| --- | ---: | ---: | ---: | ---: |
| 4 | 294,112 → 293,584 | 297,360 → 294,992 | +2,368 | 0 |
| 64 | 435,904 → 415,104 | 435,176 → 416,432 | +18,600 | −144 |
| 64 dense | 990,784 → 969,984 | 988,064 → 969,240 | +18,616 | −200 |

The 64-mark excess disappeared in both controls. Small residuals vary
with allocator size classes and process state. The path request counts
above isolate the mechanism independently of these byte counters.

#### Reusing decoded storage between scans

The ordinary `each_columnar_mark` contract lets callers keep a mark, view
or leaf slice across later reads and mapping teardown. Rewinding those
owners would silently change previously returned data. For repeated
serialization of an immutable part, the session now offers a separate
scoped result.

```crystal
reader.with_reused_columnar_mmap do |session|
  2.times do
    session.with_reusable_columnar_scan(0, reader.mark_count) do |scan|
      raise "incomplete scan" unless scan.row_count == reader.row_count
      scan.write_row_binary(output)
    end
  end
end
```

Open the reader with `columnar: true`. The scoped result exposes the total
row and mark counts, `mark_row_count(index)` and ordered RowBinary output.
It holds all selected marks until the block exits. Use ordinary marks
when you need lane access or a result you can retain. A copy of the
scoped handle expires with the original. The session rejects overlapping
scans and cross-fiber use. The reader retains its cumulative budgets.

Each scan checks the file geometry, reserves decoded and result bytes,
verifies touched frame checksums and decodes again. Only the destination
storage is reused. Direct LZ4 writes have a private seven-byte tail.
The reader checks the file stamp before exposing the result and again
after a successful callback, including an early exit. Direct numeric and
large variable-length lane writes pass a detached copy to external IO.
Buffered writes still use the serializer's synchronous stack buffer.

The session lazily retains up to 4 MiB of decoded destinations in blocks
of at least 64 KiB. The two Int32 pools for schema metadata and offsets
each retain up to 1,048,576 entries. These are capacity limits on reusable
storage. Larger requests can allocate temporary owners, and the scan
also retains its mark descriptors. The session drops its pools on exit.

A separate release build recorded calls to Crystal's GC allocation
entry points on the scanning thread. The counts below precede Boehm size
class rounding. The three layouts share the same 8,192 rows and schema
as the [mapping experiment](#retained-mapping-path-allocations). The
dense layout has 81,917 child elements, the other two have 20,476.
The baseline was `a445b32`. Its ordinary 64-mark scan requested 250,268
bytes of decoded output including padding, 65,536 bytes in Int32 slabs,
65,872 bytes in pointer-bearing allocations and 16,580 other atomic bytes.

| Marks | Baseline requested bytes | Scoped first read | Scoped warm read | Requests, baseline → warm | Retained block capacities |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 292,751 | 305,559 | 5,903 | 126 → 114 | 299,024 B |
| 64 | 398,256 | 390,356 | 82,284 | 1,750 → 1,674 | 307,200 B |
| 64 dense | 951,225 | 980,756 | 82,284 | 1,750 → 1,674 | 897,024 B |

These capacities count array and byte payloads only. The second set of
paths added one byte per nonempty full scan. Warm scans repeated the
same allocation totals after empty, single-mark, prefix, suffix and
interior ranges. Keeping the ordinary API in the new build added 40
requested bytes per full scan with no increase in request count.

A second diagnostic tagged the allocation sites in the reader. The
per-stage counts summed to the separate size histograms on all three
layouts. Both 64-mark scans had the following warm allocation profile.

| Read stage | Requested bytes | Requests |
| --- | ---: | ---: |
| Physical window and shard construction | 31,808 | 960 |
| Lane binding | 13,312 | 320 |
| Mark object creation | 11,776 | 64 |
| Mark setup and type validation | 7,680 | 128 |
| Reader dispatch and codec budget | 5,632 | 64 |
| Physical range selection | 5,632 | 128 |
| Scan image and geometry | 5,308 | 4 |
| Other scan state | 1,136 | 6 |
| Decoded destinations, lane measurement and offsets | 0 | 0 |
| **Total** | **82,284** | **1,674** |

The two largest stages account for 76% of requests and 55% of bytes.
For these layouts the remaining cost scales with the number of marks
even when the element count quadruples. The next comparison tests descriptor
reuse under the same lifetime restrictions.

The [scoped comparison](../benchmarks/clickhouse_read_rows/NESTED.md#comparing-scoped-slab-reuse)
used one worker on an Apple M2 Max, Crystal 1.22.3 in release mode and
ClickHouse 26.12 `readRows` at `4eee6cbf67`. Both Crystal builds used the
same probe and retained their mapping. Two separately generated sets
passed CHECK TABLE and reproduced the nine pinned data, mark and oracle
hashes. Each run used 48 balanced process rounds, six warmups and 20
measured scans. The second run reversed the layout order. The table
pools 1,920 plain reads per cell and reports median and nearest-rank p95.

| Marks | Owned p50 / p95, µs | Scoped p50 / p95, µs | CH p50 / p95, µs | Scoped vs owned | Scoped vs CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 92.375 / 106.542 | 91.041 / 105.208 | 116.500 / 132.333 | −1.44% / −1.25% | −21.85% / −20.50% |
| 64 | 136.500 / 159.000 | 130.583 / 151.875 | 232.416 / 259.208 | −4.33% / −4.48% | −43.81% / −41.41% |
| 64 dense | 278.271 / 316.958 | 259.875 / 289.208 | 352.062 / 375.792 | −6.61% / −8.76% | −26.18% / −23.04% |

The C++ part was already loaded. The read timer includes the scoped
reset and release. It excludes preparation, the forced Boehm collection
before each Crystal read, serialization, sink construction and byte
comparison. With RowBinary serialization included, median times on
64 marks were 343.96 µs owned, 337.44 µs scoped and 461.83 µs for CH.
For dense arrays those medians were 965.06, 943.54 and 1,111.17 µs.

| Marks | Median Boehm bytes per warm read, owned → scoped | Scoped mapping setup p50, µs | First read p50, µs, owned → scoped | First scoped read, median Boehm bytes |
| --- | ---: | ---: | ---: | ---: |
| 4 | 293,584 → 6,880 | 38.75 | 117.83 → 122.06 | 302,752 |
| 64 | 417,024 → 100,896 | 32.75 | 174.79 → 170.29 | 418,624 |
| 64 dense | 969,984 → 100,896 | 32.33 | 608.38 → 605.48 | 1,009,360 |

Boehm counters include allocator rounding. The first read fills the
pools and can cost more than an owned scan. A separate control switched
between both modes in the same candidate executable. Across 960 warm
reads per layout and mode, scoped p50 / p95 changed by −4.27% / −5.93%
on 64 marks and −6.12% / −9.05% on the dense case.

The scoped path won 66, 89 and 96 of 96 paired process medians against
the baseline. Resampling intact process rounds within each main run
(2,000 draws) gave 95% intervals for p95 changes of [−3.48%, +0.63%],
[−6.53%, −2.32%] and [−10.06%, −7.59%]. The four-mark tail improvement
is inconclusive. Recheck after changing the layout, compiler, allocator
or reader lifetime.

The separate profiles show a trade-off. Median time acquiring decoded
destinations fell from 10.12 to 1.16 µs for 64 marks and from 18.90 to
1.13 µs for dense arrays. Median LZ4 time rose from 48.17 to 50.25 µs
and from 153.46 to 157.79 µs respectively. The cause is still open.
All profiled arms checked and decoded every selected frame. Crystal
mapped once per session and performed zero remaps during reads. Each
successful scan matched the complete RowBinary oracle. All six binaries
rejected both a bad final frame checksum and a changed final oracle byte.

#### Reusing scoped mark descriptors and lane bindings

The scoped reader now keeps one descriptor per active mark position and
an array of read-only lane views in the session workspace. The descriptor
is tied to its original plan and lane array. The next scan can select a
different range, so each use binds the current absolute mark, checks the
callback order, reloads the row count and rebuilds its offsets. Adjacent
MRK4 lanes borrow from one checked payload. This avoids constructing a
physical window and detached shards. A range that cannot use one
contiguous payload falls back to the window reader.

The pool retains at most 4,096 descriptors and 65,536 lane slots per
session. Larger scans can use temporary owners. On success, decode failure
or callback failure, the workspace drops references to the payload, lane
slices and all five metadata and offset spans. Ordinary marks still own
their data and may outlive the session. Transport records, type traversal,
wire bytes and logical values are charged on each use. The
[descriptor specs](../spec/compact_columnar_descriptor_reuse_spec.cr)
compare overlapping ranges against ordinary marks, including an uneven
last mark and a failed NULL-map validation between good reads.

Two release diagnostics measured pre-rounding requests at the Crystal
GC entry points. One grouped requests by size and a second instrumented
the reader stages. Their totals matched on the primary set. Both builds
used scoped slabs and a retained mapping. The baseline was `ecddf3f`.

| Marks | Warm requests before → after | Warm requested bytes before → after | First read requested bytes before → after |
| --- | ---: | ---: | ---: |
| 4 | 114 → 30 | 5,903 → 2,475 | 305,559 → 303,523 |
| 64 | 1,674 → 330 | 82,284 → 27,436 | 390,356 → 357,540 |
| 64 dense | 1,674 → 330 | 82,284 → 27,436 | 980,756 → 947,940 |

The second fixture path adds one byte to each full read. The warm totals
repeated after empty, single-mark, prefix, suffix and interior selections.
Ordinary scans requested 16 additional bytes for the workspace, with the
same number of requests. On 64 marks the scoped scan removed 31,808 bytes
of window and shard construction, 11,776 bytes of mark objects, 5,632
bytes of ranges and 5,632 bytes of binding allocations. The remaining
27,436 bytes split across binding and mark setup (7,680 each), reader
dispatch and budget creation (5,632), scan image and geometry (5,308)
and other scan state (1,136).

The [two-revision run](../benchmarks/clickhouse_read_rows/NESTED.md#comparing-scoped-descriptor-reuse)
used one worker, an Apple M2 Max, Crystal 1.22.3 release with Boehm and
direct ClickHouse 26.12 `readRows` at `4eee6cbf67`. Both Crystal arms
used `with_reusable_columnar_scan`. Each read traversed all 8,192 rows
of `Array(Tuple(x UInt32, y Nullable(Int32)))` on the same warm part.
Two independently generated sets from ClickHouse 26.12.3.7 passed
`CHECK TABLE` and reproduced all nine data, MRK4 and RowBinary hashes.
The second set reversed layout order. Each set ran 48 balanced rounds,
six warmups and 20 measured reads per process. The table pools 1,920
unprofiled reads per cell. It gives medians and nearest-rank p95 in µs.

| Marks | Before p50 / p95 | After p50 / p95 | CH p50 / p95 | Change vs before | Change vs CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 90.876 / 101.375 | 88.875 / 99.208 | 116.083 / 123.000 | −2.20% / −2.14% | −23.44% / −19.34% |
| 64 | 130.395 / 144.958 | 118.167 / 132.292 | 231.605 / 239.167 | −9.38% / −8.74% | −48.98% / −44.69% |
| 64 dense | 259.750 / 280.750 | 247.729 / 267.626 | 351.792 / 364.166 | −4.63% / −4.67% | −29.58% / −26.51% |

Read time covers scan reset, acquisition, validation, decode and scoped
release. Reader preparation, forced pre-read collection, sink setup,
serialization and oracle comparison are separate. C++ has a loaded part
and creates a reader per scan. Crystal keeps its reader and mapping open.
With serialization included, median latency before / after / CH was
294.67 / 292.46 / 329.38 µs for 4 marks, 335.90 / 322.75 / 460.25 µs
for 64 and 941.96 / 927.58 / 1,108.46 µs for dense arrays. These are
storage measurements on one selected column. They exclude SQL execution.

| Marks | Warm Boehm bytes before → after | CH requests / requested bytes | Setup p50 after, µs | First read p50 before → after, µs | First read Boehm bytes after |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 7,120 → 3,648 | 256 / 731,455 | 37.27 | 122.17 → 120.88 | 302,232 |
| 64 | 100,896 → 31,280 | 2,537 / 752,581 | 34.67 | 171.02 → 159.71 | 374,304 |
| 64 dense | 100,896 → 31,280 | 2,537 / 1,674,566 | 36.04 | 604.92 → 565.81 | 965,040 |

Allocation columns are medians. Boehm counts include allocator rounding.
CH uses a separate system allocator pass on macOS. The counters have
different coverage and cannot establish a ratio of live memory or RSS.
The scoped candidate won 82, 96 and 96 of 96 paired process medians
against the baseline. Resampling paired processes within each fixture
set (2,000 draws) gave 95% intervals for relative p95 changes of
[−3.39%, −0.83%], [−9.54%, −7.48%] and [−5.66%, −3.81%].
A separate run of both APIs in each plain executable (960 reads per
layout and mode) reproduced the 64-mark scoped gains within 0.4
percentage points. On four marks it found only −0.53% / −0.13%.
Ordinary p50 and p95 changed by less than 1% in either direction.

All six arms rejected a bad last checksum and a changed final oracle byte.
Each successful read reproduced the complete RowBinary output. Profiles
recorded one LZ4 decode and checksum per mark, direct padded destinations,
zero Crystal slice copies and no remaps. A separate late-corruption check
failed twice before any callback and then reread the intact prefix.
Removing scope cleanup or the split transport record charge in isolation
failed the corresponding tests.

**LZ4 alignment.** A diagnostic build placed the first full-frame
destination in each slab slice at its packed address or on a 16- or
64-byte boundary. It kept seven private tail bytes per frame. The four
large destinations were already 64-byte aligned. On the two 64-mark
layouts 5 and 13 packed destinations were 64-byte aligned. Forcing
16-byte alignment added 540 and 193 bytes. Forcing 64-byte alignment
added 2,140 and 1,649 bytes. Block capacities stayed at 262,144 bytes
for ordinary parts and 851,968 bytes for dense arrays.

| Fixture | Packed p50 / p95, µs | 16-byte p50 / p95, µs | 64-byte p50 / p95, µs |
| --- | ---: | ---: | ---: |
| 64 | 121.77 / 132.50 | 122.02 / 136.63 | 122.58 / 134.83 |
| 64 replay | 121.27 / 132.79 | 120.63 / 132.71 | 119.77 / 130.50 |
| 64 dense | 250.63 / 281.13 | 252.04 / 295.29 | 251.92 / 308.88 |
| 64 dense replay | 250.79 / 269.13 | 250.69 / 270.38 | 251.83 / 270.67 |

The placement comparison used the same executable for all three modes
and stopped at callback entry. Each cell has 24 balanced rounds of five
plain reads. All 95% bootstrap intervals for paired median differences
included zero. Retain packed storage. Recheck alignment on other CPUs,
frame sizes and codecs before generalizing. In the separate main profiles
dense LZ4 still took 157.48 µs in Crystal and 132.96 µs in CH at p50.
Checksum medians were 38.80 and 13.75 µs. These stages remain candidates
for further work even though the complete Crystal read was faster.

#### CityHash128 on Compact frames

The previous dense scan spent 38.80 µs in the Crystal checksum timer
and 13.75 µs in ClickHouse. The baseline built a checked eight-byte
slice for each word. Its ARM64 reader had four calls to the 32-byte
helper per full 128-byte block and another call site in the tail.
Each helper repeated index normalization, overflow and range checks.

[CityHashV1](../src/crystal-click/internal/city_hash_v1.cr) now checks the entire
long input span once, then loads eight bytes at a time through byte
pointers. The first 16 bytes supply the seed for the unseeded entry
point, so its long path begins at 144 bytes. The seeded path starts at
128. Each complete block is in range. A partial tail reads 32-byte
windows back from the end, overlapping the preceding complete block
by at most 31 bytes. No padding or word alignment is required. Short
inputs still use checked loads. LLVM emitted eight paired loads and
one loop branch for each full block in both reader builds.

**Isolated control.** The table shows median µs per scan over 24
processes per cell. Each process checked both checksum halves, warmed
up 20 times and timed 1,000 scans of the compressed `items` frames.
The selected bytes were cross-checked from the MRK4 substream offsets.
All five arms used the same loop and accumulated both halves. The C++
control calls the pinned CityHash v1.0.2 implementation through FFI.

| Marks | Baseline | Force inline only | One span, no inline | One span | C++ via FFI |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 13.933 | 11.636 | 5.310 | 4.429 | 4.554 |
| 64 | 15.835 | 13.386 | 6.115 | 5.191 | 5.076 |
| 64 dense | 40.242 | 33.466 | 15.738 | 13.025 | 13.125 |

The median of paired speedups was 1.18–1.20× with forced inlining
alone, 2.56–2.60× with one checked span and the helper kept out of
line, and 3.07–3.16× with both changes. Applying the span change
removed most of the cost even with calls still present. Changing
the load representation also enables LLVM to reuse and pair loads.
These measurements do not assign an independent cost to each branch.

**Storage comparison.** The [replay procedure](../benchmarks/clickhouse_read_rows/NESTED.md#comparing-cityhash128-loads)
uses the same plain and instrumented ClickHouse 26.12.4.8 readers
(`4eee6cbf676d`) and the same data, marks and RowBinary hashes as the
descriptor comparison. Both fixture sets were generated independently
with ClickHouse 26.12.3.7. Each part contains 8,192 rows of
`items Array(Tuple(x UInt32, y Nullable(Int32)))`. Only the hash
implementation changed between the two Crystal reader builds, from
`e72e975` to this revision, on an Apple M2 Max with Crystal 1.22.3
and LLVM 23.1.8.

Each cell pools 1,920 measured scans from two runs of 48 balanced
process rounds with six warmups and 20 samples per process. The replay
reversed layout order. The single-worker plain read includes scoped
cleanup. Reader preparation, forced pre-read Boehm collection, sink
creation, serialization and the byte comparison are separate. Crystal
retains its reader, mapping and slabs. ClickHouse prepares a reader on
a loaded part for each scan. This measures storage reads without SQL.

| Marks | Read before, µs p50 / p95 | Read after | CH readRows | Change from before | Change from CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 89.87 / 105.75 | 80.96 / 95.75 | 118.04 / 135.75 | −9.92% / −9.46% | −31.42% / −29.47% |
| 64 | 119.88 / 140.17 | 109.73 / 130.29 | 237.21 / 278.29 | −8.46% / −7.05% | −53.74% / −53.18% |
| 64 dense | 257.65 / 296.50 | 229.83 / 267.25 | 364.23 / 419.00 | −10.79% / −9.87% | −36.90% / −36.22% |

Crystal improved the median read in 95, 95 and 96 of 96 paired process
rounds respectively. Resampling whole paired processes within each run
gave 95% intervals for the p95 change of −11.62% to −7.71%, −9.02% to
−5.80% and −10.69% to −8.30% against the baseline. With RowBinary
serialization included, median times fell by 3.51%, 4.07% and 3.16%.
Median Boehm read bytes went from 3,296 to 3,648 for four marks and
remained 31,280 on both larger layouts. The change targets CPU work.

| Marks | Checksum before, µs p50 / p95 | Checksum after | CH checksum | p50 speedup over baseline |
| --- | ---: | ---: | ---: | ---: |
| 4 | 14.75 / 17.58 | 5.08 / 5.71 | 4.71 / 5.17 | 2.90× |
| 64 | 16.67 / 20.37 | 5.83 / 7.67 | 5.92 / 6.41 | 2.86× |
| 64 dense | 40.29 / 48.79 | 13.91 / 19.71 | 13.80 / 15.25 | 2.90× |

Separate profile builds timed hashing inside the reader. The checksum
median improved in all 96 paired rounds on each layout. Relative to
ClickHouse the new medians were +7.92%, −1.45% and +0.84%. The
instrumented checksum p95 was still 10.51%, 19.57% and 29.27% higher.
In particular, on 64 marks the new checksum p95 was 6.63 µs in the
first run and 9.26 µs in the replay. Profile timers, cache state and
interleaving with decode differ from the isolated loop.

A separate confirmation repeated both runs with the same binaries and
part files. It is excluded from the tables. Plain read p50 fell 10.72%,
8.23% and 10.21% against the baseline, and p95 fell 9.24%, 7.48% and
10.23%. Checksum p95 remained above ClickHouse by 11.34%, 14.42% and
23.39%. The direction repeated, but the magnitude varied.

**Checks and remaining work.** Each scan verified the frame checksums,
row grid and byte-exact RowBinary. Each selected frame was hashed and
decoded once. Both runs used 92,646, 98,632 and 259,363 checksum bytes
per Crystal scan, with no remap or slice copy. Independent C++ comparisons
covered 17,404 read-only guarded slices with both boundaries and all 64
address residues, seeded and unseeded hashing, 2,048-byte chaining and
1,994 split-update cases. Wrong seed and tail offsets failed fixed
ClickHouse vectors. Flipping either half of the last stored checksum
or its final payload byte rejected each damaged scan before the callback.
The same session could read the valid prefix after each failure.

On dense arrays, LZ4 took 164.13 µs at p50 versus 135.04 µs in the
ClickHouse profile. It accounts for a larger remaining stage difference
than hashing. Repeat the comparison for other CPUs, compilers, layouts
or concurrency levels before transferring these results.

#### Disjoint LZ4 cursors on Compact frames

On the dense part, 62,752 of 70,970 matches fit the short-token
margins. Of those, 52,528 have no literals and 34,589 are four-byte
matches with no literals (token zero). Only 1,986 of all matches have
a distance below eight. Matches starting in the two value streams
account for 24,302 in `x` and 45,625 in `y`. These counts come from the
compressed bytes, independently checked against MRK4 and liblz4.
They describe the workload. They do not attribute time to individual
tokens.

The [ClickHouse decoder](https://github.com/ClickHouse/ClickHouse/blob/4eee6cbf676da4861116da8b739389ae5e73c9a6/src/Compression/LZ4_decompress_faster.cpp#L462-L527)
uses advancing input and output pointers. At default settings the
two 64-mark parts select its eight-byte loop, which skips the literal
copy for zero lengths. The four-mark frames exceed 32 KiB and use
adaptive dispatch. The old Crystal loop returned to the general
index and margin checks after every short match. In the ARM64
`decode_indexed_frame` binary this included rebuilding the input
address and reading two bounds-related values from the stack.

The [disjoint padded decoder](../src/crystal-click/internal/lz4.cr) now keeps
cursors across short matches. Its back edge compares them to two
precomputed limits, one of them still loaded from the stack in the
plain ARM64 reader. Zero-literal tokens below 15 go straight to the
distance check. For one to fourteen literals the decoder copies 16
bytes, advances by the actual count and validates the distance
against the logical prefix. The cursors start in range and the maximum
advance fits inside the prevalidated Int32-sized destination. This
lets the two distance checks use a bounded cursor difference without
a checked narrowing conversion at every match. Extension tokens
stay unconsumed for the checked loop.

**Isolated decoder.** To separate the loop change from the literal
copy width, the first cursor version kept checked Int32 conversions.
Each cell is median µs per scan of the selected frames into reusable
destinations. Each of the two fixture sets ran all 24 process orders,
with 20 warmups and 80 samples per process. Split copies use eight
or sixteen bytes depending on literal length.

| Marks | Indices, split | Indices, 16 B | Cursors, split | Cursors, 16 B |
| --- | ---: | ---: | ---: | ---: |
| 4 | 49.21 | 49.83 | 40.08 | 37.08 |
| 64 | 54.29 | 54.50 | 45.42 | 42.00 |
| 64 dense | 159.33 | 159.79 | 152.42 | 151.33 |

A fixed literal copy alone did not help. Changing loop form with the
old copy width reduced the dense median by 4.34%. The combined change
reduced it by 5.02%. Most eligible dense matches skip literals entirely.

In a separate 20-round reader screen, using the bounded conversion
reduced dense LZ4 p50 from 160.14 to 151.56 µs. Forcing the decoder
out of line gave 153.00 µs. Passing output pointers through the copy
helpers gave 155.75 µs and raised LZ4 p50 on both ordinary layouts.
The selected variant keeps the existing helpers and inlining policy.
The screen is excluded from the reader results below.

A second isolated test used the final decoder and the pinned C++
`decompressImpl<8>` through FFI. For dense arrays the median fell
from 154.09 to 143.22 µs versus 131.78 µs in C++. This test reused
one destination and timed groups of eight scans. It checked output
against liblz4. Inlining, buffer reuse and dispatch differ from the
full reader, especially on the four-mark part.

**Reader comparison.** The [replay procedure](../benchmarks/clickhouse_read_rows/NESTED.md#comparing-the-disjoint-lz4-loop)
compares `f4c4491` with this revision on an Apple M2 Max, Crystal
1.22.3 and LLVM 23.1.8. The only changed reader source is `lz4.cr`.
The C++ reader was rebuilt at `4eee6cbf676d`, the source revision
of ClickHouse 26.12.4.8 (local CMake version 26.12.4.1). ClickHouse
26.12.3.7 generated two sets of the same three Compact parts. All
nine data, MRK4 and independent RowBinary hashes matched in each set.

Each table reports p50 / p95 in µs for 1,920 scans per cell, with
48 balanced process rounds per run, six warmups and 20 timed scans
per process. The replay reversed the layout order. Each scan read
8,192 rows of `items Array(Tuple(x UInt32, y Nullable(Int32)))`
with one worker. Crystal reused its reader, mapping and slabs with
Boehm enabled. ClickHouse prepared a reader per scan on a loaded
part. Plain read includes checksum verification, decoding and scoped
release. It excludes reader preparation, forced pre-scan collection,
serialization and byte comparison. Separate profile builds timed LZ4
inside each reader. Both readers verified the row grid and byte-exact
RowBinary. The profile recorded one checksum and one decode per
selected frame, with no remap or slice copy in Crystal.

| Marks | LZ4 before, µs p50 / p95 | After | CH LZ4 | Change from before | Change from CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 47.13 / 54.63 | 41.50 / 48.92 | 43.13 / 49.79 | −11.94% / −10.45% | −3.77% / −1.76% |
| 64 | 50.79 / 59.71 | 44.21 / 52.84 | 44.71 / 50.88 | −12.95% / −11.50% | −1.10% / +3.86% |
| 64 dense | 162.75 / 181.88 | 148.10 / 168.04 | 133.55 / 147.12 | −9.00% / −7.61% | +10.90% / +14.22% |

| Marks | Read before, µs p50 / p95 | After | CH readRows | Change from before | Change from CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 79.75 / 93.33 | 76.75 / 91.46 | 117.50 / 131.92 | −3.76% / −2.01% | −34.68% / −30.67% |
| 64 | 108.96 / 128.71 | 105.38 / 124.92 | 236.25 / 260.13 | −3.29% / −2.95% | −55.40% / −51.98% |
| 64 dense | 228.46 / 258.92 | 219.58 / 251.79 | 356.83 / 400.04 | −3.88% / −2.75% | −38.46% / −37.06% |

The dense LZ4 median fell in 95 of 96 paired process rounds. Its
gap to ClickHouse narrowed from 21.87% to 10.90%. The gap remains
in both runs and in the standalone test. On 64 ordinary marks, the
median difference from ClickHouse changed sign between runs
(+0.28% and −1.75%). Its p95 remained higher. On four marks the
95% interval for the p95 change against ClickHouse includes zero.

Plain read medians improved in 80, 84 and 90 of 96 paired rounds
respectively. Resampling 2,000 sets of paired 20-scan processes
within each run gave 95% intervals for the p95 change from baseline
of −4.43% to −0.32%, −5.04% to −0.88% and −4.87% to −0.81%.
The median Boehm byte count per read went from 3,376 to 3,648 on
four marks and stayed at 31,280 on both larger layouts. The read
timer excludes RowBinary serialization. Including it changes the
dense median from 935.38 to 927.56 µs (−0.84%) versus 1,124.35 µs
in ClickHouse. The two ordinary layouts changed by less than 0.4%
at p50 with serialization included.

A separate repeat of the full matrix with the same binaries gave
dense LZ4 p50 / p95 of 165.66 / 184.21 µs before, 150.21 / 168.25 µs
after and 135.16 / 146.09 µs in ClickHouse. Dense read time fell
from 232.35 / 265.29 to 223.08 / 253.46 µs versus 363.10 / 414.88 µs.
In this repeat both four-mark arms recorded a median of 3,648
Boehm bytes per read. The repeat is excluded from the tables.

At this revision Crystal still branched on length and specialized
four-byte matches. The ClickHouse eight-byte loop issues a second
copy unconditionally. The [follow-up experiment](#short-lz4-match-copies-on-compact-frames)
tests these choices separately.

**Safety and scope.** The inner loop requires disjoint buffers,
18 bytes of actual input and 32 bytes of logical output remaining.
A short sequence consumes at most 17 input bytes and produces at
most 14 + 18 output bytes. Match copies retain the existing seven
writable padding bytes. The exact-output and original padded APIs
keep their existing decoding paths.

The release differential tests used 264 native frames, 33,792 frame
mutations, 200,000 generated cases, 32,346 guard-page cases and
137,984 combinations of tokens, distances and capacities. The suite
also caught three injected errors in length extensions, literal
copies and distance checks. On both fixture sets, changing either
checksum half or a payload byte in the last selected frame rejected
the scan before publication. The same mapping could still read the
intact prefix. The x86-64 probes under Rosetta covered the frame,
mutation, generated and guard-page cases only. Remeasure on native
Intel hardware, other compression mixes or different compiler builds.

#### Short LZ4 match copies on Compact frames

The [ClickHouse 26.12 decoder](https://github.com/ClickHouse/ClickHouse/blob/4eee6cbf676da4861116da8b739389ae5e73c9a6/src/Compression/LZ4_decompress_faster.cpp#L645-L666)
copies two eight-byte words before checking for a longer match in
its eight-byte loop. A [separate short-pair path](https://github.com/ClickHouse/ClickHouse/blob/4eee6cbf676da4861116da8b739389ae5e73c9a6/src/Compression/LZ4_decompress_faster.cpp#L495-L518)
copies 8 + 8 + 2 bytes unconditionally. Under the default dispatch
rules the selected frames on both 64-mark parts use the first loop.
The four-mark frames use adaptive dispatch.

On the dense part, 50,694 short matches have no literals, distance
at least eight and enough input and output for the disjoint fast loop.
Of those, 32,877 have length four and none exceed 16. On the regular
64-mark part, four such matches have length 17 or 18. The comparison
therefore includes synthetic cases for the whole range. A scalar
walk of the marked frames verified the expanded bytes with liblz4.

The baseline special-cases token zero and otherwise loops in eight-byte
steps. For the 50,694 matches above, it requests 354,700 bytes of
match stores. Two unconditional words would request 811,104 bytes,
and always appending two bytes would raise this to 912,492. These
counts include speculative writes to future output. They describe
the source operations. Physical memory traffic was not measured.

**Which branches to keep.** Each row below gives the plain reader
p50 in µs over 24 balanced rounds of 20 scans. The two experiments
had separate controls. An additional decoder-only replay on both
fixture sets found the same ranking for the fixed word copies.

| Short match policy | 4 marks | 64 marks | 64 dense |
| --- | ---: | ---: | ---: |
| First control, separate four-byte case | 76.27 | 106.42 | 221.60 |
| Drop that case, retain the word loop | 74.21 | 105.88 | 218.13 |
| Always copy 8 + 8, then check the tail | 78.58 | 109.21 | 230.62 |
| Always copy 8 + 8 + 2 | 77.77 | 109.29 | 224.85 |
| Share the 8 + 8 loop with literal pairs | 94.19 | 124.25 | 284.02 |
| Share 8 + 8 + 2 with literal pairs | 96.21 | 124.81 | 284.46 |
| Second control, separate four-byte case | 76.92 | 109.77 | 231.31 |
| Drop that case, retain the word loop | 74.29 | 108.17 | 225.73 |
| Also fill 18 bytes at distance one | 72.77 | 105.14 | 227.77 |
| Also fill the logical length at distance one | 79.06 | 110.83 | 240.73 |

The fixed word copies apply at distances of at least eight. Only
the two shared versions change pairs with literals. The shared
versions still skip the literal copy when the literal length is zero.
The regressions rule out replacing this loop wholesale on these parts.
They do not isolate branch prediction from the cost of extra stores.

Among the dense short matches without literals, 1,631 have distance
one, including 1,624 four-byte matches. Removing the token-zero
shortcut sends them through a growing overlap copy. A fixed fill
avoids that loop. It lowered the ordinary read medians in the second
experiment. The dense median was slightly higher than with the
shortcut removal alone. The comparison below tests the combined
change against the original reader.

**Bounds.** Only the disjoint padded loop changes. Check the distance
against the produced prefix before loading the previous byte. With
zero literals and a match nibble below 15, the maximum length is 18.
The 32-byte logical output margin covers the entire fill, even without
padding. Advance by the logical length. Future matches cannot refer to
speculative bytes. For other distances the existing copier preserves
forward overlap and its seven-byte padding limit. Extended lengths,
the exact-output API and the original padded API are unchanged.

**Reader comparison.** The baseline is `f437d5d` on Apple M2 Max,
Crystal 1.22.3 and LLVM 23.1.8. The C++ arms use the pinned
`4eee6cbf676d` ClickHouse 26.12 source and separate plain and
profiled `readRows` binaries. This is the 26.12.4.8 source revision.
The checkout reports 26.12.4.1. Both rebuilt executables match the
previous SHA-256 digests. ClickHouse 26.12.3.7 generated both
fixture sets. All nine hashes per set match the previous test.

Each measurement covers 8,192 rows of
`Array(Tuple(x UInt32, y Nullable(Int32)))` with one worker.
Crystal reuses its mapping, reader and slabs with Boehm enabled.
ClickHouse opens a reader per scan on a loaded part. The plain read
includes frame checksums, decoding and, in Crystal, scoped release.
It excludes preparation, forced pre-scan collection, RowBinary
output and byte comparison.
Both sides check ordered RowBinary against the oracle on every scan.
Separate profiled builds measure LZ4. Each frame must be checked and
decoded once. The Crystal path must use direct disjoint decode with
no remapping or slice copies.

The tables show p50 / p95 in µs. Each cell pools two runs of 48
balanced rounds with six warmups and 20 timed scans per process,
for 1,920 observations per cell. The second run reverses layout
order on a separately generated copy. The exploratory samples above
are excluded.

| Marks | LZ4 before, µs p50 / p95 | After | CH LZ4 | Change from before | Change from CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 40.92 / 79.63 | 37.13 / 75.29 | 45.17 / 57.29 | −9.27% / −5.44% | −17.81% / +31.42% |
| 64 | 45.56 / 59.17 | 40.92 / 54.54 | 46.21 / 60.00 | −10.20% / −7.82% | −11.46% / −9.10% |
| 64 dense | 152.87 / 170.96 | 150.27 / 167.96 | 139.08 / 151.58 | −1.70% / −1.75% | +8.04% / +10.81% |

| Marks | Read before, µs p50 / p95 | After | CH readRows | Change from before | Change from CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 77.71 / 148.71 | 74.12 / 148.67 | 125.25 / 199.04 | −4.61% / −0.03% | −40.82% / −25.31% |
| 64 | 107.00 / 139.75 | 102.48 / 134.63 | 247.83 / 334.21 | −4.23% / −3.67% | −58.65% / −59.72% |
| 64 dense | 225.10 / 260.71 | 220.75 / 253.50 | 379.56 / 504.50 | −1.93% / −2.76% | −41.84% / −49.75% |

Read p50 fell on all three layouts in all four runs, including a
second complete pair of runs excluded from the tables. In that
repeat, read p50 / p95 changed by −3.00% / +3.54% on four marks,
−4.71% / −2.79% on 64 marks and −2.04% / −0.59% on dense marks.
On dense frames the repeat measured LZ4 at 152.73 / 192.34 µs
versus 140.29 / 168.13 µs in ClickHouse. Crystal still spends more
time decompressing these frames even though the complete read is
faster. These measurements cover a warm, single-column storage scan.
They do not predict SQL query performance.

Only the ordinary 64-mark read showed a consistent p95 reduction.
Resampling paired processes within each run 2,000 times gave 95%
intervals of −6.11% to −1.14% and −5.46% to −0.66% for that layout.
The other read p95 intervals included zero. In the first half of
the repeat, dense read p95 rose from 298.71 to 459.62 µs. In the
reverse half it went from 254.92 to 254.21 µs. All 51 of the 960
candidate reads above 1.75 times the median in the slower run fell
in nine consecutive processes. Their median RowBinary write time
also rose from 787 µs overall to 1,854 µs. The cause is unresolved.
All samples are retained.

Median Boehm bytes per read were unchanged at 3,648 and 31,280 on
the ordinary layouts. On dense marks they went from 31,952 to 31,488,
then stayed at 31,280 for both builds in the repeat. The main dense
read plus RowBinary median changed by only −0.09% (982.73 to
981.81 µs, versus 1,165.15 µs in ClickHouse). On four marks the
combined p95 was 738.00 µs against 445.21 µs in ClickHouse.

**Checks and limits.** The compiled ARM64 reader uses a byte broadcast
and 16-byte and two-byte stores for the distance-one fill. The two
final builds and their corresponding screening builds have identical
instructions in the function containing the decoder. The new test
covers lengths 4 through 18 and distances 1 through 18 with a second
dependent match at the two fast-loop margins. It rejected five injected
errors covering cursor advance, source advance, final word copy,
repeat byte and fill length.

The selected path passed differential checks on 264 native frames,
33,792 frame mutations, 200,000 generated cases, 32,346 guard-page
cases and 137,984 token, distance and capacity combinations. Repeating
the frame, mutation, generated and guard-page probes under Rosetta
checked x86-64 correctness only. Corrupting either half of the checksum
or the last frame's payload prevented batch publication on both sets.
The same mapping still served the intact prefix. The comparison also
rejected an incorrect RowBinary oracle in every arm. Remeasure after
changes to compiler, CPU, match distribution, padding or scan lifetime.

#### Keeping match extensions in the Compact LZ4 loop

On the dense part, only 324 of 38,050 adjacent pairs of short matches
without literals read the previous match's logical output. The input
and output cursors still depend on each preceding length. Of 70,970
matches, 62,752 qualified for the old short loop. Another 7,758 had
a single extension byte and satisfied the loop margins. Of those,
5,976 sat between two eligible short matches. The ordinary 4- and
64-mark parts had only 0 and 79 eligible extensions. A scalar token
walk matched liblz4 byte for byte on both fixture sets.

**IR and code generation.** Both 64-mark layouts select
[`decompressImpl<8, false, false>`](https://github.com/ClickHouse/ClickHouse/blob/4eee6cbf676da4861116da8b739389ae5e73c9a6/src/Compression/LZ4_decompress_faster.cpp#L590-L666)
under the default ClickHouse dispatch. The four larger frames use
adaptive dispatch. In the optimized C++ IR, a `load i16, align 1`
reads the distance. A loop carries the input pointer and length through
extension bytes and merges them with the short path using PHIs.
Crystal at `67b519b` exits the pointer loop on either extended nibble,
converts both cursors to indices and later rebuilds them. For zero
literals, LLVM already combines the two byte loads, shift and OR into
one ARM64 `ldurh`. The selected change leaves this short path intact.

**Change and limits.** With 0–14 literals the first extension byte
is at offset 3–17, inside the existing 18-byte input margin. Lengths
19–273 now stay in the disjoint padded loop. Check the full logical
output space before advancing either cursor. The 32-byte fast margin
alone cannot cover these lengths. A continuation byte of 255, long
literal length or insufficient space returns the untouched token to
the checked parser. Validate distance against the produced prefix
including literals. Reuse the wide copier at distance 16 or greater,
the repeat fill at one and forward copies otherwise. Keep the
seven-byte padding bound. Exact output and the original padded API
are unchanged.

The plain ARM64 function containing the decoder grew from 2,444 to
3,084 bytes. All eligible dense extensions had distance at least 16.
The experiment measures the complete change including copy selection
and code layout. It does not isolate a per-branch cost. Two additional
24-round screens tested alternatives on top of this change. Loading
the next three-byte packet before storing the current match increased
paired median read times by 5.65–10.56% across the six layout/run
combinations. An explicit unaligned distance load for variable literal
lengths produced mixed results on dense reads (+0.94% and −3.29%).
Neither alternative is enabled.

**Measurements.** The [paired reader procedure](../benchmarks/clickhouse_read_rows/NESTED.md#match-extensions-and-compiler-output)
uses the same M2 Max, Crystal 1.22.3 with LLVM 23.1.8, ClickHouse
26.12 revision `4eee6cbf676d` and two byte-identical fixture sets
as the preceding comparison. Each scan reads 8,192 rows of
`Array(Tuple(x UInt32, y Nullable(Int32)))` with one worker.
Crystal reuses the mapping, plan and slabs with Boehm enabled.
ClickHouse creates a reader per scan on a loaded part. Both verify
frame checksums and compare ordered RowBinary bytes against the
oracle on every scan. The plain read excludes preparation, forced
pre-scan collection, serialization and comparison. Separate profiled
binaries time LZ4. Each cell below pools 1,920 samples from two runs
in opposite layout order, each with 48 balanced rounds, six warmups
and 20 measured scans per process. Deltas compare elapsed times.

| Marks | LZ4 before, µs p50 / p95 | After | CH LZ4 | Change from before | Change from CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 37.88 / 45.96 | 37.79 / 45.42 | 43.42 / 51.00 | −0.22% / −1.18% | −12.96% / −10.95% |
| 64 | 41.16 / 51.63 | 41.13 / 50.17 | 44.54 / 52.29 | −0.09% / −2.82% | −7.66% / −4.06% |
| 64 dense | 150.42 / 171.63 | 134.96 / 155.04 | 134.08 / 148.95 | −10.28% / −9.66% | +0.65% / +4.09% |

| Marks | Read before, µs p50 / p95 | After | CH readRows | Change from before | Change from CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 73.58 / 87.38 | 73.67 / 87.46 | 119.79 / 142.33 | +0.11% / +0.10% | −38.50% / −38.55% |
| 64 | 104.48 / 129.08 | 104.60 / 130.04 | 238.69 / 295.54 | +0.12% / +0.74% | −56.18% / −56.00% |
| 64 dense | 225.50 / 258.75 | 209.75 / 240.96 | 361.40 / 435.21 | −6.98% / −6.88% | −41.96% / −44.63% |

The dense read median improved in all 96 main rounds. A second full
pair of runs measured dense LZ4 at 162.29 / 310.71 µs before,
145.69 / 268.58 µs after and 153.71 / 256.63 µs in ClickHouse.
Dense read times were 241.13 / 494.42, 223.98 / 457.00 and
438.63 / 810.50 µs respectively. The paired process bootstrap 95%
interval for the dense read p95 change widened from −10.11% to
−5.17% in the main pair to −32.14% to +2.11% in the repeat. The
p95 improvement is uncertain. Ordinary read medians moved by less
than 1% in each pair.

Pooling all four runs, dense LZ4 p50 fell 9.98% to 139.75 µs,
essentially tied with ClickHouse at 139.58 µs. Dense read p50 fell
6.69% to 216.40 µs versus 384.25 µs. Including RowBinary production
reduced the median gain over the old reader to 1.46% (995.73 to
981.15 µs, ClickHouse 1,186.71 µs). Main median Boehm read allocation
was unchanged at 3,648 / 31,280 / 31,280 bytes. These are warm
single-column measurements. Remeasure on other CPUs, compiler builds,
match distributions or reader lifetimes before generalizing.

**Checks.** Each profile recorded one checksum and one decode per
selected frame. Crystal used direct disjoint output without remapping
or copying decoded slices. Both sides rejected a damaged frame and a
wrong RowBinary oracle. Additional probes damaged each checksum half
and the last payload byte, then read the intact prefix. The new specs
rejected eight injected faults. ARM64 differential tests covered 528
native frame visits across the two sets, 67,584 mutations, 200,000
generated inputs, 61,386 guard-page cases and 137,984 token, distance
and capacity combinations. The timed and final plain and profiled
builds have identical instructions in the decoder's enclosing function.

#### RowBinary numeric runs on Compact arrays

**What the compiler emitted.** On the nested fixture, the old Crystal
plan at `248f5d9` already flattened tuples. The body of each array
still dispatched `Numeric`, `NullableNumeric` and `ArrayNext` through
a seven-way opcode switch for each element. It reloaded the current
occurrence and addressed the lanes through the instruction operands.
The output buffer and the usual cursor registers were already on the
stack. Removing a heap allocation would not address this loop.

The C++ benchmark calls the column overload of `serializeBinary` once
per row. ClickHouse writes a VarUInt length, dispatches the tuple per
element, loops over the named fields and forwards through
`SerializationWrapper`. The nullable serializer writes a flag and
dispatches its child only for a present value. Each 32-bit numeric
serializer can store four bytes directly when the sink has room.
These calls are visible in the linked ARM64 binary. The optimized IR
was regenerated from the retained Release commands without the
profiling define. The five serialization method bodies match the
pinned revision, including in files with separate profiling edits.

**Change.** The plan recognizes array bodies made entirely of numeric
and nullable numeric leaves at the same child coordinate. Each mark
write binds data, width and optional null flags from the validated
lanes into a local table indexed by instruction position. The table
occupies 64 × 24 bytes on ARM64. Programs longer than 64 instructions
execute the original body. Plain numeric arrays keep their contiguous
copy. An inner array can qualify even when its enclosing array cannot.

For one to four fields LLVM inlines a loop for each arity. In the
two-field case the IR loads both bindings before the element loop and
advances the data pointers on its back edge. Width selection, null
handling and flush checks remain inside. Longer runs iterate over
bindings. A preliminary heap-backed table was slower and increased
Boehm allocation on these inputs. No pointer is saved in the plan or
shared across writes.

**Comparison.** The [nested reader procedure](../benchmarks/clickhouse_read_rows/NESTED.md#rowbinary-numeric-runs)
used one worker on Apple M2 Max, Crystal 1.22.3 release with Boehm and
the pinned ClickHouse 26.12.4.8 source at `4eee6cbf` (local build
version 26.12.4.1). Both fixture copies match the generator pins.
Each scan reads 8,192 rows of `Array(Tuple(x UInt32, y Nullable(Int32)))`.
The first two cases contain 20,476 elements and emit 176,096 bytes.
The dense case has 81,917 elements and emits 679,913 bytes.

Two pairs of forward and reverse runs give 3,840 measured samples per
plain arm and layout. Each run used 48 balanced process rounds, six
warmups and 20 samples per process. Tables pool individual times and
use the median and nearest-rank p95. Write includes the final flush.
The combined metric adds read and write per scan before taking either
quantile. Both exclude preparation, sink setup and comparison. Crystal
reuses the mapping and slabs. ClickHouse prepares a reader against the
loaded part. This measures warm storage and serialization without SQL.

| Marks | RowBinary before, µs p50 / p95 | After | CH RowBinary | Change from before | Change from CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 255.79 / 290.17 | 170.54 / 191.79 | 249.08 / 285.71 | −33.33% / −33.90% | −31.53% / −32.87% |
| 64 | 245.00 / 299.33 | 164.00 / 198.71 | 256.46 / 310.88 | −33.06% / −33.62% | −36.05% / −36.08% |
| 64 dense | 748.33 / 1265.58 | 539.35 / 924.79 | 770.19 / 1222.50 | −27.93% / −26.93% | −29.97% / −24.35% |

| Marks | Read before, µs p50 / p95 | After | CH readRows | Change from before | Change from CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 80.60 / 94.58 | 80.50 / 94.46 | 132.79 / 155.42 | −0.13% / −0.13% | −39.38% / −39.22% |
| 64 | 114.42 / 140.17 | 114.29 / 139.75 | 260.29 / 325.63 | −0.11% / −0.30% | −56.09% / −57.08% |
| 64 dense | 220.79 / 333.25 | 220.67 / 348.79 | 357.19 / 653.92 | −0.06% / +4.66% | −38.22% / −46.66% |

| Marks | Read + RowBinary before, µs p50 / p95 | After | CH read + RowBinary | Change from before | Change from CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 335.98 / 382.08 | 249.37 / 282.79 | 382.19 / 442.00 | −25.78% / −25.99% | −34.75% / −36.02% |
| 64 | 355.73 / 437.37 | 274.50 / 337.50 | 518.46 / 632.67 | −22.83% / −22.84% | −47.05% / −46.65% |
| 64 dense | 968.11 / 1597.08 | 760.19 / 1271.21 | 1127.40 / 1916.63 | −21.48% / −20.40% | −32.57% / −33.67% |

**Stability and cost.** The new write median beat the original in
192/192 paired process rounds on each ordinary layout and 190/192 on
dense arrays. Against C++ it won 192, 192 and 191 rounds respectively.
Absolute dense write p95 varied considerably. In the first pair it
was 1,063.13 µs versus 1,501.25 µs for C++. The repeat gave 580.25 µs
versus 809.29 µs. In both pairs the 95% paired process bootstrap
interval for the change in dense write p95 versus the baseline stayed
below zero (−38.08% to −20.28% and −28.98% to −26.47%). The pooled
dense read p95 rose 4.66%, with much smaller increases of 0.23% and
0.63% inside each pair. Keep the noisy runs in the comparison.

Boehm write deltas were 0 bytes at p50 and p95 for each layout, with
occasional 48-byte samples. The pre-sized sink is outside those
deltas. The larger inlined function costs code space. Its ARM64 body
grew from 721 to 1,810 instructions. For each revision the normalized
instructions matched between the timed binary and its separate IR
build. Remeasure for different CPUs, tuple arities, element counts
or compilers before increasing the unroll limit.

**Checks.** Each profiled scan recorded one checksum and one LZ4
decode per selected mark. Every scan compared its complete output
with the native RowBinary oracle. Both readers rejected a damaged
checksum and a wrong oracle. Separate probes corrupted each checksum
half and the final payload byte on both fixture sets and verified the
intact prefix was still readable. The recursive specs detected four
seeded errors in NULL handling, field ordering and occurrence selection
in short and long runs. They also cover empty arrays, VarUInt and sink
boundaries, reentry, retry and the 64/65-instruction fallback.

#### Reserving RowBinary output for numeric groups

The [numeric run](#rowbinary-numeric-runs-on-compact-arrays) writer used
to check for a flush and update a shared cursor for every flag and value.
For runs of one to four fields, the writer now sums each field's maximum
width, including one byte per nullable flag. It divides the free space
by that bound and caps the group at the remaining element count. Inside
the group it advances a local pointer and commits the actual byte count
once. A NULL writes only its flag. Wider runs keep checked field writes.

The IO path reserves space in the existing 4 KiB stack buffer. Flushes
happen outside the group. The scoped scan also accepts caller-owned
`Bytes` and writes directly into the remaining slice at each mark.
It shares the row program and register allocation with the IO writer.
When a full worst-case element no longer fits, checked writes can still
finish an exact-size result with trailing NULLs. The scan rejects a
read-only destination. A short buffer can contain a prefix after
`ArgumentError`. Retry from the beginning while the scan is active.
Both overloads enforce the same fiber, lifetime and reentry checks.

**Separating the two changes.** A balanced run in each fixture order
compared `73bb87c` and both sinks from the same new source. Each cell
uses 240 warm samples. The largest gain on dense arrays came from
reserving a group even when the destination remained `IO::Memory`.

| Marks | Original IO, µs p50 / p95 | Grouped IO | Grouped Bytes | Bytes vs grouped IO |
| --- | ---: | ---: | ---: | ---: |
| 4 | 133.92 / 140.54 | 111.23 / 122.00 | 102.40 / 108.46 | −7.94% / −11.10% |
| 64 | 133.35 / 139.00 | 111.38 / 117.46 | 102.67 / 107.25 | −7.82% / −8.69% |
| 64 dense | 489.77 / 536.00 | 225.23 / 248.88 | 202.40 / 222.75 | −10.14% / −10.50% |

**Comparison with ClickHouse.** The [nested benchmark](../benchmarks/clickhouse_read_rows/NESTED.md#grouped-writes-and-caller-owned-output)
used one worker on Apple M2 Max, Crystal 1.22.3 release with Boehm
and the pinned ClickHouse 26.12.4.8 source at `4eee6cbf` (local build
26.12.4.1). All three Compact MRK4 parts have 8,192 rows of
`Array(Tuple(x UInt32, y Nullable(Int32)))`. The ordinary layouts emit
176,096 bytes from 20,476 elements. The dense one emits 679,913 bytes
from 81,917 elements. Both fixture sets match the nine pinned hashes.

The tables pool two forward/reverse pairs of 48 balanced process rounds
with six warmups and 20 timed scans per process, giving 3,840 samples
per layout and plain arm. The before column uses `73bb87c` with
`IO::Memory`. The after column uses the new slice overload. Crystal
reuses the mapping and slabs. C++ prepares a reader on a loaded part.
The write timer includes finalization where required. Reader preparation,
pre-sizing the sink and checking its bytes fall outside the timers.
Each combined sample adds its own read and write times. These are warm
storage and serialization timings without SQL.

| Marks | RowBinary before, µs p50 / p95 | After | CH RowBinary | Change from before | Change from CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 134.17 / 147.00 | 102.67 / 112.29 | 213.33 / 224.46 | −23.48% / −23.61% | −51.87% / −49.97% |
| 64 | 133.79 / 147.33 | 103.67 / 114.13 | 228.29 / 238.63 | −22.52% / −22.54% | −54.59% / −52.17% |
| 64 dense | 490.42 / 534.33 | 202.38 / 222.63 | 758.79 / 782.63 | −58.73% / −58.34% | −73.33% / −71.55% |

| Marks | Read before, µs p50 / p95 | After | CH readRows | Change from before | Change from CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 73.33 / 84.83 | 73.17 / 83.87 | 117.21 / 123.88 | −0.23% / −1.13% | −37.58% / −32.29% |
| 64 | 101.67 / 116.17 | 101.25 / 114.71 | 232.50 / 244.58 | −0.41% / −1.26% | −56.45% / −53.10% |
| 64 dense | 197.42 / 219.25 | 195.46 / 216.00 | 353.04 / 365.88 | −0.99% / −1.48% | −44.64% / −40.96% |

| Marks | Read + RowBinary before, µs p50 / p95 | After | CH read + RowBinary | Change from before | Change from CH |
| --- | ---: | ---: | ---: | ---: | ---: |
| 4 | 209.58 / 223.75 | 177.33 / 190.33 | 331.08 / 345.71 | −15.39% / −14.94% | −46.44% / −44.94% |
| 64 | 237.42 / 257.17 | 206.04 / 223.46 | 461.33 / 481.58 | −13.22% / −13.11% | −55.34% / −53.60% |
| 64 dense | 690.96 / 740.21 | 399.54 / 429.50 | 1112.62 / 1142.88 | −42.18% / −41.98% | −64.09% / −62.42% |

**Checks and interpretation.** Each layout won 192 of 192 paired
process medians for write and for read plus write against both the
baseline and C++. For dense write p95, the two pairs gave 95% bootstrap
intervals of −58.98% to −58.09% and −58.73% to −57.48% versus the
baseline, resampling whole process rounds within each order. Read-only
p50 moved by at most 1%. The write interval had 0 Boehm bytes at p50
and p95 with a maximum observed delta of 48 bytes. The overall allocation
counter includes the destination.

Every result matched the complete RowBinary oracle. All timed builds
rejected a damaged last-frame checksum and an altered oracle. Profiles
recorded a checksum and LZ4 decode per selected frame. Additional tests
covered exact and short buffers, unaligned slices, large strings, numeric
roots, cleared writer state after errors, and reentry. Recheck the
capacity bound and byte equality whenever the admitted field widths,
null handling, cursor lifetime or sink semantics change. These timings
apply to this nested schema, warm fixtures and machine.

## Target contract and composition laws

1. Keep `WidePartTable.open_selected_typed` genuinely Wide. Introduce
   `TypedPartTable` as the format-neutral selected-column facade and
   `CompactPartTable` as the Compact backend. Route the offline catalog's
   ordinary `.values`, typed scans and MV source input through the facade.
   Preserve resolved candidate order, global part indices and source-row
   offsets, bounded callback batches, full/window/candidate-mark semantics
   and existing public value/accessor representations. A primitive Compact
   column must not silently become a collection of `BinaryValue` objects.
2. Preflight metadata, selected declarations, compatible schemas, complete
   row grids and the complete requested mark schedule for every candidate
   before the first callback. Mixed Wide/Compact candidates must not admit
   an unsupported later part after emitting earlier rows. Metadata preflight
   is not authentication of every untouched payload frame.
3. Use a shared recursive lifecycle normalizer, not fixture-name dispatch
   or a new serde implementation for every wrapper. For each column and
   granule, fresh state runs all prefixes, then recursive bodies, then
   suffixes. Tuple phases traverse all children in declared order. Array
   derives Q from its P position-independent element counts; Nullable has
   P null bytes and P nested values including null rows; Variant derives
   Q_i from P discriminators. Retain zero-occurrence child events and empty
   intervals. A whole-column mrk3 tape needs grammar-derived boundaries;
   mrk4 binds the exact physical callback roster, not sorted logical roles.
4. Normalize admitted physical events into existing `BinaryBulkStreams`
   and reuse `BinaryBulkTypePlan`, `BinaryBulkPhysicalPlan` and the existing
   decoder/leaf codecs. Root fixed-width scalars and recursive static
   String/FixedString/Array/Nullable/Tuple/Map BASIC/Nested/LowCardinality/
   Variant shapes are descriptor-driven through the existing canonical
   static declaration and codec gates, not an allowlist of the seven native
   fixture columns. This does not widen the codec's existing type ceiling.
   Qualify only the layouts actually exercised by the sealed checks below.
5. Select String v0 single-stream or v1 with-size-stream from bounded,
   validated serialization metadata. v1 has P UInt64 sizes and concatenated
   bytes; v0 has VarUInt length and bytes per value. Nested propagation must
   be explicit or follow a proven legacy default. Reject unknown versions,
   sparse/custom/bucketed profiles and malformed metadata rather than
   guessing a layout from payload plausibility. The existing selected-Wide
   metadata proof is not a general Compact version validator.
   `serialization.json.columns` is an optional per-column record roster,
   not a complete schema roster: the source omits always-default records.
   Validate present names/counts/shapes without requiring schema equality.
   Default Tuple records always carry subcolumns; `exact_num_defaults` is
   optional and absent means false, including recursively nested records.
6. Variant prefixes declare BASIC=0 or COMPACT=1 independently of its
   discriminator body. Normalize BASIC P bytes and COMPACT's
   VarUInt(P)/PLAIN-or-repeated-ID envelope to P local discriminator bytes;
   validate counts, mode, IDs and arm order. Visit each arm even at Q_i=0.
   Native qualification must include a repeated-ID granule, an empty arm
   and a null-only granule, not only the W259 mixed-arm PLAIN case.
7. The admitted Compact LC profile has prefix UInt64 version 1, no global
   dictionary, additional keys and dictionary update, empty DictionaryKeys
   body and no suffix dictionary. Validate per-granule occurrence counts,
   widths, inline keys and IDs with the existing LC storage codec. Build
   the normalized dictionary lane as one version header with every mark
   offset at 8; retain each index record. Complete-grid replay/validation
   remains required by the existing decoder even though this profile has
   no prior global-dictionary state. Other LC flags/layouts are guards,
   not newly admitted capability. Do not discard nested LC sites.
8. Add one type-directed `BinaryValueTypedBatchAdapter` for existing scalar,
   String, Nullable, Array, Tuple, Map, LC and Variant batch carriers; reuse
   that conversion recursively. Existing generic-static columns retain
   their established `BinaryValue` representation. Do not weaken a batch
   accessor's exact type checks to hide missing conversion.
9. Add a format-neutral bulk-reader seam for the generic-static `.values`
   materializer's two-pass preflight/read operation. Preserve ownership,
   logical read/materialization budgets, row/type/grid validation and
   retained reader/workspace accounting for both backends. New copies,
   expanded discriminators and synthesized lanes need budget preflight;
   a reused consumptive budget cannot reset after a failed operation.
   Dispatch itself uses the bounded regular-file metadata reader; it cannot
   invoke an earlier unbudgeted `checksums.txt` read. Compact selected logical
   payload bytes are the checked sum of selected per-mark slot intervals,
   not terminal-minus-first spans that include interleaved other columns.
   Before admitting Compact generic-static `.values`, attach the materializer's
   workspace preflight to known normalizer allocations and retain the measured
   peak through descendant admission. Physical bytes alone do not bound a
   repeated COMPACT discriminator's expanded tags, especially below Array/Map
   where Q can greatly exceed P. Charge the actual derived occurrence count,
   normalized lane builder/build/stream copies and retained offset containers;
   reject before the allocation that would exceed the logical workspace bound.
   Preflight descriptor-derived role/name-plan and callback-cursor setup with
   a nonallocating census before constructing those owners, and retain that
   allowance in subsequent observations. Account array capacity and possible
   reallocation overlap, not only the populated byte/offset counts. The census
   must not render type names, allocate child rosters or charge the borrowed
   codec budget a second time.
   Keep the existing two-argument bulk read and Wide behavior unchanged.
   Before typed mark materialization, preflight the sum of every selected
   reader's known retained workspace, including unvisited readers that are
   already live. Charge that baseline once, then add per-column transient
   peaks and decoded owners without charging each retained baseline again.
   An aggregate baseline that cannot fit must reject before the first payload
   read, not only before the first user callback.
   Census retained metadata at its stored owners without calling detached
   getters. Include the lookup Hash, each per-column Array and its reference
   slots, the flat roster references, copied input names/paths and normalizer
   column String. Count logical cardinalities; conservatively repeated alias
   or shared-budget charges are allowed. This baseline model excludes reader
   construction, the shared parsed descriptor graph, the whole multi-part
   facade, caller copies and allocator capacity. It is not an all-heap cap.
   Add a nonallocating `CompactPartPhysicalWindow#mark_count` accessor so the
   normalizer can preflight its detached granule copy without cloning the
   complete window merely to count it. This does not expose mutable owners.
10. Keep existing Wide flattened-Nested and projection ownership routes
    intact. Explicitly reject Compact where those existing owners cannot
    yet bind its layout. Context-owned Dynamic/JSON, aggregate states,
    SimpleAggregateFunction, QBit and custom Geo keep their existing owners
    and are not smuggled through the static Compact gate. Their Compact
    bindings and projection/MV composition remain later frontiers.
    Preserve the existing table/catalog refusal for bare `Nothing`: its
    presence in the binary grammar is not stored-column admission. The shared
    generic-static consumer predicate must reject that root before empty-part
    materialization; do not remove `Nothing` from recursive descriptor/codecs.
    This is not a universal storable-type validator. The lower-level Wide
    `BinaryBulkColumnReader` and its format-neutral bulk wrapper retain their
    existing codec grammar, including root `Nothing`; Compact requires an
    established typed carrier. Recursive `Nothing` predicate forms remain
    locally admitted but are not native stored-profile qualifications.

Inherited assumptions: quiescent offline parts and trusted caller-selected
directory ancestry. Outputs own their bytes/values; no mmap slice escapes.
Logical budgets bound measured work/retained structures, not total RSS or
arbitrary caller copies. Payload authentication covers touched compressed
frames only. Compressed marks, nonadaptive/nonterminal grids, Compact writing,
native MV SQL execution and speed parity are not newly admitted.

## Source anchors and strongest falsifier

The comparison source creates fresh Compact state per column/granule and
calls prefix/body/suffix in `MergeTreeDataPartWriterCompact.cpp:174-228`.
`SerializationTuple.cpp:794-862` separates child phases;
`SerializationArray.cpp:329-395` preserves zero-child callbacks;
`SerializationNullable.cpp:114-137` keeps null and nested counts aligned;
`SerializationMap.cpp:756-784,1335-1365` distinguishes BASIC from bucketed;
`SerializationString.cpp:506-521,928-1002` defines the two String profiles;
`SerializationLowCardinality.cpp:72-171,271-314,534-626` defines prefix,
flags and additional-key records; and
`SerializationVariant.cpp:199-246,301-357,417-523` plus
`SerializationVariant.h:54-70,178-182` define both discriminator envelopes.

Highest-risk assumption: recursive value grammar alone describes physical
boundaries. Its cheapest counterexamples are a Tuple with two prefix-owning
children, an empty Array of LC/Variant, a repeated COMPACT discriminator and
a non-admitted LC global flag. mrk3 and mrk4 must agree with independent
native literal values for those cases. Metadata, profile and requested-schedule
mismatches must reject before callbacks; malformed later payloads may reject
after earlier valid marks have been emitted. Observed monotone physical windows are not a
universal serializer-interface guarantee.

## Small implementation plan and ownership

Risk: CAUTION (persistent formats, recursive lifecycle and public read routing).
Rollback: revert only the resulting qualified local atomic feature commit.
No push, history rewrite, unrelated staging or guard weakening is authorized.

1. Core Luna owns new single-class files for Compact serialization profile,
   lifecycle/event normalization, lane builder, granule cursor, bulk reader
   and Compact table, plus require registration and the narrow physical
   context metadata getters. Facade/source Luna owns `TypedPartTable`, its
   entry owner, the format-neutral bulk seam and the narrow integrations:
   `src/crystal_click/offline_table.cr`,
   `src/crystal_click/offline_table/static_bulk_values_materializer.cr`,
   `src/crystal_click/offline_part_transform_input.cr`.
   Preserve existing Wide-only owners. Report exact new paths before
   test imports are sealed; do not perform unrelated facade decomposition.
2. Test Luna owns `spec/compact_typed_w260_spec.cr`,
   `spec/compact_typed_w260_adversary_spec.cr`, reusable W260 support,
   `scripts/check_compact_typed_w260.cr` and
   `scripts/probe_compact_typed_w260.rb`. It may reuse W259 raw fixture and
   stock probe support without modifying the sealed W259 scripts/specs.
   Root owns this SDD, status/landmarks and closure evidence. The source-grammar
   Luna now exclusively owns `src/crystal_click/binary_value_typed_batch_adapter.cr`
   and additive carrier installers in
   `src/crystal_click/wide_part_table/wide_part_table_batch.cr`.
   Its shared seam is `BinaryValueTypedBatchAdapter.install(batch, column,
   type, values, expected_rows)`. Coordinate rebasing must return the mutated
   batch struct to its caller; carrier hashes alone do not establish scalar
   field mutation. Agents are not alone and must preserve each other's edits.
3. Root serially executes all builds/tests/native processes under
   `COGNI_RUN_SAFE_MIN_FREE_PCT=50`, `CRYSTAL_WORKERS=1`, a 12-GiB
   process-tree guard and bounded timeouts. No unguarded substitute is valid.

## Definition of Done and qualification boundary

Before qualification, seal the exact affected spec roster and native matrix
here. Minimum checks:

- DEBUG and RELEASE focused/adversary specs: lifecycle phase order,
  P/Q/Q_i, zero children, malformed/trailing envelopes, LC flags/IDs,
  metadata/roster mismatches, reused/exhausted budgets, detached ownership,
  public scalar/container carrier preservation, mixed candidate preflight,
  full/first/middle/last/EOF/windows and complete candidate-mark schedules.
  A tiny physical Array/Variant tape with Q much larger than P must exercise
  the Compact normalization workspace hook: an adequate bound passes exact
  values, and an insufficient bound rejects before expanded tags/lane copies
  are allocated. This is a logical-workspace check, not a process-RSS claim.
- Existing affected Wide, catalog, static-materialization, PK and MV-source
  regressions; no full-suite claim without a full-suite run.
- Fresh stock CHECK, exact schema and independent literal full/window values
  for native Wide control plus Compact mrk3/mrk4, String v0/v1 and Variant
  BASIC/COMPACT, including repeated/null/empty-child cases and a separately
  composed schema. Catalog `.values` and UInt64-PK granule filtering must
  traverse the public format-neutral route, not only a direct codec helper.
- Guarded commands: `crystal spec SPEC_PATHS --single-module --threads 1
  --link-flags=-fuse-ld=ld --error-trace --verbose` (also `--release`);
  `crystal build scripts/check_compact_typed_w260.cr` with the same build
  flags and separate DEBUG/RELEASE executables; then
  `ruby scripts/probe_compact_typed_w260.rb --helper EXECUTABLE --root
  EMPTY_CAPTURE_ROOT --clickhouse PINNED_EXECUTABLE`. Expected: all executed
  assertions pass, zero pending/errors/failures, exit 0, matching independent
  native literals and complete process/capture provenance.
- Root inspection and hostile self-review after implementation; fix findings
  or narrow the claim before the local feature commit. Same-lineage agent
  agreement is not independent proof. Performance remains deferred.

Evidence becomes stale after changes to production/support/qualification
code, tool or runtime provenance, admitted metadata/profile laws or the sealed
commands. Refresh the affected checks; fail closed on unknown physical layouts.

## Sealed native matrix and public seam

The public factories are
`TypedPartTable.open_selected_typed(parts : Array(String), columns : Array(String))`
and `CompactPartTable.open_selected_typed(parts, columns)`. Both expose the
existing selected-reader metadata and scan signatures and yield
`WidePartTableBatch`. The generic materializer uses
`TypedBinaryBulkColumnReader.open(path, column, type)` with matching row/grid/
declaration/read contracts and backend-specific retained-workspace accounting.
The current public Wide constructor of `OfflinePartTransformInput` remains
valid; the new typed facade is an additive accepted source.

Production files are `compact_serialization_profile.cr`,
`compact_binary_bulk_normalizer.cr`, `compact_binary_bulk_lane_builder.cr`,
`compact_binary_bulk_granule_cursor.cr`, `compact_binary_bulk_column_reader.cr`,
`compact_part_table.cr`, `typed_part_reader_entry.cr`, `typed_part_table.cr` and
`typed_binary_bulk_column_reader.cr`, all under `src/crystal_click/`.
The narrow existing physical-window change is
`src/crystal_click/compact_part_physical_window.cr` (nonallocating count only).
The Compact bulk reader's public open arguments match the existing codec/
transport limits and optional borrowed budgets, not only default budgets.

The fresh native matrix has 11 parts: one Wide control, eight Compact schema-A
cells (`a_mrk3_s0_vbasic`, `a_mrk3_s0_vcompact`, `a_mrk3_s1_vbasic`,
`a_mrk3_s1_vcompact` and the four corresponding mrk4 cells), and two schema-B
cells (`b_mrk3`, `b_mrk4`, String v1 and Variant COMPACT). Each has eight parent
rows and four two-row real marks, plus EOF. Helper CLI:
`roundtrip WIDE_PART MANIFEST.json`; manifest format is
`compact_typed_w260_manifest_v1` with ten Compact label/path entries.
It also requires `catalog_root` and `mv_source` with label
`a_mrk3_s0_vbasic` and an isolated `target_path`. The helper must traverse the
actual offline `w260_mv` source owner using one-row batches, verify exact
`pk`/`s` values and mark/global offsets, execute a caller-defined Crystal
transform, then read the resulting detached Wide output part with literal
`id`/`value` values. This is a Compact-source composition check, not native
MV SQL execution or Compact writer qualification. The runner supplies local
MV/target metadata; no production server state is changed.

Schema A (nine columns): `pk UInt64`, `s String`, `n Nullable(UInt64)`,
`arr Array(Nullable(UInt64))`,
`pair Tuple(left String,right String,code UInt64)`,
`seq Array(Tuple(label String,value Nullable(UInt64)))`,
`lookup Map(String,Array(Nullable(UInt64)))`, `lc LowCardinality(String)`,
`v Variant(String,UInt64)`. Literal keys are 7101..7108. The fixture separately
declares expected root strings, null scalars, three-field tuples, variable/
empty arrays, map entries, duplicate/empty LC keys and Variant rows. It includes
repeated-string and repeated-UInt64 discriminator granules, a null-only granule
and a mixed-arm granule, with empty child marks both first and in the middle.

Schema B (three columns): `pk UInt64`, `label String`,
`pair Tuple(l Array(LowCardinality(UInt64)),v Array(Variant(String,UInt64)))`.
Keys are 8101..8108; tuple children have Q=0 on real marks 0 and 2 and different
positive occurrence counts later. This tests prefix-owning siblings in a
single column, not just separate LC and Variant columns. Invalid LC-inside-
Variant declarations are not substituted for this valid composition.

All cells explicitly request plain adaptive marks, uncompressed primary
index, LZ4, with-types serialization metadata, propagated nested versions and
Map BASIC. The runner independently checks actual files, stock CHECK, exact
schema, full/middle literal values and helper values; requested settings alone
do not establish the resulting format. Unknown runtime settings or SQL/schema
construction errors are instrumentation failures, not format falsifiers.
The stock Wide control retains all nine schema-A columns in native schema and
literal checks. Its Crystal typed control selects the existing seven-column
contract (`pk`, `s`, `n`, `arr`, `pair`, `lc`, `v`): the inherited multi-column
Wide `Array(Tuple)` and Map owner restrictions are not widened by W260. Every
Compact schema-A cell still selects and checks all nine columns; schema B
still selects and checks all three. The initially overbroad Wide helper
selection rejected at its existing guard, rather than establishing a Compact
format failure. Full/window/candidate callback coordinates and direct source
names, exact single runtime-pin markers and unchanged copied source-part
inventories are required alongside value correctness.
Root must inspect the final SQL/constants and seal the exact affected spec
paths before executing qualification. Counts or roster-only green signals
cannot stand in for value correctness.

## Sealed affected spec roster

The following 84 paths form the final affected regression/falsifier roster,
fixed before root-Nothing-guard qualification. Run it in DEBUG and RELEASE, with zero
failures, errors or pending examples. This is not a full repository suite.
The extra context-owned consumer paths check that the format-neutral
materializer seam does not change the existing Wide ownership routes.
The unchanged 12-GiB process-tree guard stopped the combined 67-file DEBUG
compilation before any examples ran; that attempt is inconclusive. Execute
the complete ordered roster below in serial cohorts of at most three files,
with one compiler worker and the same guard in both modes. Cohort union must
equal the sealed roster without omissions or duplicates.

### Diagnostic lineage before the final guard seal

The chronology below records earlier input states. Required/pending statements
are stage-local; final guard-source qualification supersedes their green
signals. Earlier failures and instrumentation corrections remain diagnostics.

The first final native helper exposed a public carrier seam failure:
`Array(Nullable(UInt64))` filled only the dedicated batch map, while offline
`.values` uses the generic nullable-numeric accessor. Root reproduced that
exact exception in a test-only two-row witness before the repair. The same
retained slice now fills both established maps, matching the Wide route;
exact nominal/row-count guards and the generic BinaryValue rejection remain.
The focused RED had 17 examples with one error; focused GREEN had 17 examples
with zero failures/errors/pending. A filtered zero-example invocation is
instrumentation-only. Fresh full native and affected-roster qualification
are still required; focused GREEN is not a substitute.

The next fresh native attempt passed the repaired carrier and rejected a
stale PK oracle. `scan_uint64_pk_candidates` returns conservative whole
granules, not exact matching rows. The existing predecessor rule selects
marks `[0, 1, 2]` for bounds `[7103, 7106]` (schema B: `[8103, 8106]`),
with callback sizes `[2, 2, 2]` and the first six fixture keys. The helper
and runner now assert that schedule separately from the caller-side exact
predicate, which retains four keys. Root independently read the 40-byte
`primary.idx` as `[7101, 7103, 7105, 7107, 7108]` and inspected the existing
pruning law. No production pruner was changed; the failed attempt is not
native qualification. Fresh DEBUG/RELEASE qualification remains required.

The following fresh attempt passed `.values` and the repaired PK oracle,
then rejected the helper's MV target metadata: two rows per output mark
were requested against an undeclared, default 8192-row target granularity.
This is a target-binding guard, not evidence of a Compact source failure.
The harness must declare matching admitted target settings and preserve
its exact source/output witnesses before native qualification can pass.

A subsequent hostile review found an unclosed typed-scan workspace seam:
`CompactPartTable#materialize_mark` called the two-argument reader overload,
which discards the Compact transient-workspace observer. Retained BinaryValue
checks alone do not enforce the shared mark allowance during physical-window
copying and lane normalization. Root independently confirmed the call path
against the observer-aware static `.values` materializer. Root observed a
deterministic typed-scan RED: 18 focused examples, one failure, zero errors
or pending; the expected `CorruptPartError` was not raised. A spec-only
injected conservative byte estimate on a tiny valid physical fixture
discriminates observer propagation without a large allocation. The narrow
repair passes the three-argument observer, checks retained workspace plus
each observed extra against the shared allowance, and retains the monotone
extra peak through decoded-owner and remaining-column accounting. The sum
of per-column peaks is deliberately conservative, not minimal RSS. The same
focused command now passes all 18 examples with zero failures, errors or
pending. Neither run qualifies all decoder allocations or process RSS.
Fresh native DEBUG/RELEASE and the complete 83-file roster remain required.
Partial cohort passes at the earlier source state do not qualify the repair.

The next helper run reached MV output construction, where the existing writer
correctly rejected one eight-row String granule against the two-row target.
The harness now supplies four two-row granules and asserts the exact readback
grid. No production writer rule changed. A subsequent complete helper report
exposed a Ruby field-roster assertion whose expected list was not sorted;
the exact five-field roster is now canonicalized, with all value and coordinate
assertions retained. Root replay accepts the captured positive report and
rejects both a missing field and an extra field. These diagnostic captures and
replays do not replace fresh native qualification.

Root also found instrumentation-only failures in the temporary raw-capture
auditor: exact helper argv retained a native trailing path separator that the
canonical summary path omits, an unbound helper-record local interrupted its
pin check, and a native-literal negative control failed to discriminate its
intended mutation. These attempts are not successful audit evidence. Original
captures and production sources remain unchanged during auditor repair.
The first stored whole-roster hash display was truncated; root recorded a
complete 103-path hash roster before repeating the early qualification checks.
Only complete identities and observed successful reruns may support closure.

The repaired raw auditor accepts both earlier native captures and rejects all
28 in-memory negative controls per cell (56 total), without changing captures.
The native literal control changes only the pinned String field and preserves
field count, line count and the original terminator; its no-op and duplicate-
terminator instrumentation defects are not counted as successful controls.
This audit reuses the runner's exact oracle; it is not a second native decoder.

Final public-seam hostile review reported a VULNERABLE boundary:
the typed materializer charges retained reader workspace only as it visits
each column, although all selected reader contexts are already resident. Root
observed the behavioral RED on a tiny valid two-column part: each spec-injected
retained estimate is individually below the allowance, but their sum exceeds
it. The old implementation refuses before callbacks after invoking the first
reader once; the test requires refusal before any reader invocation. The
focused run has 14 examples, one failure, zero errors/pending and exit 1.
This synthetic logical estimate does not allocate a large payload or establish
an RSS bound. The narrow repair charges the resident baseline once before
result allocation or decoding, then retains transient peaks and decoded-owner
charges. A below-limit positive injects 24 MiB into each reader and verifies
one exact row, one callback and two reads; recharging the baseline would reject
it. Root's focused two-file GREEN passes all 20 examples with zero failures,
errors/pending and exit 0; the affected Crystal format check also passes.
The complete input seal, both native cells and all 83 affected spec paths
must still be refreshed. Earlier successful source-state checks do not
qualify this repair.

A subsequent retained-metadata census review found two distinct limitations:
the reader estimate calls detached `columns`/`roster` getters before budget
preflight, and it omits the persistent per-column Hash/Array lookup index and
the physical input's copied path/name Strings. These are known structural
owners, not allocator-capacity or RSS measurements. A spec-only clone-counter
falsifier produced a runtime RED before any census repair: 16 examples, one
failure, zero errors/pending, exit 1; the columns getter was called twice after
the open-time snapshots were excluded. The direct-owner repair removes those
census snapshots and includes the known index/ref/String owners. Two isolated
index cardinality checks cover mrk3 one/sixteen columns and mrk4 two/one slots.
Root's focused two-file GREEN has 23 examples, zero failures/errors/pending,
exit 0; all 24 affected Crystal paths pass formatting. A complete 106-path
source seal now covers the final census inputs; fresh whole-roster and native
qualification is still pending. The resident-baseline arithmetic remains
separately qualified by its focused checks; an all-retained-object-graph
claim is not admitted. The logical model does not bound reader construction,
the shared parsed type-descriptor graph, the whole multi-part facade, caller
snapshots or allocator capacity.

At the final census seal, the first nine DEBUG cohorts pass 251 examples.
The next six-file compile is killed by the unchanged 12 GiB process-tree
guard before any examples run; this is an inconclusive resource diagnostic,
not a decoder-test failure. Root reduces all remaining DEBUG/RELEASE groups
to at most three files without raising the guard or changing the sealed
83-path roster. The earlier same-seal passing cohorts remain valid; final
qualification must account for each path exactly once in each mode.

The next context-owned consumer cohort exposes a preexisting selected-column
guard failure, not a W260 factory regression: `Nothing` on an empty table
returns an empty `.values` result instead of the W220 `UnsupportedFormatError`.
The final-census cohort has 24 examples, one failure, zero errors/pending,
exit 1. Root's isolated exact-HEAD archive control reproduces the same assertion
with 10 examples, one failure, zero errors/pending, exit 1. The preceding
noncanonical `Array( Dynamic )` refusal passes; root's initial whitespace
hypothesis is refuted by numbered source and the control. No assertion is
weakened. The general static fallback admits the bare root before any reader
is opened. Pinned `DataTypeNothing.h` inherits `IDataTypeDummy`; the latter's
`cannotBeStoredInTables()` returns true. A narrow root-tag consumer guard is
the prerequisite repair; recursive grammar and internal serde stay unchanged.
Its risk is CAUTION (shared consumer admission), rollback is the exact feature
commit, and the DoD includes the unchanged W220 refusal, an explicit shared-gate
control, and fresh affected DEBUG/RELEASE/native checks at the new source seal.
Earlier census-seal passes remain diagnostic, not qualification of this repair.

The first focused guard check passes all ten unchanged W220 examples but
fails the new adversary's contradictory Dynamic-parser assertion: 16 examples,
one failure, zero errors/pending, exit 1. Exact legacy `Dynamic` intentionally
returns nil from that specialized parser while its established typed route
is admitted. Only the new assertion is corrected. The focused rerun passes
16 examples, zero failures/errors/pending, exit 0. Source hostile review finds
the lower-level Wide bulk factory still accepts the broader codec grammar;
the contract above is explicitly scoped to table/catalog admission, not every
public codec factory or a recursive native-storable-type validator.

The final source seal includes 21 production paths, three fixture/helper/runner
paths and 84 specs (108 identities). The new root-Nothing prerequisite adds
`wide_part.cr` plus the existing `static_nested_handoff_w248_spec.cr`, which
directly exercises its generic admission predicate. Re-run all 84 paths once
in each mode as serial cohorts of at most three files, with the unchanged guard;
no earlier-state cohort is promoted to this final qualification.

## Final guard-source qualification

At the 2026-10-11 05:35:27 UTC seal, all 108 production/support/spec identities
remain unchanged. The exact 84-path command roster completes in both modes:
28 DEBUG and 46 RELEASE serial cohorts, 392 executed examples per mode,
zero failures/errors/pending. Two fixture-gated paths are compile-only as
explained below, not fresh native Count/SAF consumer qualification.

Both fresh final helpers build. Fresh DEBUG and RELEASE stock cells each pass
the exact 11-part native matrix, public values/coordinates, catalog values,
UInt64-PK candidates and caller-run Compact-source/Wide-target composition.
Root's raw-capture audit passes two positives and 56 negatives, leaves both
original captures unchanged, and confirms equal native bytes and helper
semantics between modes. Each cell has 174 native files / 60,888 bytes and
105 copied source files / 50,868 bytes. The auditor reuses the pinned runner's
oracle; it is not an independent native serializer.

The rebuilt root normalizer probe also passes both earlier pinned native
mark modes and authored String-v0, ordered-Tuple and explicit-zero-child
controls, plus reordered/omitted/trailing-tape refusals and the consumptive
borrowed-budget check. All 25 affected Crystal paths pass formatting.
This is not an all-layout, all-heap, full-suite, Compact-write, native-MV-SQL
or speed-parity claim. Final refresh confirms all 108 input hashes plus nine
tool/runtime/helper/summary identities and the pinned comparison revision.
The repeated actual-capture audit passes unchanged originals and all controls.
The intended diff contains only W260 paths. See the
[curated root evidence](../.landmark/evidence/compact-typed-reader-w260.json);
JSON syntax/field validation is not itself behavioral proof.

The original final RELEASE cohort 20 (`wide_part_table_w77`, `w78`, `w79`)
hit the unchanged process-tree guard before examples: 12,586,336 KB above
12,288 MiB after approximately 219 seconds, exit 1. This is inconclusive,
not a decoder failure or green coverage. At 2026-10-11 06:51:50 UTC the
command roster was revised without source/profile/guard changes: the first
19 RELEASE cohorts (57 paths, 258 examples) remain qualified at the same
108-input seal; the remaining 27 paths run as singletons. Final coverage
contains each of the exact 84 paths once per mode: 28 DEBUG and 46 RELEASE
cohorts, with zero failures, errors or pending examples. The killed command
is retained as a diagnostic and excluded from green coverage.

The singleton tail exposed an evidence boundary hidden by bundled counts:
`aggregate_count_offline_w177_spec.cr` exits 0 with zero examples unless
`W177_STOCK_ROOT` is configured. A source scan of the exact 84-path roster
finds one other fixture gate, `W221_PART_ROOT` in the native SimpleAggregate
consumer spec. These commands do not configure either fixture. Zero-example
invocations are compile-only, not behavioral consumer qualification; the
packet must identify them separately rather than infer execution from an
aggregate green count. Other synthetic/local Count and SAF regressions remain
distinct evidence. W260 does not claim fresh native Count/SAF consumer checks.

- `spec/binary_bulk_discriminator_framing_w189_spec.cr`
- `spec/binary_bulk_physical_prefix_w151_spec.cr`
- `spec/binary_bulk_w122_spec.cr`
- `spec/binary_low_cardinality_storage_w142_spec.cr`
- `spec/compact_physical_context_w259_adversary_spec.cr`
- `spec/compact_physical_context_w259_spec.cr`
- `spec/offline_catalog_projection_w87_spec.cr`
- `spec/offline_catalog_spec.cr`
- `spec/offline_catalog_w27_spec.cr`
- `spec/offline_catalog_w28_spec.cr`
- `spec/offline_catalog_w29_spec.cr`
- `spec/offline_catalog_w53_spec.cr`
- `spec/offline_catalog_w54_spec.cr`
- `spec/offline_catalog_w60_spec.cr`
- `spec/offline_catalog_w63_spec.cr`
- `spec/offline_catalog_w68_spec.cr`
- `spec/offline_catalog_w69_spec.cr`
- `spec/offline_catalog_w70_spec.cr`
- `spec/offline_catalog_w71_spec.cr`
- `spec/offline_catalog_w73_spec.cr`
- `spec/offline_catalog_w76_spec.cr`
- `spec/offline_catalog_w77_spec.cr`
- `spec/offline_catalog_w78_spec.cr`
- `spec/offline_catalog_w79_spec.cr`
- `spec/offline_catalog_w80_spec.cr`
- `spec/offline_catalog_w81_spec.cr`
- `spec/offline_catalog_w82_spec.cr`
- `spec/offline_catalog_w83_spec.cr`
- `spec/offline_catalog_w84_spec.cr`
- `spec/offline_catalog_w85_spec.cr`
- `spec/offline_catalog_w86_spec.cr`
- `spec/offline_catalog_w95_tuple_values_spec.cr`
- `spec/offline_materialized_view_transform_w257_spec.cr`
- `spec/offline_materialized_view_w228_spec.cr`
- `spec/offline_mv_materialization_w88_spec.cr`
- `spec/recursive_storage_array_w187_spec.cr`
- `spec/recursive_storage_column_w186_spec.cr`
- `spec/recursive_storage_compact_w188_spec.cr`
- `spec/recursive_storage_reader_budget_w186_spec.cr`
- `spec/recursive_storage_table_w186_spec.cr`
- `spec/recursive_storage_values_budget_w186_spec.cr`
- `spec/static_binary_bulk_table_w247_spec.cr`
- `spec/wide_part_table_low_cardinality_cache_spec.cr`
- `spec/wide_part_table_projection_w87_spec.cr`
- `spec/wide_part_table_w53_spec.cr`
- `spec/wide_part_table_w54_spec.cr`
- `spec/wide_part_table_w59_spec.cr`
- `spec/wide_part_table_w61_spec.cr`
- `spec/wide_part_table_w62_spec.cr`
- `spec/wide_part_table_w63_spec.cr`
- `spec/wide_part_table_w64_spec.cr`
- `spec/wide_part_table_w68_spec.cr`
- `spec/wide_part_table_w69_spec.cr`
- `spec/wide_part_table_w70_spec.cr`
- `spec/wide_part_table_w71_spec.cr`
- `spec/wide_part_table_w73_spec.cr`
- `spec/wide_part_table_w76_spec.cr`
- `spec/wide_part_table_w77_spec.cr`
- `spec/wide_part_table_w78_spec.cr`
- `spec/wide_part_table_w79_spec.cr`
- `spec/wide_part_table_w80_spec.cr`
- `spec/wide_part_table_w81_spec.cr`
- `spec/wide_part_table_w82_spec.cr`
- `spec/wide_part_table_w83_spec.cr`
- `spec/wide_part_table_w84_spec.cr`
- `spec/wide_part_table_w85_spec.cr`
- `spec/wide_part_table_w95_tuple_spec.cr`
- `spec/static_nested_handoff_w248_spec.cr`
- `spec/dynamic_recursive_handoff_w249_spec.cr`
- `spec/dynamic_owned_values_w220_spec.cr`
- `spec/recursive_qbit_static_parts_w231_spec.cr`
- `spec/recursive_qbit_parts_w230_spec.cr`
- `spec/aggregate_count_offline_w177_spec.cr`
- `spec/aggregate_recursive_w224_consumers_spec.cr`
- `spec/aggregate_variant_w225_consumers_spec.cr`
- `spec/aggregate_variant_w225_adversary_spec.cr`
- `spec/aggregate_sum_w223_consumers_spec.cr`
- `spec/aggregate_avg_w227_consumers_spec.cr`
- `spec/simple_aggregate_bulk_consumers_w221_native_spec.cr`
- `spec/simple_aggregate_recursive_w222_part_spec.cr`
- `spec/geometry_recursive_w239_consumers_spec.cr`
- `spec/object_offline_table_w130_spec.cr`
- `spec/compact_typed_w260_spec.cr`
- `spec/compact_typed_w260_adversary_spec.cr`
