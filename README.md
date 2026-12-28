# CrystalClick

CrystalClick connects Crystal applications to ClickHouse and works with
MergeTree data on disk. Stream SELECT results as columnar batches, bind typed
values, write with explicit delivery receipts, or read an immutable local
catalog. The storage APIs also build standalone parts and maintain a small
Crystal-owned embedded table.

**0.10.1** · [Release notes](CHANGELOG.md#0101) ·
[SDK guide](https://skuznetsov.github.io/crystal-click/guides/getting-started.html) ·
[Documentation and API reference](https://skuznetsov.github.io/crystal-click/)

[Install](#run-your-first-query) · [SELECT](#native-select) · [Progress](#progress-and-cancellation) · [Inspector](#inspect-a-query) · [INSERT](#native-insert) · [TLS](#remote-connections) · [Native IO](#standalone-native-streams) · [Transfers](#batch-transfers) · [Storage](#offline-storage) · [MergeTree benchmark](docs/mergetree-benchmark.md) · [By type](docs/mergetree-types.md)

## Run your first query

You need Crystal 1.21 or newer, Shards, and a reachable ClickHouse Native
listener. This example connects to `127.0.0.1:9000` as the passwordless
`default` user. If your server requires a password, use the verified TLS
configuration in [Remote connections](#remote-connections).

For a new application, run `crystal init app ch_demo` and `cd ch_demo`.
Add the following dependency to your application's `shard.yml`.

```yaml
dependencies:
  crystal-click:
    github: skuznetsov/crystal-click
    version: 0.10.1
```

Then install it from the application directory.

```sh
shards install
```

Save this as `first_query.cr` in the same directory.

```crystal
require "crystal-click/client"

CrystalClick::Client.open(host: "127.0.0.1", port: 9000) do |db|
  count = db.scalar("SELECT count() FROM numbers(10)", as: UInt64)
  puts count
end
```

```sh
crystal run first_query.cr
```

The expected output is `10`. The block form closes the connection pool on
exit, including when the query raises. Commit your application's
`shard.lock` and use `shards install --frozen` for repeatable builds.

## Choose an entry point

Use `crystal-click` with a hyphen for both the dependency and the import.
For example, `require "crystal-click/client"` loads the client and its
dependencies. The Crystal namespace is `CrystalClick`.

| Require | Use it for |
| --- | --- |
| `crystal-click/client` | Native TCP/TLS queries, inserts, sessions, HTTP/HTTPS, diagnostics and transfers |
| `crystal-click/formats` | Standalone Native and RowBinary streams without a server |
| `crystal-click/core` | Owned batches and columns |
| `crystal-click/storage` | Storage plus batch sources and sinks for transfers |
| `crystal-click` | Original storage API for offline catalogs, MergeTree parts and embedded tables |
| `crystal-click/db` | Optional crystal-db adapter when the application's `db` shard is installed |

Upgrading from 0.10.0? All six imports above stay the same. The legacy
file `src/crystal_click.cr` still forwards relative imports from a checkout
to `src/crystal-click.cr`. If you loaded individual files from the old
`src/crystal_click/` directory, switch to the public import for that feature.
Files under `src/crystal-click/internal/` may change between releases.

The SDK supports [22 type shapes](docs/sdd/00-crystal-click-sdk.md#s3-type-profile)
and uncompressed Native payloads. Check that list before mapping an existing
schema. Storage has separate [type and codec profiles](docs/storage-reference.md#read-and-write-profiles).

Use the narrow require for your application. The storage library links system
`libzstd` and uses platform-specific filesystem facilities for part
publication. See [platform qualification](docs/sdd/07-platform-qualification.md)
for supported environments and the tested compiler and filesystem profiles.

## Native SELECT

`query` yields owned columnar batches and returns the final query outcome.
The client streams batches as the server sends them, so a slow callback
applies backpressure. This example prints three numbers.

```crystal
require "crystal-click/client"

CrystalClick::Client.open do |db|
  outcome = db.query("SELECT number AS id FROM numbers(3)") do |batch|
    ids = batch.column("id", UInt64)
    batch.row_count.times { |i| puts ids[i] }
  end
  puts "Delivered #{outcome.delivered_rows} rows"
end
```

Use `query_rows` for dynamic row access, `query_columns` for the columnar
batch, and `query(sql, as: RecordType)` for checked record mapping.
`scalar` requires exactly one column and one row of the requested type.
Synchronous failures raise `CrystalClick::QueryError` with an outcome and
cause. A callback may already have received a prefix when a later failure
occurs.

### Typed requests and results

Bind application values using ClickHouse placeholders and a Crystal named
tuple. The SQL and values travel separately. Placeholders bind values, so
choose identifiers from a trusted allowlist when constructing SQL.

```crystal
require "crystal-click/client"

record Hit, id : UInt64, label : String

CrystalClick::Client.open do |db|
  request = db.request(
    "SELECT number AS id, {label:String} AS label FROM numbers(3) WHERE number >= {min:UInt64}",
    params: {label: "O'Brien", min: 1_u64}
  )
  db.query(request, as: Hit) { |hit| puts "#{hit.id} #{hit.label}" }
end
```

Each call to `query`, `query_rows`, `query_columns` or `scalar` executes
the request anew. Record fields must match the result names and types,
including nullability. See the [typed request and delivery rules](docs/sdd/00-crystal-click-sdk.md#typed-requests-and-delivery)
for supported types and mapping limits.

### Progress and cancellation

Use `start` when the caller needs a handle while a query runs. Snapshots
are local observations and can skip intermediate updates.

```crystal
require "crystal-click/client"

CrystalClick::Client.open do |db|
  job = db.start("SELECT count() FROM numbers(1000000)") do |batch|
    batch.row_count.times { |i| puts batch[0][i] }
  end
  snapshot = job.snapshot
  until snapshot.terminal?
    job.cancel if snapshot.elapsed > 10.seconds
    snapshot = job.next_snapshot(after: snapshot.sequence, wait: 1.second)
    STDERR.puts "Read rows: #{snapshot.read_rows}" if snapshot.read_rows
  end
  outcome = job.await
  raise CrystalClick::QueryError.new(outcome) unless outcome.succeeded?
end
```

Cancellation requests a stop. Await the outcome to inspect the final
boundary, stop reason and whether cancellation was sent. A callback must
return before the operation can finish. See [query observability](docs/sdd/01-query-observability.md).

### Inspect a query

An Inspector uses a separate connection to a direct, stable server endpoint.
It can observe a running query by its attempt reference and read logged
evidence after completion. Logs may be delayed or disabled.

```crystal
require "crystal-click/client"

CrystalClick::Client.open(host: "127.0.0.1") do |db|
  db.inspector do |inspector|
    request = db.request("SELECT count() FROM numbers({n:UInt64})", params: {n: 1000_u64})
    measured = inspector.capture(request, plan: :best_effort, processors: :best_effort, metrics: :best_effort)
    job = db.start(measured) { |batch| p batch.row_count }
    result = job.await
    raise CrystalClick::QueryError.new(result) unless result.succeeded?
    profile = inspector.profile(result.attempt?.not_nil!)
    p profile.history.status, profile.recorded_plan.status
    plan = db.explain(request, kind: :plan, format: :json)
    p plan.status
  end
end
```

A fresh EXPLAIN issues separate SQL. Inspection can be incomplete when
logging, privileges or retention prevent access. The local query outcome
remains available independently. The [observability guide](docs/sdd/01-query-observability.md)
explains capture modes and server evidence.

## Native INSERT

Create a target table on a server where your account has the appropriate
permissions. For example, in a ClickHouse SQL client run

```sql
CREATE TABLE events (id UInt64, label String) ENGINE = MergeTree ORDER BY id
```

Send records with an explicit synchronous acknowledgement policy.

```crystal
require "crystal-click/client"

record Event, id : UInt64, label : String

CrystalClick::Client.open do |db|
  receipt = db.insert_rows("events", [Event.new(1_u64, "one"), Event.new(2_u64, "two")], ack: :sync)
  if receipt.unknown?
    raise "Insert outcome unknown. Reconcile the destination before retrying."
  end
  raise "Insert failed: #{receipt.status}" unless receipt.confirmed?
  puts "Confirmed #{receipt.rows} rows"
end
```

`db.insert` accepts a `Batch`, `db.insert_columns` accepts columns and
`db.insert_batches` sends ordered blocks under one query ID. Omitted columns
use server defaults. Use simple table names or `database.table`.

| Receipt | Meaning |
| --- | --- |
| `NotSent` | The request could not have been dispatched |
| `Rejected` | The server refused the request before upload |
| `Confirmed` | The server sent the final successful acknowledgement |
| `Unknown` | The write may have been applied in whole or in part |

The client never automatically retries a dispatched write. A query ID is
an observation key and does not establish idempotency. Reconcile an unknown
outcome with application-owned evidence before retrying. Buffered inserts
return tickets that may share a group receipt. Inspect every distinct ticket
after closing the buffer. See [write and acknowledgement rules](docs/sdd/00-crystal-click-sdk.md#writes-and-acknowledgement).

## Remote connections

For a remote server, enable TLS and supply credentials through your
application's authorized configuration. Hostname and issuer verification
are enabled. Use `ca_file:` for a private CA. Native defaults to port 9440
with TLS and 9000 without it. A nonempty password requires TLS.

```crystal
require "crystal-click/client"

CrystalClick::Client.open(
  host: ENV["CLICKHOUSE_HOST"],
  user: ENV["CLICKHOUSE_USER"],
  password: ENV["CLICKHOUSE_PASSWORD"],
  database: ENV.fetch("CLICKHOUSE_DATABASE", "default"),
  tls: true,
  pool_size: 4,
  checkout_timeout: 2.seconds
) do |db|
  puts db.scalar("SELECT count() FROM numbers(10)", as: UInt64)
  p db.pool_stats
end
```

For a service hostname, `CrystalClick::Cloud.new` supplies Native TLS and
HTTPS profiles with default ports 9440 and 8443. Its `native` block closes the
pool, and `https` returns a bounded HTTP client. Configure equivalent Native
replicas with `endpoints:` and choose round-robin or ordered routing.
Eligible connection failures before dispatch can select another route.
A TLS, handshake or dispatched-query failure is terminal. Use `proxied: true`
behind a load balancer, where node-local inspection cannot establish identity.

Use `db.session` to pin a connection for temporary tables or settings.
A lost connection ends the session, and the caller must rebuild its state.
The [SDK guide](docs/sdk-guide.md#sessions-and-writes) includes a temporary
table example. See [deployment profiles](docs/sdd/03-deployment.md) for
timeouts, pool limits, routing, HTTP, telemetry and the optional crystal-db
adapter.

## Standalone Native streams

The format API reads and writes uncompressed ClickHouse Native blocks over
Crystal `IO`. Keep one reader or writer for each stream and preserve the
ordered schema across blocks. The caller owns and closes the IO.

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
  p block["score"][1] # nil
  p block[0][2]       # 3
end
```

Array offsets are cumulative ends. A null flag of 1 hides a physical value,
so the flag and value buffers have equal lengths. Reader limits bound block
shape and allocation. A reader returns `nil` at clean EOF and raises on
invalid or truncated input. See the [format contract](docs/sdd/00-crystal-click-sdk.md#standalone-native-io)
for the admitted type shapes and limits.

The [SDK guide](docs/sdk-guide.md#keep-a-slice-without-copying-its-payload)
covers read-only byte views and their lifetimes. A small retained view can
keep a larger allocation alive. Copy with `.dup` when a small field must
outlive the batch without retaining its backing storage.

## Batch transfers

Export a query to a new file without publishing a partial result on failure.

```crystal
require "crystal-click/client"

CrystalClick::Client.open do |db|
  source = CrystalClick::QuerySource.new(db, "SELECT number AS id FROM numbers(7) ORDER BY id")
  result = CrystalClick::BatchFile.write("numbers.native", source)
  raise "Export failed" unless result.published?
  puts result.transfer.not_nil!.accepted_rows
end
```

`FileSource` and `InsertSink` connect files to synchronous Native or HTTP
inserts. RowBinary is headerless and requires the ordered schema. Storage
sources and sinks are available through `crystal-click/storage`. A late
failure preserves earlier receipts, so reconcile uncertain writes before
retrying. See [transfer recipes](docs/sdk-guide.md#batch-transfers) and
[recovery semantics](docs/sdd/04-transfers.md).

## Offline storage

Open a quiescent, immutable local copy of a single-disk ClickHouse Atomic
data root containing `metadata/` and `store/`. Catalog access does not
connect to a server or provide a server-consistent snapshot.

```crystal
require "crystal-click/storage"

catalog = CrystalClick::OfflineCatalog.open("/path/to/immutable/clickhouse-data-root")
table = catalog["analytics"]["metrics"]
table.scan_uint64_pk_candidates(["pk", "metric"], lower_bound: 100_u64, upper_bound: 200_u64) do |batch|
  keys = batch.values_for("pk")
  values = batch.values_for("metric")
  keys.each_with_index do |key, i|
    puts "#{key}\t#{values[i]}" if 100_u64 <= key && key <= 200_u64
  end
end
```

This example assumes `pk` is the UInt64 primary key and `metric` is a
UInt64 column. The scan yields candidate granules, so apply the exact
predicate in the callback. Scan slices are borrowed for the callback
duration. Use `scan_typed_window` for a bounded row window, or
`scan_typed_parallel` for qualified parallel profiles.

`WidePartWriter` and `CompactPartWriter` publish standalone parts to a new
destination. Keep output outside a live ClickHouse data root and manage
attachment separately. `EmbeddedMergeTreeTable` owns a separate local
directory and supports insertion, adjacent-part merge, reopening and scans
for its bounded schemas. Its locking and commit markers provide
process-level coordination with cooperating callers.

For sorted `UInt64` keys and binary `String` values, `insert_stream` writes
incremental rows and `merge_parts` merges 2–16 adjacent runs while existing
readers keep their source parts. The [streaming merge guide](docs/mergetree-wide-merge.md)
covers limits, verification, the 8 GB memory test and comparisons with
ClickHouse 27.1 on three hosts.

Start with the [storage guide](docs/library-guide.md) for catalog and table
workflows. The [storage reference](docs/storage-reference.md) details
supported type, mark and codec profiles, parallel scans, materialized views,
projections and publication limits. The [examples guide](examples/README.md)
lists complete programs and their arguments.

The [MergeTree type matrix](docs/mergetree-types.md) compares 120 SQL types
and compositions on Wide and Compact parts with ClickHouse 26.12 and 27.1
testing. It includes the measured reader paths, p50/p95 timings, throughput,
Crystal allocations and reproduction commands.

The [Wide and RowBinary study](docs/mergetree-wide-rowbinary.md) compares
two CrystalClick builds on the same numeric columns and measures ClickHouse's
formatter separately from the storage reader and the complete HTTP query.

The [Wide numeric buffer guide](docs/mergetree-wide-direct.md) shows how to
read into a reusable `Slice(T)` on the development branch. It compares
independent arrays and caller-owned memory, including allocations, GC and
the cost of opening a part. The [ownership study](docs/mergetree-wide-ownership.md)
shows how to keep independent arrays while reusing the RowBinary sink. It
also compares both readers with preallocated output on the same Wide mark.

[Inside a Wide readRows call](docs/mergetree-wide-phases.md) separates
LZ4, CityHash, allocation requests, copies and stream setup for one
65,536-row UInt64 mark. It shows how the result changes when the timer
includes reader preparation on Linux x86-64 and macOS arm64.
The [follow-up measurements](docs/mergetree-wide-first-use.md) compare
WidePart open times for ten numeric types, verify MarkCache hits and
misses, and test two LZ4 changes inside the 27.1 C++ reader.

For repeated reads of one direct numeric column in an immutable offline
part, [reuse a checked WidePart](docs/mergetree-wide-reuse.md) within a
block. The reader keeps the marks and a read-only mapping, checks the
source before each range and verifies every compressed frame it reads.
The [ClickHouse 27.1 comparison](docs/mergetree-wide-warm.md) measures
both a new C++ reader with a verified MarkCache hit and repeated calls
on the same C++ reader. The [follow-up on EPYC, M2 Max and Graviton5](docs/mergetree-wide-hot.md)
compares both retained readers after adding bounded frame reuse. It
separates warmed reads from the cost of filling the cache. The
[parallel reader study](docs/mergetree-wide-scale.md) measures throughput
with one part writer, compares the two physical layouts for the same
UInt64 values and includes a writer-free baseline on each host. The
[Wide packing study](docs/mergetree-wide-pack.md) compares full writes
and parallel reads on parts produced by both SDK versions and ClickHouse
27.1, including an incompressible control.

The [nested-column benchmark](docs/mergetree-benchmark.md) compares CrystalClick
with ClickHouse’s C++ `readRows` on the same Compact parts. It includes raw
timings, build commands and separate results for reading and RowBinary
serialization on macOS arm64 and [Linux x86-64](docs/mergetree-benchmark-linux.md).

## Build from source

The checkout requires Crystal 1.21 or newer, GNU Make and a linkable system
`libzstd`. Clone the repository and build the examples from its root.

```sh
git clone https://github.com/skuznetsov/crystal-click.git
cd crystal-click
make help
make example-write_w15_decimal_part
tmp_root="$(mktemp -d)"
build/examples/write_w15_decimal_part "$tmp_root/decimal-part"
```

The example writes a standalone UInt64 key and Decimal32(2) payload and
reads the scaled integers back. Every writer destination must be unused.
For a Crystal-owned table, build and run
`make example-embedded_merge_tree_table` followed by
`build/examples/embedded_merge_tree_table "$tmp_root/table"`.

Use `make examples` to build all top-level examples. Select a separate
output directory with `make examples BUILD_DIR=build/release CRYSTAL_FLAGS=--release`.
The optional [offline TUI](examples/README.md) needs `crystal_tui/src` on
`CRYSTAL_PATH` and builds separately with `make tui`. The examples guide
also covers the macOS linker workaround for an Xcode TAPI error.

Run a focused catalog test with `crystal spec spec/offline_catalog_spec.cr`.
The full suite also requires [qualified ClickHouse captures](docs/COMPACT_JSON_READER_FRONTIER.md),
including the fixture selected by `CRYSTAL_CLICK_W263_EVIDENCE_ROOT`. Build the
offline guides and both searchable API references with

```sh
python3 -B scripts/build_sdk_docs.py
```

Open `build/sdk-docs/index.html`. To include the optional crystal-db adapter,
add `--db-src /path/to/db/src` to the command. See [site maintenance](docs/site.md)
for the build checks and GitHub Pages layout. See [project status](docs/PROJECT_STATUS.md)
for qualification and remaining compatibility work, and
[ClickHouse format references](docs/CLICKHOUSE_REFERENCE.md) for upstream
format anchors.

## License

CrystalClick is licensed under the [Apache License 2.0](LICENSE).
