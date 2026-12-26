# CrystalClick SDK guide

CrystalClick provides a Native client, a bounded HTTP client and standalone
format readers and writers for ClickHouse. Start with the [SDK architecture](sdd/00-crystal-click-sdk.md)
for the data contract and [deployment profiles](sdd/03-deployment.md) for
transport limits. The [query observability guide](sdd/01-query-observability.md)
explains the separate local, live and historical views.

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

## Operational telemetry

Pass a shared telemetry instance to a client or Cloud profile. Without an
exporter it keeps bounded local aggregates. With an exporter, sanitized spans
are offered to a bounded queue on a separate execution context. A full queue
drops spans and increments the drop count. Exporter exceptions are counted.

```crystal
require "crystal-click/client"

telemetry = CrystalClick::Telemetry.new(capacity: 128) do |span|
  puts "#{span.kind} #{span.status} #{span.duration.total_seconds}s"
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
to bound the response. The client opens a socket per exchange and does not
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
result = http.query(request) { |batch| puts batch["id"][0] if batch.row_count > 0 }
puts result.rows
```

The standalone `crystal-click/formats` loader provides Native readers and
writers over `IO` without a network client or catalog. The
[architecture](sdd/00-crystal-click-sdk.md#standalone-native-io) describes
the supported type profile, ownership and limits. The separate
storage library remains available through `require "crystal-click"`.

## Optional crystal-db adapter

Install crystal-db in the application and require `crystal-click/db`.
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
