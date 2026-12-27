# CrystalClick SDK guide

CrystalClick provides a Native client, a bounded HTTP client and standalone
format readers and writers for ClickHouse. Start with the [SDK architecture](sdd/00-crystal-click-sdk.md)
for the data contract and [deployment profiles](sdd/03-deployment.md) for
transport limits. The [query observability guide](sdd/01-query-observability.md)
explains the separate local, live and historical views.
See [S8 production hardening](sdd/06-production-hardening.md) for tested
builds, memory limits and failure handling. The [original audit](sdd/05-production-audit.md)
records the earlier behavior and server-specific inferred types.
See [platform qualification](sdd/07-platform-qualification.md) for the
minimum compiler, Linux storage checks and sustained workloads.

## Install the shard

Use Crystal 1.21 or later and Shards. In a new project, run
`crystal init app ch_demo` and `cd ch_demo`. Add this to the top level
of `shard.yml`, merging with any existing dependencies.

```yaml
dependencies:
  crystal-click:
    github: skuznetsov/crystal-click
    version: 0.10.1
```

Run `shards install` in the project directory. Save the program below
as `src/ch_demo.cr` and run `crystal run src/ch_demo.cr`. With the
local passwordless `default` user, the first three lines are `10`,
`42` and `1`, followed by the pool statistics. For a remote server,
use [verified TLS](#remote-services-and-routing). Keep the application
lockfile and use `shards install --frozen` in CI.

For local files and embedded tables, see the
[storage and data movement guide](library-guide.md). The storage
loader also requires a system installation of libzstd.

## Choose an entry point

Use the shard name `crystal-click` in application imports. Choose the smallest
entry point that exposes what you need.

| Import | Exposes |
| --- | --- |
| `require "crystal-click/client"` | Native and HTTP clients, the inspector, inserts and transfers |
| `require "crystal-click/formats"` | Native and RowBinary readers and writers |
| `require "crystal-click/core"` | Batches and columns |
| `require "crystal-click/storage"` | Storage with batch sources and sinks |
| `require "crystal-click"` | The original MergeTree and offline catalog API |
| `require "crystal-click/db"` | The optional crystal-db adapter, with an explicit `db` dependency |

These imports and the `CrystalClick` namespace are unchanged in 0.10.1.
The legacy checkout file `src/crystal_click.cr` forwards to the original
storage API. Use the imports above in applications. Individual files under
`src/crystal-click/internal/` rely on their loader's require order.

## Getting started

Require the narrow client loader in a Crystal application. Local examples use
a ClickHouse Native listener on port 9000. Service examples use environment
variables and expect the default secure ports. The scoped form closes
the pool when the block exits, including on an exception.

```crystal
require "crystal-click/client"

CrystalClick::Client.open(pool_size: 4, checkout_timeout: 2.seconds) do |db|
  puts db.scalar("SELECT count() FROM numbers(10)", as: UInt64)

  request = db.request("SELECT {id:UInt64} AS id", params: {id: 42_u64})
  outcome = db.query(request) do |batch|
    puts batch["id"][0] if batch.row_count > 0
  end
  puts outcome.delivered_rows

  # Scan raw bytes without constructing a String for every tag.
  matches = 0
  db.query_columns("SELECT toString(number) AS tag FROM numbers(10000)") do |batch|
    batch["tag"].each_string_view { |tag| matches += 1 if tag == "42".to_slice }
  end
  raise "wrong match count" unless matches == 1
  p db.pool_stats
end
```

Use a typed request for values supplied by the application. The request
validates placeholders locally and preserves their types. Identifiers are not
bound as values. Raw SQL is appropriate for trusted statements. The client
delivers owned batches inline, so a slow consumer applies backpressure.
Use `query_rows` for individual rows or `query(sql, as: RecordType)` for
checked Crystal record mapping. `scalar` requires exactly one column and one
row of the requested type.

## Keep a slice without copying its payload

Use `batch["tag"].string_view(i)` for a binary string or
`batch["id"].values_view` for an entire fixed-width little-endian lane.
Both return a read-only `Bytes` (Crystal's `Slice(UInt8)`). A slice may
outlive the callback, reader, batch and connection. No manual release is
required. Drop the last reference to let the garbage collector reclaim
its storage. Never mutate a read-only slice through a raw pointer.

| Need | Accessor | What it keeps |
| --- | --- | --- |
| Fixed-width payload | `values_view` | Physical slots, including slots under NULL |
| Nullable flags | `null_map_view` | One byte per row, or `nil` for a non-nullable column |
| String payload | `string_view(slot)` | One length-delimited value without the length prefix |
| Map key | `key_view(slot)` | One key in original order, including duplicates |
| All string values | `each_string_view` | One read-only payload per physical slot, including slots under NULL |
| All Map keys | `each_key_view` | Flattened read-only keys in input order, including duplicates |
| Independent storage | `view.dup`, `values`, `offsets`, `null_map` | A detached copy suitable for mutation |

A slot is a physical index. For arrays and maps, the row's range starts
at the preceding cumulative offset (zero for the first row) and ends just
before the current offset. For `Nullable(String)`, check the flag before
reading a slot. An empty string and a NULL can have identical payloads.
When iterating nested rows, fetch `column.offsets` once outside the loop.
Each call returns a fresh array.
Use `column[row]` for logical values with NULL handling and materialized
strings, arrays or maps.

A tiny slice can keep a whole allocation alive. Native TCP and TLS normally
use 16 KiB receive slabs. Long string lanes can also use 64 KiB buffers,
so retaining a single tag can pin 64 KiB. A value spanning windows can
have its own contiguous allocation. Keep the slice or any sub-slice as
long as needed, even after the callback, a later query or client shutdown.
No release call is needed.
For example, `batch[0].values_view[8, 8]` can retain a full numeric lane.
Use `.dup` for a small long-lived field and let the original views go.

With the standard Crystal collector, the client can reuse storage after
the last view becomes unreachable and GC finalizes that allocation.
The process can keep **4.5 MiB of idle payload** across all connections.
This includes 32 buffers of 16 KiB and a shared 4 MiB for 64 and 512 KiB
buffers. For example, the latter can hold 64 small buffers, 32 small
and four large buffers, or eight small and seven large ones. The mix
can change as requests switch sizes. Active views, allocations awaiting
GC and heap overhead can take more memory. Builds with
`-Dcrystal_click_no_receive_cache` skip this cache. The same query,
budget checks and slice lifetime apply in either build. Compare
[CPU, allocation traffic and peak RSS](sdd/08-native-read-cost.md#receive-cache-stability)
at the block size and view lifetime your application uses.

HTTP retains the bounded response. With
`Native::Reader.new(binary_string)`, the backing allocation is the entire
immutable input, even if only one field survives. When reading from arbitrary
mutable IO, the decoder fills private storage and isolates later writes.

For a tight scan, bind the column once outside the loop. For example,
`ids = batch.column("id", UInt64)` checks the nominal type once. Each
`ids[i]` decodes the retained little-endian bytes at that row. Use
`column.string_view(i)` for selected slots. For a full scan, use
`column.each_string_view { |bytes| ... }` as in the first example.
Each traversal visits the segments in order. When the reader retains
the Native wire bytes, the scan starts at the first payload of each
segment and reads subsequent short lengths directly from those bytes.
It yields the same read-only slices as indexed access. You can stop
early with `break`, start again or perform indexed lookups inside the
block. For a Map, the key and value scans use the same flattened
order. Both scans yield nothing for an empty lane and raise
`ArgumentError` for a missing lane.
Repeated logical access to a decoded string can allocate a new Crystal
String each time.
Equal byte lengths allow the reader to locate each slot by stride. A
variable-width column also needs an index. Native TCP and TLS use two
bytes per slot when the ends fit, widening to four when required.
The receive buffers, schema and index still allocate even when a
payload is borrowed. See the
[Native read measurements](sdd/08-native-read-cost.md) for the cost of
each path and the limits of the comparison.

Check the expression's output type with `toTypeName(expr)` when changing
server versions. On the tested 27.1 builds, a `multiIf` over string
constants could produce `LowCardinality(String)`, which this SDK cannot
decode. Use `CAST(expr AS String) AS tag` when you want a plain String
lane. The cast runs on the server before transmission.

## Remote services and routing

Use a verified TLS connection for remote services. A Cloud profile uses Native
port 9440 and HTTPS port 8443 by default. Supply the service DNS hostname
without a scheme or port. Load credentials from an authorized source.

```crystal
require "crystal-click/client"

service = CrystalClick::Cloud.new(
  host: ENV["CLICKHOUSE_HOST"],
  user: ENV["CLICKHOUSE_USER"],
  password: ENV["CLICKHOUSE_PASSWORD"],
  database: ENV.fetch("CLICKHOUSE_DATABASE", "default")
)
service.native(pool_size: 4) do |db|
  puts db.scalar("SELECT toUInt64(1)", as: UInt64)
end
service.https.query("SELECT version()") { |batch| p batch.row_count }
```

Both profiles verify the hostname and issuer. Set `ca_file` for a private CA.
The profile supports port overrides for private listeners. When a non-block
`native` client is requested, call `close` after use.

For explicitly configured equivalent Native replicas, construct a client with
`endpoints: [CrystalClick::Endpoint.new("replica-a", 9440),
CrystalClick::Endpoint.new("replica-b", 9440)]` and `tls: true`.
Round-robin routing advances at admission. Ordered routing starts with the
first endpoint. Failover can follow an eligible TCP connection failure before
dispatch. TLS, handshake and dispatched-query failures remain terminal.
Use `proxied: true` behind a load balancer. Node-local inspection requires a
direct, stable server endpoint.

Set `connect_timeout` for the entire DNS and TCP dial across addresses and
routes. `query_timeout` includes checkout on Native. A stopped query without
an attempt never dispatched. An OS lookup can outlive the caller and hold
one of eight shared resolver slots. See [admission and routing](sdd/03-deployment.md#native-admission-and-routing)
for saturation and platform behavior.

## Sessions and writes

A session pins one physical connection to the owning fiber. It retains
temporary tables and supported settings until the session exits. When the
connection is lost, the session fails. Create a new session and rebuild the
required state explicitly.

```crystal
require "crystal-click/client"

CrystalClick::Client.open do |db|
  db.session do |session|
    batch = CrystalClick::Batch.from_rows([{id: 42_u64}])
    session.set(:max_threads, 2)
    session.create_temporary_table("picked", batch.schema)
    receipt = session.insert("picked", batch, ack: :sync)
    raise "insert unconfirmed" unless receipt.confirmed?
    puts session.scalar("SELECT id FROM picked", as: UInt64)
  end
end
```

For a permanent table, send a batch with `db.insert("database.table", batch, ack: :sync)` or map an array
with `db.insert_rows`. A receipt distinguishes `NotSent`, `Rejected`,
`Confirmed` and `Unknown`. Only `confirmed?` establishes a successful
terminal acknowledgement. An unknown write may have been applied.
Reconcile with application-owned evidence before any retry. A query ID is
an observation key and does not provide idempotency.

## Query progress and diagnostics

Use `start` to observe a query while it runs. Snapshots are local and do not
issue SQL. A slow observer can skip updates. The handle preserves the final
outcome and delivered counters.

```crystal
require "crystal-click/client"

CrystalClick::Client.open do |db|
  job = db.start("SELECT count() FROM numbers(1000000)") { |batch| p batch.row_count }
  snapshot = job.snapshot
  until snapshot.terminal?
    snapshot = job.next_snapshot(after: snapshot.sequence, wait: 250.milliseconds)
    p snapshot.read_rows
  end
  outcome = job.await
  puts outcome.phase
end
```

Call `job.cancel` to request a stop, then await the outcome. A callback in
progress must return before the operation can finish. The outcome records the
strongest observed protocol boundary and may contain an error with sensitive
details. Handle synchronous `QueryError` through its `outcome`.

For server evidence, use a separate `db.inspector` block with the
`attempt?` reference from a snapshot or outcome. On a pool with multiple
replicas, passing the original attempt selects the matching direct route. Explicit inspection and
`db.explain` issue separately budgeted diagnostic SQL. Visibility, logging,
sampling and retention can limit the evidence. The SDK cannot establish
cluster-wide identity behind a load balancer. See [query observability](sdd/01-query-observability.md)
for the diagnostic statuses and limits.

```crystal
require "crystal-click/client"

CrystalClick::Client.open do |db|
  sql = "SELECT count() FROM numbers(100000)"
  result = db.query(sql) { |batch| p batch[0][0] }
  if attempt = result.attempt?
    db.inspector(attempt) do |inspector|
      p inspector.history(attempt).status
      p inspector.explain(sql, kind: :plan).status
      p inspector.explain(sql, kind: :pipeline).status
    end
  end
end
```

The history lookup can precede log publication. Keep its status separate
from the query outcome. The two EXPLAIN calls ask for fresh plans. Only
captured profiles describe work measured during the original execution.
When history is `Ambiguous`, retain the events for investigation. Avoid
attributing a terminal event, counters or a recorded plan to this attempt.

## Operational telemetry

Pass a shared telemetry instance to a client or Cloud profile. Without an
exporter it keeps bounded local aggregates. With an exporter, sanitized spans
are offered to a bounded queue on a separate execution context. A full queue
drops spans and increments the drop count. Exporter exceptions are counted.

```crystal
require "crystal-click/client"

telemetry = CrystalClick::Telemetry.new(capacity: 128) do |span|
  STDERR.puts "#{span.kind} #{span.status} #{span.duration.total_seconds}s"
end
begin
  CrystalClick::Client.open(telemetry: telemetry) do |db|
    puts db.scalar("SELECT toUInt64(1)", as: UInt64)
  end
  metrics = telemetry.snapshot
  puts "operations=#{metrics.operations} dropped=#{metrics.export_dropped}"
  puts "unknown Native inserts=#{metrics.insert_count(:native, :unknown)}"
  puts "confirmed input rows=#{metrics.confirmed_insert_rows}"
ensure
  telemetry.close
end
```

The caller owns the telemetry instance. Closing it does not wait for a
blocking exporter. An exporter that never returns retains its dedicated
execution context. SQL, parameter values, credentials, endpoints and raw
exceptions are excluded. IDs are omitted by default. Enable
`include_query_ids: true` only for an authorized exporter. Use snapshot
counters for pool waits, rejections, timeouts, cancellations, and export
errors. Times use the client monotonic clock.

## HTTP and standalone formats

`HTTPClient#query` buffers and validates the complete response before
delivering owned batches. Configure `max_response_bytes` and `max_blocks`
to bound the response. The byte allowance applies independently to the
encoded body and cumulative expanded Native buffers. Both can coexist.
The client opens a socket per exchange and does not
automatically retry or follow redirects. A late exception or invalid terminal
boundary fails the exchange even if the HTTP status was 200. No close is
needed for a shared HTTP client. Use `tls: true` and verified CA settings
for remote endpoints. Typed HTTP parameters travel in the URL. Restrict
access to proxy and server logs or use Native for sensitive values.

```crystal
require "crystal-click/client"

http = CrystalClick::HTTPClient.new(
  host: ENV["CLICKHOUSE_HOST"],
  user: ENV["CLICKHOUSE_USER"],
  password: ENV["CLICKHOUSE_PASSWORD"],
  database: ENV.fetch("CLICKHOUSE_DATABASE", "default"),
  tls: true,
  max_response_bytes: 16_i64 * 1024 * 1024
)
request = CrystalClick::QueryRequest.new(
  "SELECT {id:UInt64} AS id", params: {id: 42_u64}
)
begin
  result = http.query(request) { |batch| puts batch["id"][0] if batch.row_count > 0 }
  puts result.rows
rescue ex : CrystalClick::HTTPError
  STDERR.puts "HTTP phase=#{ex.phase} dispatched=#{ex.dispatched} status=#{ex.status}"
  raise ex
end
```

For `:decode`, inspect `ex.cause` for an unsupported type, a malformed block
or an exceeded limit. Save `ex.query_id` only in authorized diagnostics.
A conflicting chunk trailer invalidates the result before the first callback.
For an INSERT with uncertain delivery, reconcile the write before any retry.

The standalone `crystal-click/formats` loader provides Native readers and
writers over `IO` without a network client or catalog. The
[architecture](sdd/00-crystal-click-sdk.md#standalone-native-io) describes
the supported type profile, ownership and limits. The separate
storage library remains available through `require "crystal-click"`.

## Batch transfers

Start with the narrowest loader for your source and destination. Import
`crystal-click/formats` for files, `crystal-click/client` for a server, and
`crystal-click/storage` for parts or embedded tables. Combine loaders when
crossing those boundaries. [Transfer](../src/crystal-click/internal/transfer.cr) runs
synchronously. It pulls the next batch only after the current sink returns.
Each source is single-use, including after a break or a failed write.

### Read a file with a known schema

Standard RowBinary contains neither names nor types. Keep the exact ordered
schema alongside the file. Specify the expected row count when the producer
knows it. A cut between complete rows otherwise looks like normal EOF.

```crystal
require "crystal-click/formats"

batch = CrystalClick::Batch.new([
  CrystalClick::Column.uint64("id", [7_u64, 8_u64]),
  CrystalClick::Column.nullable_string("tag", ["a\0b", nil] of String?),
])
buffer = IO::Memory.new
CrystalClick::RowBinary::Writer.new(buffer, batch.schema).write(batch)
buffer.rewind
schema = CrystalClick::Schema.new([
  CrystalClick::Field.new("id", CrystalClick::ColumnType::UInt64),
  CrystalClick::Field.new("tag", CrystalClick::ColumnType::NullableString),
])
source = CrystalClick::FileSource.new(buffer, :row_binary, schema: schema,
  batch_rows: 1, expected_rows: 2_u64)
output = IO::Memory.new
report = CrystalClick::Transfer.run(source, CrystalClick::IOSink.new(output))
raise "conversion failed" unless report.success?
raise "wrong row boundaries" unless report.receipts.map(&.position.byte_offset) == [0, 13]
output.rewind
limits = CrystalClick::Native::Limits.new(max_block_bytes: 4096_i64, max_expanded_bytes: 8192_i64)
budget = CrystalClick::Native::AllocationBudget.new(16384_i64)
blocks = CrystalClick::Native::Reader.new(output, limits, allocation_budget: budget).to_a
raise "wrong IDs" unless blocks.map { |block| block["id"][0] } == [7_u64, 8_u64]
raise "lost a NULL" unless blocks.last["tag"][0].nil?

# If the input is already a binary String, pass it directly. This fixture
# makes one snapshot because the preceding example wrote to mutable IO.
frozen_input = output.to_s
first = CrystalClick::Native::Reader.new(frozen_input, limits).read.not_nil!
tag = first["tag"]
raise "unexpected NULL" unless tag.null_map_view.not_nil![0] == 0
view = tag.string_view(0)
raise "wrong bytes" unless view.read_only? && view == Bytes[97, 0, 98]
```

The call to `.to_a` retains both blocks. Each has its own wire and
expanded limit. The shared budget includes conservative allowances for
temporary copies, with no refunds. The separate reader over `frozen_input`
retains the original input and reads only its first block.
On caller-owned IO, a successful `read` leaves the logical cursor just
after that block. Keep using the same IO wrapper if it buffers input.
The reader accepts short reads and needs neither `peek` nor seek. Use
one budget per sequential operation. On a decode error discard the
stream, the reader and its budget. Previously delivered batches remain
valid. Process memory also includes runtime overhead, application
retention, IO and other concurrent work.

For sequential decoding without a report, use
`RowBinary::Reader.new(io, schema, batch_rows: 8192).each`. The
[codec](../src/crystal-click/internal/row_binary.cr) preserves byte strings and ordered
map entries. A malformed row invalidates its entire in-progress batch. The
caller owns open IO, including flush and close. Pass a path to `FileSource`
to have the adapter open it lazily and close it on every exit.

### Export a SELECT without replacing an existing file

Choose a new name in a trusted local directory. The example creates a private
directory, reads the published Native file, then removes the directory.
Use `published?` to decide whether the final name exists from this operation.
Earlier accepted writes alone describe the temporary file.

```crystal
require "crystal-click/client"
require "file_utils"

directory = File.tempname("sdk-export")
Dir.mkdir(directory, 0o700)
begin
  target = File.join(directory, "numbers.native")
  CrystalClick::Client.open do |db|
    request = db.request("SELECT number AS id FROM numbers({n:UInt64}) ORDER BY id",
      params: {n: 7_u64})
    source = CrystalClick::QuerySource.new(db, request)
    result = CrystalClick::BatchFile.write(target, source)
    raise "file unpublished" unless result.published?
    raise "staging cleanup failed" if result.cleanup_error
    raise "missing terminal success" unless source.outcome.try(&.succeeded?)
  end
  ids = [] of UInt64
  CrystalClick::FileSource.new(target, expected_rows: 7_u64).each do |block, at|
    raise "offset mismatch" unless at.source_row_offset == ids.size
    block.row_count.times { |i| ids << block["id"][i].as(UInt64) }
  end
  raise "unexpected result" unless ids == (0_u64...7_u64).to_a
ensure
  FileUtils.rm_rf(directory)
end
```

### Load a table and inspect delivery

This example writes three rows only when `CLICKHOUSE_SDK_INSERT_TABLE` names
an existing, disposable table with a single `id UInt64` column. Set it only
for a table you may change. Each execution appends rows. With a shared Native
client, the streaming SELECT holds one lease while the INSERT takes a second.
For concurrent transfers, separate clients avoid contention for those leases.
An `HTTPClient` can also serve as the INSERT destination.

```crystal
require "crystal-click/client"

if table = ENV["CLICKHOUSE_SDK_INSERT_TABLE"]?
  CrystalClick::Client.open(pool_size: 2) do |db|
    source = CrystalClick::QuerySource.new(db,
      "SELECT number AS id FROM numbers(3) SETTINGS max_threads=1, max_block_size=2")
    sink = CrystalClick::InsertSink.new(db, table, ack: :sync)
    report = CrystalClick::Transfer.run(source, sink)
    report.receipts.each do |attempt|
      puts({attempt.position.source_row_offset, attempt.rows, attempt.receipt.status})
    end
    raise "reconcile the accepted prefix before retrying" unless report.success?
    raise "unexpected count" unless report.accepted_rows == 3
  end
end
```

Inspect `source_error`, `sink_error` and the last receipt on failure. For a
submitted INSERT, `receipt.as(CrystalClick::InsertBatchReceipt).insert`
retains the native or HTTP evidence. A lost reply can leave rows in the
table. Keep the application batch identity and reconcile before any retry.
The [recovery guide](sdd/04-transfers.md#recovery) distinguishes every status.

### Move embedded data into a portable file

Embedded publication supports macOS and Linux with glibc and a compatible
filesystem. This example creates
a fresh table, publishes one part, and exports it as Native. A scan keeps
the table's shared lock while the consumer runs. Finish the scan before
writing back to the same table.

```crystal
require "crystal-click/storage"
require "crystal-click/formats"
require "file_utils"

{% if flag?(:darwin) || (flag?(:linux) && flag?(:gnu)) %}
  directory = File.tempname("sdk-table")
  Dir.mkdir(directory, 0o700)
  begin
    table = CrystalClick::EmbeddedMergeTreeTable.create(File.join(directory, "table"), "pk", "value")
    batch = CrystalClick::Batch.new([
      CrystalClick::Column.uint64("pk", [1_u64, 2_u64]),
      CrystalClick::Column.string("value", ["first", "second"]),
    ])
    receipt = CrystalClick::EmbeddedSink.new(table).accept(batch)
    raise "part publication failed" unless receipt.status.published?
    source = CrystalClick::EmbeddedSource.new(table, batch_rows: 1)
    export = CrystalClick::BatchFile.write(File.join(directory, "data.native"), source)
    raise "file publication failed" unless export.published?
    attempts = export.transfer.not_nil!.receipts
    raise "lost provenance" unless attempts.map(&.position.part_row_offset) == [0, 1]
  ensure
    FileUtils.rm_rf(directory)
  end
{% end %}
```

For immutable Wide or Compact parts, open a selected typed reader and wrap
it in `PartSource`. For a resolved offline table, declare the selected names
and pass `quiescent: true` only when DDL and files stay fixed for the scan.
The [storage contract](sdd/04-transfers.md#storage-sources) lists the six
admitted types and distinguishes size checks from content verification.

## Optional crystal-db adapter

Add the optional driver dependency to the application’s `shard.yml` alongside
CrystalClick. The qualification profile pins the following crystal-db version.

```yaml
dependencies:
  db:
    github: crystal-lang/crystal-db
    version: 0.13.1
```

Run `shards install` and require `crystal-click/db` in the application.
The adapter registers `crystalclick` and `crystalclicks`. The latter
requires verified TLS and defaults to port 9440. Configure credentials
through the application's authorized connection configuration. Avoid logging
connection URLs containing credentials.

```crystal
require "crystal-click/db"

DB.open("crystalclick://localhost:9000/default?max_pool_size=4") do |db|
  puts db.scalar("SELECT count() FROM numbers(10)")
end
```

The adapter buffers unprepared SELECT results. Integers must fit Int64.
For explicit writes, call `connection.as(CrystalClick::DBConnection).insert`
inside `db.using_connection` and inspect the returned receipt. Use the
Native client for streaming, typed parameters, pinned sessions and diagnostics.
See the [reference probes](sdd/02-reference-probes.md) for the qualified environments.
