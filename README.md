# crystal-click

`crystal-click` reads and writes ClickHouse MergeTree data parts from Crystal.
Open a local ClickHouse Atomic catalog to inspect tables and parts, read typed
column batches, and prune granules by primary key. Apply row filters and
transformations in Crystal code. The library also writes standalone Wide and
Compact parts and provides a small embedded MergeTree table. A separate
[Native format API](#standalone-native-streams) exchanges columnar blocks
with ClickHouse over Crystal `IO`. The [Native client](#native-select)
streams a parameterized SELECT over TCP or TLS and exposes progress and
cancellation. Read results as batches, typed columns, rows, records or a scalar.
Use the [Inspector](#inspect-a-query) to follow one execution, read its
logged profile and request a separate plan or pipeline.
[Native INSERT](#native-insert) writes batches, columns and records with
one delivery receipt per group. The [SDK guide](docs/sdk-guide.md) covers
[deployment and API documentation](#deployment-and-sdk-reference), including
Native pools, HTTP/HTTPS, Cloud, telemetry and optional crystal-db support.
[Batch transfers](#batch-transfers) connect SELECTs, files, offline parts and
embedded tables to the SDK with ordered receipts and source coordinates.
[Production hardening](docs/sdd/06-production-hardening.md) covers HTTP
completion, memory budgets, DNS deadlines and conflicting query histories.
It includes the ClickHouse 27.1 testing profile and reproducible checks for
the public API, guide examples and performance.
See [retained byte views](docs/sdk-guide.md#keep-a-slice-without-copying-its-payload)
and [platform qualification](docs/sdd/07-platform-qualification.md) for
storage lifetimes, the minimum compiler and the three-server soak.

## Quick start

To build the examples, install Crystal `>= 1.21.0`, GNU Make, and a linkable
system `libzstd`. Run the following write examples on macOS or Linux with
glibc 2.28 or later and a filesystem supporting no-replace rename.

Clone the public repository and build a self-contained standalone part
example. The writer creates a part inside a temporary directory.

```sh
git clone https://github.com/skuznetsov/crystal-click.git
cd crystal-click
make example-write_w15_decimal_part
tmp_root="$(mktemp -d)"
build/examples/write_w15_decimal_part "$tmp_root/decimal-part"
```

The example writes a `UInt64` key and `Decimal32(2)` payload. The readback
prints the canonical type and raw scaled integers.

```text
Decimal(9, 2): [123, -456, 0]
```

The embedded table example also runs without external data. It creates a new
Crystal-owned table below a temporary directory, inserts two parts, merges
them, reopens the table, and scans the rows.

```sh
make example-embedded_merge_tree_table
tmp_root="$(mktemp -d)"
build/examples/embedded_merge_tree_table "$tmp_root/table"
```

The first output line contains generated part names and the destination. The
scan then prints four tab-separated rows with keys `1`, `2`, `3`, and `3`.
Their values are `alpha`, `beta`, an empty string, and `é`.

Keep standalone and embedded output directories outside ClickHouse server data
roots. Each destination must be unused.

## Install and use as a library

For development, add the shard to an application's `shard.yml`, then
install dependencies with Shards.

```yaml
dependencies:
  crystal-click:
    github: skuznetsov/crystal-click
    branch: main
```

```sh
shards install
```

For deployment, replace `branch: main` with `commit:` and the full Git ID
available from your chosen repository. Keep the application's `shard.lock`
and use `shards install --frozen` in the build. The
[installation and rollback check](docs/sdd/07-platform-qualification.md#install-and-roll-back)
identifies the exact locally tested source and its limits.

The storage entry point is `require "crystal-click"`. This small program reads
a bounded row window from two `UInt64` columns in a local table. Save it as
`reader.cr` in the consuming application.

```crystal
require "crystal-click"

unless ARGV.size == 7
  STDERR.puts "usage: reader DATA_ROOT DATABASE TABLE LEFT_UINT64 RIGHT_UINT64 START_ROW MAX_ROWS"
  exit 2
end

start_row = ARGV[5].to_u64
max_rows = ARGV[6].to_i
left_column = ARGV[3]
right_column = ARGV[4]
table = CrystalClick::OfflineCatalog.open(ARGV[0])[ARGV[1]][ARGV[2]]

table.scan_typed_window([left_column, right_column], start_row, max_rows) do |batch|
  left = batch.values_for(left_column)
  right = batch.values_for(right_column)
  left.each_with_index do |value, index|
    puts "row=#{batch.source_row_offset + index.to_u64} #{left_column}=#{value} #{right_column}=#{right[index]}"
  end
end
```

Run it with a quiescent local data root, database, table, two declared UInt64
columns, a starting row offset, and a positive row limit.

```sh
crystal run reader.cr -- /path/to/immutable/clickhouse-data-root analytics events left right 0 100
```

Build `read_typed_window` to run the same scan from the checkout.

```sh
make example-read_typed_window
build/examples/read_typed_window /path/to/immutable/clickhouse-data-root analytics events left right 0 100
```

Examples load the checkout source directly. See the [examples guide](examples/README.md)
for their complete argument lists, profiles, and operational limits.

## Standalone Native streams

Use `require "crystal-click/formats"` for uncompressed `FORMAT Native` with
text type names. The [22 supported shapes](docs/sdd/00-crystal-click-sdk.md#s3-type-profile)
include integers through 128 bits, floats, Bool, byte strings and selected
nullable, array and map types. Use `require "crystal-click/core"` for owned batches alone.
Both entry points load independently of the storage library.

```crystal
require "crystal-click/formats"

batch = CrystalClick::Batch.new([
  CrystalClick::Column.uint8("id", Bytes[1, 2, 3]),
  CrystalClick::Column.array_uint8("tags", [2_u64, 2_u64, 3_u64], Bytes[9, 8, 7]),
  CrystalClick::Column.nullable_uint8("score", Bytes[0, 1, 0], Bytes[6, 42, 5]),
])

io = IO::Memory.new
CrystalClick::Native::Writer.new(io).write(batch)
io.rewind
CrystalClick::Native::Reader.new(io).each do |block|
  p block["tags"][1]  # Bytes[]
  p block["score"][1] # nil
  p block[0][2]       # 3
end
```

Array offsets are cumulative ends. A null flag of `1` hides a physical
value, so the flag and value buffers have the same length. Keep one reader
or writer per stream. Blocks can vary in row count and must keep the same
ordered schema. `reader.read` returns one complete batch or `nil` at clean
EOF. The caller owns the IO, including flushing and closing it.

See the [limits and failure rules](docs/sdd/00-crystal-click-sdk.md#standalone-native-io)
and the [bidirectional ClickHouse checks](docs/sdd/02-reference-probes.md#sdk-interoperability).

## Native SELECT

Use `require "crystal-click/client"` with Crystal's OpenSSL bindings. This
profile accepts a single SELECT starting with the `SELECT` keyword. For a
local server with a passwordless default user, try the following.

```crystal
require "crystal-click/client"

CrystalClick::Client.open(host: "127.0.0.1", port: 9000) do |db|
  job = db.start("SELECT toUInt8(number) AS n FROM numbers(3)") do |batch|
    batch.row_count.times { |i| puts batch["n"][i] }
  end

  snapshot = job.snapshot
  until snapshot.terminal?
    if rows = snapshot.read_rows
      STDERR.puts "Read #{rows} rows, delivered #{snapshot.delivered_rows}"
    end
    job.cancel if snapshot.elapsed > 10.seconds
    snapshot = job.next_snapshot(after: snapshot.sequence, wait: 1.second)
  end

  result = job.await
  raise CrystalClick::QueryError.new(result) unless result.succeeded?
end
```

`start` returns before checkout. `snapshot.attempt?.try(&.query_id)` becomes
available at dispatch. A fast query can finish before you see progress.
`job.cancel` is idempotent. Inspect `result.stop_reason`, `cancel_sent?` and
`boundary` separately. A completed callback counts toward delivery even if a
later packet fails. For synchronous streaming, use `db.query(sql) { |batch| ... }`.
A block `break` releases the lease. Failures raise `CrystalClick::QueryError`
with the outcome and cause.

Set `tls: true` for peer and hostname verification, optionally with
`ca_file: path`. The default ports are 9000 for TCP and 9440 for TLS.
A nonempty password requires TLS. Use trusted SQL and an appropriately
restricted database user. See the
[connection limits](docs/sdd/00-crystal-click-sdk.md#native-select-over-tcp-and-tls)
and [real server checks](docs/sdd/02-reference-probes.md#native-client).

### Typed requests and results

`db.request` binds a Crystal named tuple to ClickHouse value placeholders.
Values travel in separate Native fields. Each call below executes a new query.

```crystal
require "crystal-click/client"

record Hit, id : UInt64, label : String

CrystalClick::Client.open(host: "127.0.0.1") do |db|
  q = db.request("SELECT number AS id, {label:String} AS label " \
                 "FROM numbers(3) WHERE number >= {min:UInt64}",
    params: {label: "O'Brien", min: 1_u64})
  db.query(q, as: Hit) { |hit| puts "#{hit.id} #{hit.label}" }
  db.query_rows(q) { |row| p row.get("id", UInt64) }
  db.query_columns(q) { |batch| p batch.column("label", String).to_a }
  p db.scalar("SELECT count() FROM numbers(3)", as: UInt64)
end
```

Use `db.start(q, as: Hit)` for an asynchronous record consumer. A record
must match all names and types, including nullability. A scalar requires
exactly one column and one row. Dynamic rows support `row[0]` for repeated
aliases. A retained row keeps its whole batch alive. See the
[binding rules](docs/sdd/00-crystal-click-sdk.md#typed-requests-and-delivery)
for the revision change, supported types and limits.

### Inspect a query

Open one Inspector for a direct connection to one ClickHouse coordinator.
It owns a separate Native connection, so you can poll while the data client
is still waiting for its first row. This example uses a bounded aggregate
and opts into logging before dispatch.

```crystal
require "crystal-click/client"

CrystalClick::Client.open(host: "127.0.0.1") do |db|
  db.inspector do |inspector|
    request = db.request("SELECT sum(number + sleepEachRow(0.02)) " \
                         "FROM numbers({n:UInt64}) SETTINGS max_block_size=1, max_threads=1",
      params: {n: 60_u64})
    measured = inspector.capture(request, plan: :best_effort,
      processors: :best_effort, metrics: :best_effort)
    p measured.capture.not_nil!.gaps

    job = db.start(measured) { |batch| p batch.row(0).get(0, UInt64) }
    snapshot = job.snapshot
    until snapshot.attempt? || snapshot.terminal?
      snapshot = job.next_snapshot(after: snapshot.sequence, wait: 1.second)
    end
    if ref = snapshot.attempt?
      inspector.watch(ref, timeout: 6.seconds) do |observation|
        if live = observation.value
          puts "#{observation.status} after #{live.elapsed}s, read #{live.read_rows} rows"
        end
      end
    end
    result = job.await
    raise CrystalClick::QueryError.new(result) unless result.succeeded?

    profile = inspector.profile(result.attempt?.not_nil!)
    p profile.history.status, profile.recorded_plan.status
    if processors = profile.processors.value
      processors.processors.sort_by(&.elapsed_us).reverse.first(3).each do |row|
        puts "#{row.name} ran for #{row.elapsed_us} µs, waited #{row.input_wait_elapsed_us} µs for input"
      end
    end

    plan = db.explain(request, kind: :plan, format: :json)
    pipeline = inspector.explain(request, kind: :pipeline, format: :dot)
    p plan.value.try(&.graph).try(&.roots), pipeline.status
  end
end
```

For a single poll use `inspector.observe(ref)`. To attach from another
process, pass `inspector.observe(query_id, dispatched_at: time)` on the same
endpoint, database and account. An ID alone yields `Ambiguous`. A missing
process yields `NotObserved`. Logs can lag or be disabled. Read the local
outcome from `job.await` even when inspection is denied or times out.
On a fresh server the log table may appear only after the first queries.
If capture reports a gap, check again before a future request.

`inspector.profile(ref)` reads existing logs. It never reruns the SQL.
Use `profile.terminal` for the logged event and `profile.recorded_plan.value`
for the captured artifact, when available. A fresh EXPLAIN has its own ID,
settings and cost. Access potentially sensitive plan text explicitly via
`plan.value.try(&.raw)`. See the [scope, limits and capture modes](docs/sdd/01-query-observability.md#s4-native-inspector)
and [real server controls](docs/sdd/02-reference-probes.md#s4-native-inspector).

## Native INSERT

Use an existing table with matching names and types. The example assumes a
fresh table and an account with INSERT privileges.

```sql
CREATE TABLE events (id UInt64, label String) ENGINE = MergeTree ORDER BY id
```

```crystal
require "crystal-click/client"

record Event, id : UInt64, label : String

def check_delivery(receipt : CrystalClick::InsertReceipt)
  id = receipt.attempt?.try(&.query_id)
  puts "#{receipt.status} rows=#{receipt.rows} blocks=#{receipt.blocks} query_id=#{id}"
  raise "Reconcile this group before retrying" if receipt.unknown?
  raise "Insert failed (#{receipt.status})" unless receipt.confirmed?
end

CrystalClick::Client.open(host: "127.0.0.1") do |db|
  check_delivery(db.insert_rows("events", [Event.new(1_u64, "one")], ack: :sync))

  buffer = db.inserter("events", ack: :sync, max_rows: 2, max_age: 1.second)
  tickets = [] of CrystalClick::BufferedInsertTicket
  begin
    tickets << buffer.enqueue(CrystalClick::Batch.from_rows([Event.new(2_u64, "two")]))
    tickets << buffer.enqueue(CrystalClick::Batch.from_rows([Event.new(3_u64, "three")]))
  ensure
    loop do
      drain = buffer.close(timeout: 10.seconds)
      break unless drain.timed_out?
      STDERR.puts "#{drain.remaining_rows} rows still pending"
    end
    tickets.uniq.each { |ticket| check_delivery(ticket.await) }
  end
end
```

For direct writes use `db.insert(table, batch, ack: :sync)`,
`db.insert_columns(table, columns, ack: :sync)` or
`db.insert_batches(table, batches, ack: :sync)`. The last sends multiple
ordered blocks under one query ID. Pass a table or `database.table` with
simple identifiers. Columns omitted from the list use server defaults.

`ack: :sync` is required. The client sets `async_insert=0` and returns
`Confirmed` only after the server's final success response. `NotSent` means
the request could not have been dispatched. `Rejected` covers refusal before
upload, including a sample mismatch. `Unknown` means the server may have
applied none, some or all of the rows. Check the destination before retrying.
The SDK never retries automatically. `rows` and `blocks` describe the input.

`enqueue` returns a pending ticket. Batches in one group share a ticket and
a receipt. A successful `flush` or `close` means every earlier ticket resolved,
including failures. Inspect each distinct ticket. A timeout leaves work
running. Keep the client open and call `close` again to wait for it.
See [queue limits and delivery semantics](docs/sdd/00-crystal-click-sdk.md#writes-and-acknowledgement)
and the [server and disconnect checks](docs/sdd/02-reference-probes.md#s5-native-insert).

## Batch transfers

Export a Native query to a new file in a trusted local directory. A failed
query never publishes a partial file. An existing destination stays intact.

```crystal
require "crystal-click/client"

CrystalClick::Client.open do |db|
  source = CrystalClick::QuerySource.new(db, "SELECT number AS id FROM numbers(7) ORDER BY id")
  result = CrystalClick::BatchFile.write("numbers.native", source)
  raise "export failed" unless result.published?
  puts result.transfer.not_nil!.accepted_rows
end
```

Use `FileSource` with `InsertSink` for synchronous Native or HTTP delivery.
For headerless RowBinary, supply the ordered schema and keep it alongside
the bytes. The separate `crystal-click/storage` loader provides `PartSource`,
`OfflineSource`, `EmbeddedSource` and `EmbeddedSink`. A late failure preserves
earlier receipts. Reconcile uncertain writes before any retry.

See [runnable recipes](docs/sdk-guide.md#batch-transfers), [storage limits and
recovery](docs/sdd/04-transfers.md) and the [ClickHouse checks](docs/sdd/02-reference-probes.md#s7-batch-transfers).

## Deployment and SDK reference

Start with the [SDK guide](docs/sdk-guide.md). A Native client owns a bounded
pool. Set `pool_size`, `max_waiters` and `checkout_timeout` for the workload.
Use the block form to close the pool even on failure.

```crystal
require "crystal-click/client"

metrics = CrystalClick::Telemetry.new
CrystalClick::Client.open(pool_size: 4, max_waiters: 32,
  checkout_timeout: 2.seconds, telemetry: metrics) do |db|
  puts db.scalar("SELECT count() FROM numbers(10)", as: UInt64)
  p db.pool_stats
end
p metrics.snapshot.pool_wait_seconds
p metrics.snapshot.insert_count(:native, :unknown)
metrics.close
```

- Configure equivalent `endpoints` for round-robin or ordered routing.
  Only a connection failure before TLS and Hello can select another route.
  Use `db.session` to pin a temporary table or setting to one connection.
- Choose `HTTPClient` for bounded, fully validated HTTP responses.
  `Cloud.new` supplies Native TLS and HTTPS profiles for service DNS.
  The local checks cover verified transports. Managed Cloud remains untested.
- Install crystal-db in the application and require `crystal-click/db`
  for the optional buffered SELECT adapter. Use explicit write receipts.
  See [limits and recovery](docs/sdd/03-deployment.md) and the
  [real-server matrix](docs/sdd/02-reference-probes.md#s6-deployment).

Generate the offline guide and searchable Crystal API from the checkout.
The builder also type-checks the examples and validates guide links.

```sh
python3 -B scripts/build_sdk_docs.py
# Include the optional driver when crystal-db is installed in lib/db.
python3 -B scripts/build_sdk_docs.py --db-src lib/db/src
```

Open `build/sdk-docs/index.html`. Use `--output` for a separate site.
The builder refuses to overwrite unrelated or locally modified files.

## Read and write profiles

Compatibility depends on the part format, column types, serialization, codec,
and mark layout. Each reader and writer has its own supported combinations.
The profiles document the ClickHouse builds and layouts used for native
`ATTACH PART`, `CHECK TABLE`, and readback where those checks were exercised.

| Surface | Profile reference |
| --- | --- |
| Wide table reads | [Wide table reader](docs/TABLE_READER_FRONTIER.md), [ragged columns](docs/WIDE_RAGGED_SELECTED_METADATA_FRONTIER.md), and [compressed marks and ZSTD](docs/COMPRESSED_MARKS_ZSTD_FRONTIER.md) |
| Wide part writes | [Schema-aware Wide writer](docs/SCHEMA_WIDE_PART_WRITER_FRONTIER.md) |
| Compact typed reads | [Compact reader profiles](docs/COMPACT_TYPED_READER_FRONTIER.md) |
| Compact part writes | [Compact writer profiles](docs/COMPACT_PART_WRITER_FRONTIER.md) |
| Offline table scans and part resolution | [Offline catalog](docs/OFFLINE_CATALOG_FRONTIER.md) and [MergeTree part resolution](docs/OFFLINE_MERGETREE_PART_RESOLUTION_FRONTIER.md) |

Wide readers have profiles for adaptive `.mrk2` and compressed `.cmrk2`
marks. Compact parts share `data.bin` across columns, with qualified
`.mrk3`, `.mrk4`, `.cmrk3`, and `.cmrk4` layouts. The linked profiles give
the supported combinations for the following type families.

- Fixed-width signed and unsigned integers, including raw `Int128`, `UInt128`,
  `Int256`, and `UInt256` carriers, `Float32`, `Float64`, and `BFloat16`.
- `String`, `FixedString`, temporal values, UUID, IPv4, IPv6, Decimal
  coefficients, Bool, and declared Enum8/Enum16 mappings.
- Recursive Array, Tuple, Map, Nullable, LowCardinality, and flattened
  `Nested` compositions for explicitly admitted schemas.
- Specialized `Variant`, `Dynamic`, JSON/Object, QBit, and Geo paths with
  API-specific storage and type profiles.
- Selected serialized `AggregateFunction` states and raw storage values for
  supported `SimpleAggregateFunction` declarations.

Useful family references include [Decimal precision](docs/DECIMAL_PRECISION_FRONTIER.md),
[identifiers](docs/IDENTIFIER_TUPLE_FRONTIER.md), [temporal tuples](docs/TEMPORAL_TUPLE_FRONTIER.md),
[recursive Tuples](docs/NESTED_TUPLE_FRONTIER.md), [Array of Tuple composition](docs/ARRAY_TUPLE_COMPOSITION_FRONTIER.md),
[Variant binding](docs/VARIANT_PHYSICAL_BINDING_FRONTIER.md), [Dynamic table consumers](docs/DYNAMIC_TABLE_CONSUMER_FRONTIER.md),
[JSON/Object storage](docs/JSON_GENERAL_STORAGE_FRONTIER.md), [recursive Compact JSON and Dynamic](docs/COMPACT_RECURSIVE_DYNAMIC_FRONTIER.md),
[QBit](docs/QBIT_FRONTIER.md),
[Geo types](docs/GEO_TYPES_FRONTIER.md), [SimpleAggregateFunction](docs/SIMPLE_AGGREGATE_FRONTIER.md),
and [AggregateFunction sum states](docs/AGGREGATE_FUNCTION_SUM_FRONTIER.md).

## Offline Atomic catalog and scans

Open an immutable, quiescent copy of a single-disk Atomic data root.
`OfflineCatalog.open(data_root)` reads `metadata/` and `store/`. Use
`catalog.databases` and `database.tables` to enumerate metadata, or index
by name. `table.part_candidates` lists physical parts with row counts and
partition IDs (`part.info.partition_id`).

For scans of stored MergeTree rows, the resolver chooses maximal covering
parts and rejects partial overlaps, ambiguous duplicates, and transactional
metadata. The full physical inventory remains available. The resolved set
describes the files selected for this scan. Server `Active` state requires
the server's own catalog.

The synthetic `system.part_candidates` table exposes the physical inventory
through the same indexing API. Its `rows` column comes from `count.txt`.

```crystal
data_root = "/path/to/immutable/clickhouse-data-root"
catalog = CrystalClick::OfflineCatalog.open(data_root)
candidate_rows = catalog["system"]["part_candidates"]["rows"].values
candidate_rows.each { |row_count| puts row_count }

table = catalog["analytics"]["events"]
left_values = table["left"].values(max_rows: 10_000_u64)
```

`.values` returns an owned array for a supported column and raises if the
complete result exceeds its limits. See the [physical column profile](docs/OFFLINE_PHYSICAL_COLUMN_VALUES_FRONTIER.md)
and [synthetic candidate profile](docs/OFFLINE_PART_CANDIDATE_VALUES_FRONTIER.md).

`OfflineTable` supports typed scans and bounded windows. Window limits bound
rows delivered to callbacks. The reader may decode complete marks that
intersect a window. For a table with `ORDER BY pk` and `UInt64` columns
`pk` and `metric`, select candidate granules and apply the inclusive key
predicate inside the callback.

```crystal
table = catalog["analytics"]["metrics"]
table.scan_uint64_pk_candidates(
  ["pk", "metric"],
  lower_bound: 100_u64,
  upper_bound: 200_u64
) do |batch|
  keys = batch.values_for("pk")
  values = batch.values_for("metric")
  keys.each_with_index do |key, index|
    puts "#{key}\t#{values[index]}" if 100_u64 <= key && key <= 200_u64
  end
end
```

Scan callbacks receive borrowed slices. Copy data you intend to retain after
the callback returns.

For direct part use, `TypedPartTable.open_selected_typed(parts, columns)` opens
a caller-selected ordered list of compatible Wide and Compact part paths. Its
`scan_typed` and `scan_typed_window` methods provide aligned batches over that
explicit list. The preflight checks selected schemas and rejects overlapping
part identities within a partition.

To decode ordinary Wide and Compact parts concurrently, opt in from the
catalog or the direct part reader. The catalog checks the DDL and resolves
the parts as it does for `scan_typed`.

```crystal
total = 0_u64
table.scan_typed_parallel(["metric"], workers: 4) do |batch|
  batch.values_for("metric", UInt64).each { |value| total &+= value }
end
```

The callback runs on the calling fiber in part and row order. The reader
assigns distinct physical marks to workers, including within a single part.
The threaded path supports primitive 8–64-bit integer and 32/64-bit float columns
with Crystal execution contexts. On little-endian hosts it also supports one
root `LowCardinality(String)` column with optional ordinary `UInt64` columns
in Compact MRK3 and MRK4 parts. See the
[Compact LowCardinality scan profile](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#public-compact-lowcardinalitystring-parallel-scan).
Selecting one ordinary `UInt64` and one `Array(Nullable(UInt64))` also
supports parallel scans of Compact MRK4 parts on little-endian Unix hosts.
Workers share one read-only mapping per part. See the
[Compact nullable-array scan profile](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#parallel-compact-uint64-and-nullable-array-scans).
For repeated scans of this pair, `TypedPartTable#with_compact_nullable_pair_snapshot`
captures a checked copy of the compressed part and delivers up to four marks
per group. See the
[snapshot API and buffer lifetimes](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#compact-nullable-pair-snapshot-and-grouped-batches).

For a Compact MRK4 `UInt64` key and `Array(Tuple(a UInt64, b String))` pair,
`scan_typed_event_views` delivers callback-scoped slices. Repeated scans can
reuse a checked compressed image with `with_compact_event_snapshot`. See the
[event view API](docs/COMPACT_TYPED_READER_FRONTIER.md#callback-scoped-event-views).

For one ordinary Compact MRK4 column, `read_columnar_mark` exposes retained
array ranges, tuple fields, NULL flags, and read-only leaf slices.
Use `each_columnar_mark` for a contiguous window. It charges a retained
mapping once per scan and reuses a shared boundary frame after checking its
live checksum. The reader binds checked physical slices directly to the plan.
Returned marks can outlive the scan and keep their physical buffers and
[metadata and offset slabs](docs/COMPACT_TYPED_READER_FRONTIER.md#direct-compact-lane-binding-and-scan-local-slabs)
alive. By default the reader
reopens the path and validates frame geometry for every mark. If you can
keep the part unchanged throughout the scan, use
`reader.each_columnar_mark(0, reader.mark_count, immutable: true) { |mark| ... }`
to check geometry once on a single mapping. This is a caller guarantee.
The mapping is not a snapshot. See the
[scan budgets and frame cursor](docs/COMPACT_TYPED_READER_FRONTIER.md#scan-budgets-and-frame-cursor)
and the
[recursive columnar mark profile](docs/COMPACT_TYPED_READER_FRONTIER.md#recursive-columnar-marks).
Call `mark.write_row_binary(io)` to stream a mark from its validated lanes.
Custom sinks must consume or copy each slice during `write`. See the
[RowBinary writer](docs/COMPACT_TYPED_READER_FRONTIER.md#recursive-rowbinary-output-from-compact-marks)
and [prepared program measurements](docs/COMPACT_TYPED_READER_FRONTIER.md#prepared-rowbinary-program-and-cursors).
The [nested Compact benchmark](docs/COMPACT_TYPED_READER_FRONTIER.md#direct-nested-readrows-comparison)
compares reading and RowBinary serialization separately with ClickHouse
26.12 `readRows` on the same parts.

For repeated reads of the same immutable part on Unix, keep one mapping
open for the duration of the block. Here `reader` was opened with
`columnar: true` and `io` is the RowBinary destination.

```crystal
reader.with_reused_columnar_mmap do |session|
  session.each_columnar_mark(0, 1) { |mark| puts mark.row_count }
  session.each_columnar_mark(0, reader.mark_count) { |mark| mark.write_row_binary(io) }
end
```

Keep the part unchanged for the whole block and run one scan at a time
on the calling fiber. Each nonempty scan checks the frame layout, charges
the reader's cumulative transport budget and verifies the checksums of the
frames it reads. The session expires at block exit. Retained marks stay
valid. See [mapping lifetime and measurements](docs/COMPACT_TYPED_READER_FRONTIER.md#reusing-a-compact-mapping).

If you already have a writable `Bytes` buffer, a scoped scan can
[write RowBinary directly into it](docs/COMPACT_TYPED_READER_FRONTIER.md#reserving-rowbinary-output-for-numeric-groups).
Here `destination` is caller-owned and `io` consumes the resulting bytes.

```crystal
reader.with_reused_columnar_mmap do |session|
  session.with_reusable_columnar_scan(0, reader.mark_count) do |scan|
    written = scan.write_row_binary(destination)
    io.write(destination[0, written])
  end
end
```

A short buffer raises `ArgumentError` and may contain a partial result.
Retry the entire write inside the scan block or use `scan.write_row_binary(io)`
when the output size is unknown.

For repeated Compact `LowCardinality(String)` scans of the same sealed
parts, keep the `TypedPartTable` returned by `open_selected_typed` and call
`scan_typed_parallel` on it again. It reuses the admitted metadata and mark
index and checks the data frames on each scan. See the
[retained reader contract](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#reusing-an-admitted-compact-reader).

To also keep the read-only `data.bin` mappings between scans, open a scoped
session on that reader.

```crystal
reader = CrystalClick::TypedPartTable.open_selected_typed([part_path], ["id", "lc"])
reader.with_retained_compact_mmaps do |session|
  [1, 4].each do |workers|
    session.scan_typed_parallel(workers: workers) do |batch|
      pp batch.values_for("id", UInt64).first
    end
  end
end
```

Use the session for sequential scans of sealed parts. The mappings open on
first use and close at block exit. Each scan still checks the frame headers
and selected checksums. See the
[mapping session contract](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#retaining-compact-lowcardinality-data-mappings).

Workers share one plan per part for a Compact MRK4 JSON root using Advanced
SharedData v2 or v3 with two buckets. The selection can include ordinary
`UInt64` columns. See the
[shared part plan](docs/COMPACT_TYPED_READER_FRONTIER.md#shared-advanced-json-part-plan).

For path-oriented access to that Compact JSON profile, call
`TypedPartTable#scan_compact_json_columnar` with the JSON root and any
ordinary `UInt64` companions selected. The callback receives reusable JSON
path columns aligned with the companion columns. See the
[columnar JSON example](docs/COMPACT_TYPED_READER_FRONTIER.md#borrowed-columnar-json-batches).

For one Compact MRK4 part with an Advanced JSON root, select the root and
one ordinary `UInt64` column. The filtered scan reads the key first and
decodes JSON only for marks with matching rows. Use the packed-row API to
work directly with the matches inside those marks.

```crystal
reader = CrystalClick::TypedPartTable.open_selected_typed([part_path], ["id", "doc"])
predicate = ->(id : UInt64) { id % 4_u64 == 0 }
reader.scan_compact_json_filtered_rows("id", predicate, workers: 4) do |batch, matching_rows|
  ids = batch.uint64_column("id")
  rank = batch.column_for("rank")
  matching_rows.each_with_index do |mark_row, i|
    source_row = batch.source_row_offset + mark_row.to_u64
    pp({source_row, ids[i], rank.try(&.value_at(i))})
  end
end
```

The callback borrows the packed batch and physical offsets until it returns.
`scan_compact_json_filtered` yields the full mark with the same matching
offsets. Both scans check the frames read for the key and selected JSON marks
before delivery. They assemble SharedData from `Copy` and skip its per-path
`Data` streams. Pass `verify_copy_data: true` to read both representations
and compare them across each selected mark.
See the [filtered JSON read policy](docs/COMPACT_JSON_READER_FRONTIER.md#copy-based-reads-of-filtered-compact-json).

`workers: 1` scans serially. For repeated scans of ordinary Wide numeric parts
with `.mrk2` marks, retain the
`TypedPartTable` instance and call `scan_typed_parallel(workers: 4)` on it for
each pass. The reader reuses the admitted metadata and mark indexes and opens
fresh data mappings for each scan. For direct `UInt64` selections from these
parts, scans requesting two to four workers can also reuse idle worker
contexts and channels. Nested scans use their own workers while the outer
scan holds the pool. Keep the parts immutable for the reader's lifetime and
use a separate reader for each concurrent scan. See the
[parallel scan profile and comparison](docs/PARALLEL_TYPED_SCAN_FRONTIER.md).

## Materialized views and projections

The offline catalog exposes persisted materialized-view targets and SELECT
text. In an exclusively owned offline copy, `materialize_view_part` handles
the qualified identity SELECT shape. `transform_materialized_view_part`
uses a caller-supplied Crystal transformation and writes Wide output by
default. Pass `mark_format:` and return a `CompactPartTransformOutput` to
write Compact output for the supported target schema. Both operations take
one source part and publish a detached part under the declared target. The
caller chooses when to recompute and attach it. See the [MV metadata profile](docs/MATERIALIZED_VIEW_METADATA_FRONTIER.md)
and [transform profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md).

For a target with a simple `PROJECTION p (SELECT key, value ORDER BY key)`,
compute the projection rows from the transformed rows in the callback. Pass
the precomputed child to `WidePartTransformOutput.new(keys, columns,
projections: [child])` or use the same keyword with
`CompactPartTransformOutput`. Each child may be Wide or Compact and has its
own mark grid. The transform binds the returned children to the target DDL
and publishes them with the parent in `detached`. See the
[transform projection profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#projection-publication-from-a-transform-w290).

For `PROJECTION p (SELECT key, _part_offset ORDER BY key)`, capture the
zero-based positions of the transformed rows in the parent part, then sort
the `(key, position)` pairs by the UInt64 projection key. Pass the positions
as the `_parent_part_offset UInt64` value column of the precomputed child.
The transform checks that the offsets cover the parent once and match its
key values. See the [parent offset profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#parent-row-offsets-in-ordered-projections-w302).

For `PROJECTION by_group (SELECT group_key, count() GROUP BY group_key)`,
`group_keys` below contains the UInt64 group key of every transformed parent
row. Count them in the callback and pass the child through the same
`projections:` keyword for a Wide or Compact parent.

```crystal
counts = Hash(UInt64, UInt64).new(0_u64)
group_keys.each { |key| counts[key] += 1_u64 }
keys = counts.keys.sort!
states = keys.map { |key| counts[key] }
child = CrystalClick::WidePartProjection.precomputed_count(
  "by_group", "group_key",
  keys.to_unsafe.to_slice(keys.size), states.to_unsafe.to_slice(states.size),
)
```

The child stores one `AggregateFunction(count)` state per group. The writer
checks that the counts add up to the parent row count. Use
`CompactPartProjection.precomputed_count` with the same arguments to write
a Compact MRK4 child. See the [Wide Count profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#count-projection-publication-from-a-transform-w291)
and [Compact Count profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#compact-count-projection-publication-from-a-transform-w295).

For `PROJECTION by_group (SELECT group_key, count(), sum(value) GROUP BY
group_key)`, let `values` hold the UInt64 `value` column aligned with
`group_keys`. Build both state columns in SELECT order and pass the child
through the same `projections:` keyword.

```crystal
counts = Hash(UInt64, UInt64).new(0_u64)
sums = Hash(UInt64, UInt64).new(0_u64)
group_keys.each_with_index do |key, index|
  counts[key] += 1_u64
  sums[key] = sums[key] &+ values[index]
end
keys = counts.keys.sort!
count_states = keys.map { |key| counts[key] }
sum_states = keys.map { |key| sums[key] }
child = CrystalClick::WidePartProjection.precomputed_aggregate(
  "by_group", "group_key", keys.to_unsafe.to_slice(keys.size),
  [
    CrystalClick::WidePartProjectionAggregate.count(count_states.to_unsafe.to_slice(count_states.size)),
    CrystalClick::WidePartProjectionAggregate.sum_uint64("value", sum_states.to_unsafe.to_slice(sum_states.size)),
  ],
)
```

`sum(value)` can also be the sole aggregate. Its state is a little-endian
UInt64, so `&+` matches ClickHouse's wraparound. See the
[Sum projection profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#uint64-sum-projection-publication-from-a-transform-w292).

For `PROJECTION by_group (SELECT min(value), max(value) GROUP BY group_key)`,
compute the extrema in the same callback using the aligned UInt64 columns
`group_keys` and `values`. Each state column follows the same sorted group
keys.

```crystal
minima = Hash(UInt64, UInt64).new(UInt64::MAX)
maxima = Hash(UInt64, UInt64).new(0_u64)
group_keys.each_with_index do |key, index|
  value = values[index]
  minima[key] = Math.min(minima[key], value)
  maxima[key] = Math.max(maxima[key], value)
end
keys = minima.keys.sort!
min_states = keys.map { |key| minima[key] }
max_states = keys.map { |key| maxima[key] }
child = CrystalClick::WidePartProjection.precomputed_aggregate(
  "by_group", "group_key", keys.to_unsafe.to_slice(keys.size),
  [
    CrystalClick::WidePartProjectionAggregate.min_uint64("value", min_states.to_unsafe.to_slice(min_states.size)),
    CrystalClick::WidePartProjectionAggregate.max_uint64("value", max_states.to_unsafe.to_slice(max_states.size)),
  ],
)
```

Pass the child through `projections:` for either parent layout. Use
`CompactPartProjection.precomputed_aggregate` with the same arguments to
write a Compact MRK4 child with one UInt64 group key. The Compact API
accepts `sum`, `min`, `max`, and `count` states individually or together in
SELECT order. Read Sum and extrema through `batch.binary_bulk_values_for`.
See the [Wide Min and Max profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#uint64-min-and-max-projection-publication-from-a-transform-w293)
and [Compact aggregate profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#compact-uint64-aggregate-projection-publication-from-a-transform-w296).

For `PROJECTION by_group (SELECT count() GROUP BY region, day, bucket)`,
pass the UInt64 key columns in GROUP BY order. Here `regions`, `days`
and `buckets` are aligned arrays from the transformed rows.

```crystal
counts = Hash(Tuple(UInt64, UInt64, UInt64), UInt64).new(0_u64)
regions.each_with_index do |region, index|
  counts[{region, days[index], buckets[index]}] += 1_u64
end
groups = counts.keys.sort!
key_columns = [groups.map(&.[0]), groups.map(&.[1]), groups.map(&.[2])]
states = groups.map { |group| counts[group] }
child = CrystalClick::WidePartProjection.precomputed_aggregate(
  "by_group", ["region", "day", "bucket"],
  key_columns.map { |keys| keys.to_unsafe.to_slice(keys.size) },
  [CrystalClick::WidePartProjectionAggregate.count(states.to_unsafe.to_slice(states.size))],
)
```

The groups must be distinct and lexicographically sorted. The API also
accepts `sum(value)`, `min(value)`, and `max(value)` states. Use
`CompactPartProjection.precomputed_aggregate` with the same arguments to write
a Compact MRK4 child. Both child layouts work under either parent layout.
See the [ordered UInt64 key profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#ordered-uint64-group-keys-in-aggregate-projections-w298).

Pass `compress_marks: true` to `WidePartProjection.precomputed_aggregate`
or `WidePartProjection.precomputed_count` to write `.cmrk2` marks for all
keys and states in the Wide child. The default is `.mrk2`. Either parent
layout can use either Wide child mark format. See the
[compressed Wide mark profile](docs/PROJECTION_PUBLICATION_FRONTIER.md#compressed-wide-aggregate-projection-marks-w299).

Pass `compress_primary_key: true` to `precomputed_aggregate` or
`precomputed_count` on `WidePartProjection` or `CompactPartProjection` to
write the child's `primary.cidx`. With either parent layout, the Wide child
can use `.mrk2` or `.cmrk2` and the Compact child can use `data.mrk4` or
`data.cmrk4`. The default writes `primary.idx`. See the
[Wide index profile](docs/PROJECTION_PUBLICATION_FRONTIER.md#compressed-wide-aggregate-projection-indexes-w300)
and [Compact index profile](docs/PROJECTION_PUBLICATION_FRONTIER.md#compressed-compact-aggregate-projection-indexes-w301).

`OfflineTable#projections` exposes declared projection metadata. For a table
with a physical Wide or Compact projection `p` containing a `UInt64` column
`pk`, call `scan_projection_typed_window` with the projection name and row
range. The reader matches each selected child's checksum manifest to its
parent before yielding rows. Offsets follow the child's marks, and batches
identify the parent part.

```crystal
table.scan_projection_typed_window("p", ["pk"], 0_u64, 64) do |batch|
  batch.values_for("pk", UInt64).each { |key| puts key }
end
```

Compute projection rows in your application and pass them as `projections:`
to either part writer's `write_uint64_columns`. Use
`WidePartProjection.precomputed` or `CompactPartProjection.precomputed`
for each child. Children keep their own mark grids and are published with
the parent in one directory rename. See the
[projection window profile](docs/PROJECTION_WINDOW_FRONTIER.md) and
[projection publication profile](docs/PROJECTION_PUBLICATION_FRONTIER.md).

## Standalone parts and embedded storage

`WidePartWriter` and `CompactPartWriter` create complete standalone parts for
their supported profiles. Write to a new destination outside a running server's
data root, then manage attachment separately. Exclusive atomic publication
uses Darwin `renamex_np(RENAME_EXCL)` or Linux
`renameat2(RENAME_NOREPLACE)`. An unsupported filesystem fails the operation.
An existing empty directory or symlink remains untouched.

`EmbeddedMergeTreeTable` is a separate Crystal-owned local table built from
bounded immutable parts in one partition. Use a sorted `UInt64` key with a
`String` payload or the separate profile for declared scalar JSON paths.
It supports insert, adjacent-part merge, reopen, and typed scans. Store it
outside ClickHouse server data roots. It uses the same exclusive publisher and
requires cooperating processes and local advisory locks.
See the [embedded table profile](docs/EMBEDDED_MERGETREE_FRONTIER.md).

## Build and verify

The Makefile discovers standalone programs under `examples/*.cr`. Use
`make help` to list them, or build one by its source basename.

```sh
make help
make examples
make example-read_typed_window
make examples BUILD_DIR=build/release CRYSTAL_FLAGS=--release
make clean BUILD_DIR=build/release
make clean
```

`make example-<basename>` builds one top-level example to
`$(BUILD_DIR)/examples/<basename>`. `BUILD_DIR` defaults to `build` and
accepts paths with spaces. Set `CRYSTAL` to choose a compiler. Use a separate
build directory for each compiler flag set. `make clean` removes example
and TUI binaries and their debug sidecars from the specified build directory.

The optional `make tui` target builds
`$(BUILD_DIR)/examples/offline_tui`. It needs an external `crystal_tui/src`
directory on `CRYSTAL_PATH` and is excluded from `make examples`.

```sh
CRYSTAL_PATH="/path/to/crystal_tui/src:$(crystal env CRYSTAL_PATH)" make tui
build/examples/offline_tui /path/to/immutable/clickhouse-data-root
```

If LLD reports an Xcode TAPI parsing error on macOS, use Apple's linker for
the build.

```sh
CRYSTAL_FLAGS="--link-flags=-fuse-ld=ld" make example-list_atomic_catalog
```

Run the standalone catalog spec with Crystal.

```sh
crystal spec spec/offline_catalog_spec.cr
```

The full spec suite also requires native ClickHouse captures. See the
[Compact JSON reader profile](docs/COMPACT_JSON_READER_FRONTIER.md) for the
authenticated W263 fixture selected by `CRYSTAL_CLICK_W263_EVIDENCE_ROOT`.

## Architecture and further reading

The [CrystalClick SDK design](docs/sdd/00-crystal-click-sdk.md) describes how
owned batches cross the format and client boundaries. Its
[query observability design](docs/sdd/01-query-observability.md) covers
the local query handle, the single-node inspector, plans, pipelines and
execution profiles.

`OfflineCatalog` and `OfflineTable` resolve local metadata and parts.
`TypedPartTable` dispatches to Wide and Compact readers and reports batches in
selected part order with table-wide row offsets. Format-specific code handles
stream and mark locations. Typed codecs decode column values, including
supported recursive substreams. Writers build and validate a staged part
before publishing it.

- [Table class decomposition](docs/TABLE_CLASS_DECOMPOSITION.md) describes
  public entry points and reader ownership boundaries.
- [Offline catalog frontier](docs/OFFLINE_CATALOG_FRONTIER.md) describes
  local metadata discovery and candidate resolution.
- [Examples guide](examples/README.md) lists runnable examples and arguments.
- [ClickHouse format references](docs/CLICKHOUSE_REFERENCE.md) and
  [source references](docs/CLICKHOUSE_SOURCE_REFERENCE.md) record upstream
  format anchors.
- [Project status](docs/PROJECT_STATUS.md) tracks current qualification and
  remaining compatibility work.
- [Performance backlog](docs/PERFORMANCE_BACKLOG.md) records measurements
  and deferred optimization work.

## License

`crystal-click` is licensed under the [Apache License 2.0](LICENSE).
