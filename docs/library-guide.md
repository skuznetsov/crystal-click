# Storage and data movement guide

CrystalClick can inspect local ClickHouse files, read selected MergeTree columns,
write standalone parts, and maintain a small Crystal-owned table. Its format and
transfer APIs also move batches between files, tables and servers. Start with
the [README](../README.md) for installation and the [SDK guide](sdk-guide.md)
for network clients, query execution and server writes.

## Choose an API

| Goal | Start here |
| --- | --- |
| Inspect a local Atomic data root | `OfflineCatalog` and `OfflineTable` |
| Read selected columns from known part directories | `TypedPartTable.open_selected_typed` |
| Repeat numeric range reads from an immutable Wide part | [`WidePart.open_reusable_numeric`](mergetree-wide-reuse.md) |
| Read a range of a simple UInt64 primary key | `scan_uint64_pk_candidates` and an exact row filter |
| Create a standalone part | `WidePartWriter` or `CompactPartWriter` |
| Insert, merge and reopen a local table owned by Crystal | `EmbeddedMergeTreeTable` |
| Convert Native and RowBinary streams | `Native::Reader`, `RowBinary::Reader`, or `Transfer` |
| Move batches between storage, files and a server | Storage, file and client source/sink adapters |
| Execute SQL on a server | [Native and HTTP SDK](sdk-guide.md) |

The storage loader is `require "crystal-click"` or
`require "crystal-click/storage"`. The latter also loads storage batch
adapters. For file formats alone, use `require "crystal-click/formats"`.
Load `crystal-click/client` for the server adapters. These loaders can be
combined in one application.

## Inspect an offline catalog

Use an immutable, quiescent copy of a single-disk ClickHouse Atomic data
root containing `metadata/` and `store/`. The catalog reads local metadata
and files. It does not execute SQL, connect to a server, or establish a
server-consistent snapshot.

```crystal
require "crystal-click/storage"

catalog = CrystalClick::OfflineCatalog.open(ARGV[0])
catalog.databases.each do |database|
  puts "Database #{database.name}"
  database.tables.each do |table|
    puts "  #{table.name} (#{table.engine})"
    table.columns.each { |column| puts "    #{column.name} #{column.type}" }
    table.projections.each { |projection| puts "    projection #{projection.name}" }
    if table.kind == :table && table.engine == "MergeTree"
      table.part_candidates.each do |part|
        puts "    #{part.name} partition=#{part.info.partition_id} rows=#{part.row_count}"
      end
    end
  end
end
```

Save this as `catalog.cr` in an application with the shard installed and run
`crystal run catalog.cr -- /path/to/immutable/data-root`. From the checkout,
`crystal run examples/list_atomic_catalog.cr -- /path/to/immutable/data-root`
provides a ready-made inventory.

For targeted lookup, use `catalog["analytics"]["events"]` or
`catalog.database("analytics").table("events")`. Enumeration validates
the entire level, so a malformed sibling can make listing fail. Targeted
lookup can avoid enumerating unrelated table DDL.

### Physical candidates and scan parts

`table.part_candidates` lists physical directories and their `count.txt`
row counts. `table.resolved_scan_parts` selects maximal covering parts for
an exact `MergeTree` table. Ambiguous duplicates, partial overlaps and
unsupported transactional metadata are rejected. Neither list establishes
ClickHouse's server-side Active state. Detached and temporary directories
are excluded from the scan.

The synthetic `catalog["system"]["part_candidates"]["rows"].values`
returns physical candidate row counts across supported tables. Its other
columns are `database`, `table`, `name` and `partition_id`. This is a
bounded offline projection. It does not implement `system.tables` or
`system.columns`.

## Read columns and windows

For a small result, materialize one UInt64 column into an owned array.

```crystal
require "crystal-click/storage"

table = CrystalClick::OfflineCatalog.open(ARGV[0])[ARGV[1]][ARGV[2]]
values = table[ARGV[3]].values(max_rows: 10_000_u64)
values.each { |value| puts value.as(UInt64) }
```

The type is selected at runtime, so elements have the
`OfflineColumnValue` union type. Cast when the schema is known, for example
`value.as(UInt64)`. Run it as `crystal run column.cr -- DATA_ROOT DATABASE TABLE COLUMN`.
Materialization has hard ceilings of 100,000 rows and
64 MiB of returned String payload. A smaller `max_string_bytes:` can tighten
the latter. The limits do not bound all bytes read or decoded.

For larger results, stream typed batches. This program expects two declared
UInt64 columns and prints a physical row window.

```crystal
require "crystal-click/storage"

table = CrystalClick::OfflineCatalog.open(ARGV[0])[ARGV[1]][ARGV[2]]
left, right = ARGV[3], ARGV[4]
start = ARGV[5].to_u64
limit = ARGV[6].to_i
table.scan_typed_window([left, right], start, limit) do |batch|
  a = batch.values_for(left, UInt64)
  b = batch.values_for(right, UInt64)
  a.each_with_index do |value, i|
    puts "#{batch.source_row_offset + i.to_u64}\t#{value}\t#{b[i]}"
  end
end
```

Run the program as `crystal run window.cr -- DATA_ROOT DATABASE TABLE LEFT RIGHT 0 100`.
From the checkout, run `crystal run examples/read_typed_window.cr -- DATA_ROOT DATABASE TABLE LEFT RIGHT 0 100`.
The offset counts rows across the
resolved part order. A window limits rows delivered, and the reader may
decode complete intersecting marks. Physical order is not SQL `ORDER BY`.

Use `table.scan_typed(["pk", "label"]) { |batch| ... }` to read the full
selected columns in bounded callbacks. Use `batch.strings_for("label")`
for a String column and `batch.nullable_values_for("score", UInt64)` for
a Nullable(UInt64) column. `batch.column_names` and
`batch.column_type_for(name)` describe the selection. Batch slices are
borrowed for the callback only. Copy values that must survive the callback.

For supported primitive numeric columns, `scan_typed_parallel(["metric"], workers: 4)`
can decode using multiple workers. The calling fiber receives ordered,
borrowed batches. Support depends on column types, layout and build settings.
Measure the workload before enabling parallel decoding.

### Prune primary-key granules

For a supported ascending, single-column UInt64 key, the primary index can
reduce work. The reader returns whole candidate granules. Apply the exact
predicate to each row, including boundary granules.

```crystal
require "crystal-click/storage"

table = CrystalClick::OfflineCatalog.open(ARGV[0])[ARGV[1]][ARGV[2]]
key, value = ARGV[3], ARGV[4]
lower, upper = ARGV[5].to_u64, ARGV[6].to_u64
raise "unexpected primary key" unless table.primary_key_column == key
table.scan_uint64_pk_candidates([key, value], lower_bound: lower, upper_bound: upper) do |batch|
  keys = batch.values_for(key, UInt64)
  values = batch.values_for(value, UInt64)
  keys.each_with_index do |k, i|
    puts "#{k}\t#{values[i]}" if lower <= k && k <= upper
  end
end
```

This example expects both selected columns to be UInt64. The checkout
example also accepts an open-ended range.

```sh
crystal run examples/scan_uint64_pk_range.cr -- DATA_ROOT DATABASE TABLE pk metric --lower 100 --upper 200
```

At least one inclusive bound is required. Pruning does not guarantee a
speedup. A scan across multiple parts need not be globally sorted. The
selected primary index is checked against its recorded physical hash before
callbacks. Other files do not gain full content verification from this check.

### Projections and materialized views

A declared projection can be read explicitly with
`table.scan_projection_typed("p", ["pk"]) { |batch| ... }`.
`scan_projection_typed_window` counts rows in the child projection.
All selected parents must have a validated child. No query optimizer chooses
a projection or falls back to base rows. The batch keeps the parent identity
and uses the child mark and row coordinates.

Materialized-view metadata exposes the persisted target and SELECT text.
Direct view scans are rejected. The bounded `materialize_view_part` and
`transform_materialized_view_part` operations produce detached output for
qualified profiles, with the latter accepting a Crystal transformation.
They do not install an INSERT trigger or keep a view fresh. See the
[materialized-view transform profile](MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md)
and [projection window profile](PROJECTION_WINDOW_FRONTIER.md) before using
these operations.

## Read standalone parts

Use an explicit list of immutable Wide or Compact part directories when
you already know which parts to read. The facade checks selected schemas
and rejects overlapping identities. It does not resolve a server's
active-part inventory.

```crystal
require "crystal-click/storage"

parts = ARGV.to_a
reader = CrystalClick::TypedPartTable.open_selected_typed(parts, ["pk", "value"])
puts "#{reader.part_count} parts, #{reader.total_row_count} rows"
reader.scan_typed do |batch|
  keys = batch.values_for("pk", UInt64)
  values = batch.strings_for("value")
  keys.each_with_index do |key, i|
    puts "#{batch.part_name}\t#{key}\t#{values[i]}"
  end
end
```

This example expects a UInt64 `pk` and String `value` in every part.
The callback also exposes `mark_index`, `mark_row_offset`,
`part_row_offset` and `source_row_offset`. `scan_typed_window` limits
the delivered physical rows. Check the specific reader profile for the
selected types, serialization, codec and mark layout. Wide and Compact
support different combinations.

## Write a standalone part

Create a fresh destination under an existing trusted parent directory,
outside any ClickHouse server data root. Use a sorted UInt64 key and
equal-length value buffers.

```crystal
require "crystal-click/storage"

keys = [1_u64, 2_u64, 4_u64]
values = ["one", "two", "four"]
path = ARGV[0]
CrystalClick::WidePartWriter.write_uint64_string_pair(
  path, "pk", keys.to_unsafe.to_slice(keys.size),
  "value", values.to_unsafe.to_slice(values.size), rows_per_mark: 2
)
reader = CrystalClick::TypedPartTable.open_selected_typed([path], ["pk", "value"])
reader.scan_typed do |batch|
  ids = batch.values_for("pk", UInt64)
  labels = batch.strings_for("value")
  ids.each_with_index { |id, i| puts "#{id}\t#{labels[i]}" }
end
```

Choose a conventional part name such as
`/tmp/new-parent/all_1_1_0` when the directory will be opened as a table
part. The writer creates metadata, marks, checksums and the primary index,
validates staged output, then publishes exclusively. It never attaches the
part to a server. An existing destination is preserved. Save the program as `write_wide.cr` and run

```sh
root="$(mktemp -d)"
crystal run write_wide.cr -- "$root/all_1_1_0"
```

For multiple columns use `WidePartWriter.write_uint64_columns` with
`WidePartColumn` owners. The Compact equivalent is
`CompactPartWriter.write_uint64_columns` with `CompactPartColumn`.
For example, the following writes a Compact UInt64 value column.

```crystal
require "crystal-click/storage"

keys = [1_u64, 2_u64, 4_u64]
type = CrystalClick::BinaryRecursiveDataTypeNameReader.parse_canonical("UInt64").not_nil!
values = [10_u64, 20_u64, 40_u64].map { |n| CrystalClick::BinaryValue.uint64(n) }
granules = [] of Array(CrystalClick::BinaryValue)
values.each_slice(2) { |rows| granules << rows.to_a }
column = CrystalClick::CompactPartColumn.binary_bulk("metric", type, granules)
CrystalClick::CompactPartWriter.write_uint64_columns(
  ARGV[0], "pk", keys.to_unsafe.to_slice(keys.size), [column],
  rows_per_mark: 2
)
reader = CrystalClick::TypedPartTable.open_selected_typed([ARGV[0]], ["pk", "metric"])
reader.scan_typed do |batch|
  batch.values_for("metric", UInt64).each { |value| puts value }
end
```

Save the Compact program as `write_compact.cr` and run
`crystal run write_compact.cr -- "$root/all_2_2_0"`.
Granule boundaries must match the key's mark grid. Specialized writers
cover selected Decimal, Enum, nested, JSON, Dynamic, Geo, QBit and aggregate
storage profiles. Their raw carriers and schema requirements differ.
For example, Decimal coefficients are scaled integers and
`SimpleAggregateFunction` storage does not execute the aggregate.
See the [runnable examples](../examples/README.md) and the
[Wide writer](SCHEMA_WIDE_PART_WRITER_FRONTIER.md) and
[Compact writer](COMPACT_PART_WRITER_FRONTIER.md) profiles.

## Maintain a Crystal-owned table

The embedded table is a separate local format built from immutable Wide
parts. The String profile has one sorted UInt64 key, one String value and
the `all` partition. A separate profile supports explicitly declared scalar
JSON paths. Create the table at a new path outside server data roots.

```crystal
require "crystal-click/storage"

table = CrystalClick::EmbeddedMergeTreeTable.create(ARGV[0], "pk", "value")
a = [1_u64, 3_u64]
b = [2_u64, 4_u64]
x = ["one", "three"]
y = ["two", "four"]
left = table.insert(a.to_unsafe.to_slice(a.size), x.to_unsafe.to_slice(x.size))
right = table.insert(b.to_unsafe.to_slice(b.size), y.to_unsafe.to_slice(y.size))
table.merge_adjacent(left, right)
reopened = CrystalClick::EmbeddedMergeTreeTable.open(ARGV[0])
reopened.scan_uint64_pk_candidates(["pk", "value"], lower_bound: 2_u64, upper_bound: 3_u64) do |batch|
  keys = batch.values_for("pk", UInt64)
  values = batch.strings_for("value")
  keys.each_with_index { |key, i| puts "#{key}\t#{values[i]}" if 2_u64 <= key && key <= 3_u64 }
end
```

Save the program as `embedded.cr` and run
`crystal run embedded.cr -- "$root/table"` after creating `root` as shown below.
The checkout includes a self-contained create, insert, merge and scan example.

```sh
root="$(mktemp -d)"
crystal run examples/embedded_merge_tree_table.cr -- "$root/table"
crystal run examples/scan_embedded_merge_tree_pk_range.cr -- "$root/table" --lower 2 --upper 3
```

For larger String tables use [`insert_stream` and `merge_parts`](mergetree-wide-merge.md).
Collect the part names in block order and pass 2–16 adjacent names.
For parts beyond the general reader limits, reopen the embedded table and
use `scan_typed` for sequential reads.

A commit marker makes a part visible to cooperating processes. A merge
retains covered history until `reclaim_obsolete!` is explicitly called.
Unmarked orphans remain invisible and can reserve block numbers. Reclamation
keeps active parts and uncovered unmarked parts.
`part_paths` is an instantaneous inventory. Use `with_part_paths` to hold
the shared lock while a direct reader uses those paths. Scans hold the
shared lock through callbacks. Never reenter a table write from a scan
callback. Reclamation is for Crystal-owned tables only.

Publication requires a supported local filesystem and exclusive rename.
Locks require cooperating processes. Commit markers give process-level
atomicity. They do not guarantee power-loss durability, exactly-once retries,
or ClickHouse server lifecycle state. See the
[embedded table profile](EMBEDDED_MERGETREE_FRONTIER.md).

## Formats and transfers

Native blocks carry field names and types. RowBinary carries only row bytes,
so keep the exact ordered schema with the file. Both use the SDK's bounded
type profile. RowBinary preserves byte strings, nullable values and ordered
map entries. A truncated stream ending on a row boundary looks like clean
EOF unless an expected row count is supplied.

```crystal
require "crystal-click/formats"

batch = CrystalClick::Batch.new([
  CrystalClick::Column.uint64("id", [7_u64, 8_u64]),
  CrystalClick::Column.nullable_string("tag", ["hello", nil] of String?),
])
bytes = IO::Memory.new
CrystalClick::RowBinary::Writer.new(bytes, batch.schema).write(batch)
bytes.rewind
source = CrystalClick::FileSource.new(bytes, :row_binary, schema: batch.schema,
  batch_rows: 1, expected_rows: 2_u64)
output = IO::Memory.new
report = CrystalClick::Transfer.run(source, CrystalClick::IOSink.new(output))
raise "conversion failed" unless report.success?
puts "#{report.accepted_rows} rows, #{output.size} Native bytes"
```

Save the conversion program as `convert.cr` and run `crystal run convert.cr`.
A source is single-use. Transfer pulls one owned batch at a time, checks
the ordered schema and waits for the sink's receipt. `IOSink` writes to
caller-owned IO, which must be flushed and closed by the caller.
`BatchFile.write` stages a new file and publishes it without replacing an
existing destination. Check `published?`, `error` and `cleanup_error`.
Successful staging receipts alone do not establish publication.

| Source or sink | Use |
| --- | --- |
| `FileSource` / `IOSink` | Read a path or IO, write to caller-owned IO |
| `PartSource` | Copy selected typed part batches into owned SDK batches |
| `OfflineSource` | Read an offline table with explicit `quiescent: true` |
| `EmbeddedSource` / `EmbeddedSink` | Read or publish embedded table batches |
| `QuerySource` / `InsertSink` | Stream a SELECT or submit synchronous INSERT batches |

Storage transfers admit exact UInt64, String, Nullable(UInt64),
Nullable(String), Array(UInt64) and Array(String) declarations, subject to
the physical reader's narrower profile. The adapters copy borrowed storage
buffers. Part size checks do not establish complete file hash verification.
Keep input files quiescent for the entire scan.

Receipts distinguish accepted IO, published parts and confirmed INSERTs.
Failures can leave an accepted prefix or unknown effects. Inspect
`report.receipts`, `source_error`, `sink_error` and the source coordinates
before deciding what to do next. No transfer automatically retries, rolls
back, or makes multiple destinations atomic. For a server INSERT with
unknown delivery, reconcile the table before retrying. See
[SDK transfer recipes](sdk-guide.md#batch-transfers) and the
[transfer contract](sdd/04-transfers.md).

## Operational boundaries

- Keep offline inputs immutable. File size checks and decoded framing are
  not full file hash verification or a coordinated snapshot.
- Qualify each part by format, type, serialization, compression and marks.
  A supported type name alone does not establish a supported physical layout.
  Wide and Compact profiles cover different subsets.
- Borrowed scan slices expire when the callback returns. Use owned transfer
  batches or copy what you retain. Decoding a selected mark can use more
  memory than the delivered row window suggests.
- Publication needs a new destination, a supported platform and a suitable
  filesystem. Standalone part publication uses no-replace rename on macOS
  or Linux with glibc. Batch file publication requires local hard links.
- Bound output sizes and receipt counts for your workload. File-format
  budgets are per block or batch and do not cover all process memory.

## Further commands

```sh
make help
make example-write_w15_decimal_part
root="$(mktemp -d)"
build/examples/write_w15_decimal_part "$root/decimal"
crystal spec spec/offline_catalog_spec.cr
```

The Decimal example prints the canonical type and raw scaled integers.
Other checkout examples cover Array(Tuple), Point, normalized JSON and
SimpleAggregateFunction. See the [example index](../examples/README.md),
[project status](PROJECT_STATUS.md), and
[ClickHouse format references](CLICKHOUSE_REFERENCE.md) for the exact
qualification boundaries.
