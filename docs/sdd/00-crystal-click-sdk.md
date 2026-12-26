# CrystalClick SDK architecture

**Status · S2 admitted, 2026-12-26.** [Native SELECT](#native-select-over-tcp-and-tls)
adds one TCP/TLS connection and a [local query handle](01-query-observability.md)
to [S1 standalone Native IO](#standalone-native-io). The storage baseline
is [`040ae91`](https://github.com/skuznetsov/crystal-click/tree/040ae911b829af9c66ec2db0095f7b2d3cdb34da).
Existing storage contracts still govern their callers.

**Next · S3.** Bind typed parameters and widen the result type matrix with
exact scalar, row and record mappings. Independent query inspection and
execution analysis remain in S4.

## What a user should be able to do

Start with arbitrary SQL or a Crystal record. Move one hot path to columns
without changing parameter binding, loss rules, error handling or diagnostics.
Feed the same batch consumer from a server, a file, an immutable part scan or
a Crystal-owned table. Keep each source's authority and execution semantics
visible. A SQL engine, an ORM and management of a live server's part directories
are outside this SDK.

Three choices drive the architecture.

| Pressure | Decision | Counterexample that would invalidate the alternative |
| --- | --- | --- |
| Friendly records and high-rate ingestion | Map records at the edge of a columnar batch. Keep a direct column path. | A batch of numeric columns that requires a `BinaryValue` or a hash per cell defeats the direct path. |
| Reuse an advanced storage library | Share nominal types, validation and column access. Bind each physical layout explicitly. | Array sizes `[2,2]` in storage become offsets `[2,4]` in ordinary Native. Reinterpreting those words loses the second row. |
| Observe a heavy query without changing its outcome | One owner drives the request. A handle publishes local state. A separate, optional inspector reads server evidence. | A poll queued behind its own query in a one-connection pool cannot report the query while it runs. |

## Dependency direction

Arrows mean “depends on”. The narrow loaders for `core`, Native `formats` and
the S2 subset of `client` are implemented. The graph includes future modules.
Keep the existing `CrystalClick` namespace. Use `CrystalClick::Client` as the
network facade so consumers need no new global constants.

```text
crystal-click/db        -> client + crystal-db                 optional adapter
crystal-click/client    -> execution + mapping + transports
  execution             -> request, attempt, batch, observation contracts
  Native TCP/TLS        -> packet state machine + Native format + compression
  HTTP/HTTPS            -> HTTP response state machine + selected format
  inspector             -> bounded diagnostic executor + observation contracts
crystal-click/formats   -> Native / RowBinary over IO -> core
crystal-click/storage   -> existing readers and writers + batch adapters -> core
  embedded              -> existing table and publication rules -> storage
core                    -> schema, columns, ownership, budgets, errors
```

The executor takes transport implementations as dependencies. It never calls
the inspector to decide success. Diagnostic requests bypass automatic
inspection, recursion and application retries. Storage has no transport
dependency. Formats need neither sockets nor a catalog. Add narrow requires
before moving owners. Preserve the [public loader](../../src/crystal-click.cr)
and the [umbrella require order](../../src/crystal_click.cr) for existing users.
Keep `crystal-db` optional and leave native library requirements explicit for
each build profile. Prove isolation in small consumer programs, including a
combined import in either order.

## Existing owners and boundaries

| Baseline owner | Reuse and limit |
| --- | --- |
| [BinaryDataType](../../src/crystal_click/binary_data_type.cr), [canonical parser](../../src/crystal_click/binary_recursive_data_type_name_reader.cr), [binary descriptors](../../src/crystal_click/binary_data_type_codec.cr) | Preserve nominal parameters and bounded parsing. Default Native names are textual. Binary headers require an explicit profile. An unrecognized spelling is unsupported until qualified. |
| [BinaryValue](../../src/crystal_click/binary_value.cr), [value codec](../../src/crystal_click/binary_value_codec.cr), [bulk encoder](../../src/crystal_click/binary_bulk_encoder.cr) | Reuse exact scalar semantics, ordered map pairs and reference values. Keep scalar envelopes, row encodings, physical role streams and Native column encodings separate. |
| [Codec budget](../../src/crystal_click/binary_codec_budget.cr), [compressed frames](../../src/crystal_click/compressed_block.cr) | Share bounds and qualified checksum, LZ4 and ZSTD primitives. A storage frame reader assumes a bounded byte span. A socket adapter must handle short reads, frame boundaries, revision and packet context. |
| [WidePartTableBatch](../../src/crystal_click/wide_part_table/wide_part_table_batch.cr), [CompactColumnarView](../../src/crystal_click/compact_columnar_view.cr) | The first borrows arrays during a callback. The second retains a mark and occurrence span. Neither is the universal wire representation. |
| [TypedPartTable](../../src/crystal_click/typed_part_table.cr), [OfflineTable](../../src/crystal_click/offline_table.cr) | Adapt validated scans over explicit parts or a quiescent resolved catalog. Retain part, mark and source offset provenance. Candidate key pruning still requires a row predicate. |
| [EmbeddedMergeTreeTable](../../src/crystal_click/embedded_merge_tree_table.cr) | Keep the existing UInt64 key and constrained String or JSON payload, locks, commit markers and Darwin publication boundary. No general SQL or server durability claim. |

## Shared data contract

A `BatchSource` delivers finite batches with an ordered `Schema`. A `BatchSink`
validates a compatible schema before consuming a batch. An adapter declares
whether the source is single-pass, which fields it can expose and what counts
as completion. Opening a stream implicitly a second time must never repeat SQL.
A transfer reports source failure, accepted batches and destination receipts
separately. It cannot promise atomic movement across systems.

- **Schema.** Preserve field ordinal, name, nominal type tree and parameters.
  A column has one logical value per row. Reject inconsistent lengths and
  schema changes midstream. Allow access by position for repeated names.
  Name lookup must report ambiguity. Bind records once using explicit aliases
  or exact names. Check missing, extra, duplicate, nullable and incompatible
  fields before exposing data. Crystal macros specialize local mappings.
  Runtime metadata validates the actual result. An empty stream with no header
  carries unknown schema. A strict schema check must report it as unavailable.
- **Columns.** Specify the visible row interval and child ranges. Preserve
  fixed-width values, raw string bytes, null maps, ordered tuple fields,
  repeated map keys and dictionary scope. Check monotone offsets, overflow
  and child counts. Validate physical slots under NULL and ignore their value
  logically. Explicit conversions govern invalid text, rounding, time zones,
  Decimal scale, narrowing and duplicate-key collapse. Keep counts and
  aggregate states distinct. Versioned opaque states need their own profile.
- **Lifetimes.** Ordinary returned rows and retained batches own their data.
  Explicit `each_view` grants callback-scoped column access. Child views share
  the lease. `retain` pins an immutable owner or copies before scope exit.
  Invalidate checked views on break, exception and cancellation. A raw Crystal
  `Slice` can escape a block, so expose it only through an explicitly borrowed
  low-level API with documented lifetime. No borrowed payload crosses a fiber
  queue, retry buffer or telemetry boundary. Start adapters with a copy where
  alias safety is unproven.
- **Limits.** Charge actual schema work, nesting, elements, compressed and
  expanded bytes before allocation. Bound live batches, queue bytes, retained
  buffers and pending inserts separately. Use checked integer arithmetic.
  Streaming recycles released capacity. A per-query work ceiling is a separate
  option. Logical codec limits alone cannot bound process RSS.

Compatibility is a matrix keyed by source or sink, direction, server build
and negotiated revision where relevant, format settings, serialization,
type tree and access mode. Publish supported cells with tests. Reject unknown
combinations explicitly before yielding the affected block. Discard a network
connection whose remaining framing cannot be validated. Never guess a new
encoding from the values seen so far.

## Standalone Native IO

The [core loader](../../src/crystal-click/core.cr) exposes [owned batches](../../src/crystal_click/batch.cr).
The [formats loader](../../src/crystal-click/formats.cr) adds
[`Native::Reader`](../../src/crystal_click/native/reader.cr) and
[`Native::Writer`](../../src/crystal_click/native/writer.cr) under `CrystalClick`.
Both accept `(io : IO, limits : Native::Limits = Native::Limits.new)`.
See the [runnable example](../../README.md#standalone-native-streams).

**Wire profile.** Concatenate uncompressed standalone blocks. Each starts
with column and row counts, then repeats a byte-length-prefixed name,
byte-length-prefixed canonical text type and its data for each column.
Counts and lengths use minimal VarUInt within nonnegative Int32 range.
S1 binds exactly three nominal shapes with `ColumnType`. This keeps the
storage descriptor graph out of the IO build. Widening requires an explicit
binding and fixtures for each added type.

| Type and factory | Physical representation | `column[row]` |
| --- | --- | --- |
| `UInt8` · `Column.uint8(name, values)` | One byte per row | `UInt8` |
| `Array(UInt8)` · `Column.array_uint8(name, offsets, values)` | Nondecreasing little-endian UInt64 ends from an implicit zero, followed by flattened bytes. The final end equals the byte count. Equal ends encode empty arrays. | Detached `Bytes` |
| `Nullable(UInt8)` · `Column.nullable_uint8(name, null_map, values)` | One flag (0 or 1) per row, then one byte per row, including a physical slot under each NULL | `nil` for flag 1, otherwise `UInt8` |

**Ownership and streaming.** `Batch.new(columns)` checks row counts. Inputs,
physical buffer accessors and array cells are detached copies. Use
`batch[ordinal]` for repeated names. Missing and ambiguous names raise
`KeyError`. Keep one owner per stream. `read` and `each` consume from the
current position. A break leaves the next block available. `write(batch)`
appends one block. The caller manages flushing and closing.

- The first complete block fixes the ordered schema for that reader or
  writer. Until then `schema` is `nil`. Clean EOF before a new block returns
  `nil`. A zero-row block with at least one column retains its schema.
  Zero-column blocks, including a TCP terminator, are outside this profile.
- [Limits](../../src/crystal_click/native/limits.cr) default to 1,024 columns,
  1,048,576 rows, 65,536 bytes per name, 16,777,216 flattened array elements
  across all columns and 64 MiB of encoded bytes including headers per block.
  Validate sizes before allocating each buffer. Check the last offset as
  UInt64 before narrowing. Temporary copies and user-retained batches consume
  additional memory. There is no stream-wide work or process memory cap.
- Schema or budget rejection during writer preflight emits zero bytes.
  After a sink failure the prefix may already be visible. Retire the writer.
  A read failure publishes no part of that block and retires the reader.
  Earlier batches stay valid. Unsupported type names raise
  `UnsupportedFormatError`, malformed data raises `Native::FormatError`,
  and `Native::LimitError` is a subtype for exhausted budgets. Other IO
  failures propagate to the caller.

**Excluded.** No negotiation, block info, custom serialization flags, binary
type headers, compressed frames, borrowed views or part adapters. The caller
selects the input profile. Arbitrary bytes cannot reliably identify it.

## Native SELECT over TCP and TLS

The [client loader](../../src/crystal-click/client.cr) adds Crystal sockets,
OpenSSL and UUIDs to `formats`. The [example](../../README.md#native-select)
uses the public [Client](../../src/crystal_click/client.cr) and
[QueryHandle](../../src/crystal_click/query_handle.cr). No storage or DB
adapter import is required.

**Endpoint.** Pass named arguments for `host`, `port`, `database`, `user`,
`password`, `tls` and an optional `ca_file`. Defaults are localhost, port
9000 (9440 with TLS), database and user `default`, empty password and TCP.
A password requires TLS. TLS validates the peer chain and the requested
DNS name or IP address. A failed handshake ends the attempt without sending
SQL or falling back to TCP. The [socket API](https://crystal-lang.org/api/1.22.0/OpenSSL/SSL/Socket/Client.html)
uses the supplied host for verification. A custom CA can be supplied for
a private endpoint.

**Exchange.** The [protocol](../../src/crystal_click/native/protocol.cr)
advertises revision 54429 and requires a server advertising at least that
revision. Keep the server's own revision in the attempt. Encode with the
client revision throughout. See the pinned [revision gates](https://github.com/ClickHouse/ClickHouse/blob/0ca8150d9b1d0886edb2e3b4ab65eebb768d0357/src/Core/ProtocolDefines.h)
and [TCP handler](https://github.com/ClickHouse/ClickHouse/blob/0ca8150d9b1d0886edb2e3b4ab65eebb768d0357/src/Server/TCPHandler.cpp).

- Exchange Hello before assigning a query ID. Send one initial Query,
  ClientInfo, string settings, Complete stage, uncompressed SQL and the
  empty external Data terminator. The API accepts trusted SQL up to 1 MiB
  beginning with SELECT. It requests `readonly=2` and `send_logs_level=none`.
  The prefix check is an API guard. Enforce privileges at the server and
  account for [settings constraints](https://clickhouse.com/docs/operations/settings/permissions-for-queries).
- Read an empty table name and BlockInfo before the S1 column layout. Empty
  headers preserve schema. Only nonempty Data reaches the consumer. A 0/0
  block marks the data boundary. Read through EndOfStream or Exception.
  Keep ProfileInfo, Totals and Extremes separate. Reduce the five negotiated
  Progress counters. A later Exception preserves partial delivery.
- Enforce `Native::Limits` separately per block, a 64 KiB limit per control
  string and eight nested server errors. Invalid flags, incomplete frames,
  schema drift, unsupported columns and unexpected packets retire the
  connection. Custom serialization flags, ProfileEvents, server Log packets,
  compressed frames, parameters, external tables and writes are outside S2.

**Lifetime.** `Client.open` closes on scope exit. `Client.new` requires
`close`. One lease serializes exchanges. The defaults are 5 seconds for DNS
and connection establishment, 30 seconds per IO wait, 60 seconds per query
from submission and 2 seconds for cleanup. All four timeout arguments take
positive `Time::Span` values. A timer interrupts stalled IO by closing the
raw transport. During DNS and connect the underlying socket constructor
has its own timeouts. A running callback must return cooperatively.

Use `start(sql)` for a handle or `query(sql)` to consume inline and obtain
a `QueryOutcome`. The latter raises `QueryError` on a failed or stopped
outcome and supports a nonlocal `break`. There is no retry. Reuse requires
successful delivery through EndOfStream. Stop, break, error and uncertain
framing all retire the socket, including a cancellation that drained cleanly.
See [local state and boundaries](01-query-observability.md#s2-local-api)
and the [server matrix](02-reference-probes.md#native-client).

## Type coverage after S2

Each family needs independent read, write and mapping tests. These are
targets for the matrix, with no implied support from a part-reader profile.

| Family | First discriminating case |
| --- | --- |
| Signed and unsigned integers through 256 bits, Float32/64, BFloat16, Bool | Maximum unsigned value, signed minimum, NaN payload and invalid Bool byte. Never route exact values through Float64. |
| Decimal, Date/Date32, DateTime/DateTime64, Time/Time64 | Preserve raw coefficients, scales, ticks and zone metadata across a daylight-saving transition. |
| String, FixedString, UUID, IPv4/6, Enum | Embedded zeroes, invalid UTF-8, byte order and unknown labels. |
| Nullable, Array, Tuple, Map, Nested | Empty and ragged arrays, nonzero NULL placeholders, named children and repeated keys in order. |
| LowCardinality | Dictionary changes across blocks, invalid indices and explicit materialization. Storage dictionary scope cannot be assumed on a socket. |
| JSON, Dynamic, Variant, Geo, QBit, aggregate states | Distinguish missing paths, NULLs, alternatives, dimensions and version-specific state layouts. Refuse unqualified representations. |

## Client contract

The typed API below is proposed for later slices. The S2 methods accept SQL strings and deliver batches.

```crystal
require "crystal-click/client"

record Hit, id : UInt64, label : String
CrystalClick::Client.open(ENV["CLICKHOUSE_URL"]) do |db|
  q = db.request("SELECT id, label FROM hits WHERE id > {min:UInt64}",
    params: {min: 10_u64})
  db.query(q, as: Hit) { |hit| puts hit.label }
  # A separate invocation executes the request again.
  db.query_columns(q) { |batch| consume(batch.column("id", UInt64)) }
end
```

The transport yields an ordered stream of typed events to one execution
owner. The owner validates the schema, passes data batches to the chosen
mapper, reduces telemetry and freezes one outcome. Only the transport
interprets wire framing. An adapter cannot invent absent events. Capabilities
are resolved per connection and operation, including revision, compression,
parameter support, progress, cancellation and format profile. Fail required
features before sending SQL whenever their absence is knowable.

- **Request.** Freeze SQL, typed server parameters, database, settings,
  destination policy, deadlines and any external inputs. Bind values through
  the protocol. Never interpolate them. Distinguish identifiers from values.
  Mark one-shot inputs explicitly. Give every execution a fresh operation and
  every dispatch its own query ID. Share the same executor across `scalar`,
  dynamic rows, typed records, columns, raw blocks and `start`. Keep totals,
  extremes and metadata outside ordinary result rows.
- **Session.** Use bounded, fiber-safe checkout, connect, read/write, overall
  and cleanup deadlines. A connection has one active exchange. Pin temporary
  tables and session settings to a lease. Reset proven state or discard on
  release. Fail a lost pinned session. Failover must preserve identity,
  database and required capabilities. Verify TLS peer and hostname by default
  for secure endpoints. Never silently downgrade or switch transports.
- **Native.** Negotiate a supported revision before binding packet layouts.
  Handle Hello, Query, external data and its terminator, Data, Progress,
  ProfileInfo, ProfileEvents, Log, Totals, Extremes, Exception, Cancel and
  EndOfStream according to the negotiated profile. Demultiplex control and
  result blocks. A zero-row schema block can precede rows. A server exception
  may follow them. Return a lease only after a known clean terminal boundary.
  Unsupported packet kinds, framing violations and uncertain I/O retire it.
- **HTTP.** Qualify formats independently of TCP. Inspect status, headers,
  full body and late errors. HTTP 200 alone cannot establish success.
  If a streaming format cannot distinguish a late exception from payload,
  expose an indeterminate result or require a validated buffered mode.
  Progress, session affinity and cancellation are declared capabilities.
- **Retries.** The default permits connection establishment retries within
  budget before dispatch. After possible dispatch require an explicit,
  replayable policy, no exposed rows or external effects, and a new attempt.
  Never infer safety by parsing an SQL prefix. The optional `crystal-db`
  adapter must prevent its pool from replaying an ambiguous write or partial
  read and avoid double pooling. Reject unsupported transactions and prepared
  statement semantics.
- **Errors.** Distinguish configuration, checkout, transport, protocol,
  server, unsupported feature, mapping, limit, deadline, consumer and
  cancellation failures. Preserve phase, attempt, safe endpoint identity,
  server code, partial delivery and write certainty. Retain causes for the
  caller. Sanitize logging and tracing. A consumer exception survives cleanup.

### Writes and acknowledgement

Support typed rows, columns and an optional buffered inserter. Native INSERT
awaits the server sample schema, validates selected columns, sends compatible
blocks and the end marker, and drains the response. Handle incoming packets
while uploading. Reject unsupported duplex modes such as `INSERT … RETURNING`
before submission. A background inserter bounds rows, bytes and age, applies
backpressure and resolves a receipt for every flush group. `flush` waits for
all earlier groups. `close` stops admission and reports residual work on timeout.

| Receipt | Evidence and limit |
| --- | --- |
| `NotSent` | No possible dispatch. A local enqueue alone is pending. |
| `Buffered` | Server accepted into an asynchronous buffer without waiting for flush. |
| `Confirmed` | Successful terminal response for synchronous execution or an acknowledged asynchronous flush. Keep the effective mode with the receipt. No extra replication or durability promise. |
| `Rejected` | Explicit refusal before any data could have been applied. |
| `Unknown` | Possible application, partial write or loss of final acknowledgement. Retain prior group receipts and any server error. |

Require an explicit supported acknowledgement policy. Prefer synchronous
acknowledgement or `wait_for_async_insert=1` for async writes. Keep a
deduplication token separate from the query ID. Retrying a write needs a
qualified engine, window, settings and stable block construction. No implicit
exactly-once guarantee.

## Delivery order and falsifiers

Each slice adds evidence for its own surface. A later row cannot certify an
earlier row by implication. [S1](02-reference-probes.md#sdk-interoperability)
and [S2](02-reference-probes.md#native-client) have executable evidence.
S3 and later rows describe future admission criteria.

| Slice | Minimum useful result | Falsifier or required control |
| --- | --- | --- |
| S1 · formats | Independently loadable core and Native IO, default textual headers, ordinary UInt8, Array(UInt8) and Nullable(UInt8), owned batches | [Reference fixture](02-reference-probes.md#native-block) in both directions. Vary block boundaries, empty arrays, NULL payload and short reads. Reject truncated, oversized and decreasing offsets without partial block publication. |
| S2 · client | One TCP/TLS SELECT, the revision-specific block and control packet profiles it requires, a handle before the first row, bounded streaming, progress and cancellation | Replay interleaved packets and run a real server query. Break and issue a second query with pool size one. Verify clean reuse or replacement, late error and one terminal outcome. |
| S3 · usability | Typed parameters, records, dynamic rows, scalar and column views. Widen to exact numeric, byte String and common nested profiles by test | Same input through all paths. Preserve repeated aliases by ordinal, duplicate Map entries, nulls, precision and retained values after reuse. Refuse lossy mappings. |
| S4 · diagnosis | Independent observation by ID, fresh plans and pipelines, captured plans, execution history and processor profiles where available | Run the [observability controls](01-query-observability.md#acceptance-cases) with missing rights, delayed logs, absent estimates, cancellation races and changed settings. |
| S5 · ingestion | Sample-bound Native insert, typed and column writers, buffered inserter | Disconnect before and after apply, fail a later group, saturate the queue and expire shutdown. Check server rows and every receipt. No hidden replay. |
| S6 · deployment | Bounded pools, routing, HTTP, Cloud profiles, optional DB adapter, metrics and tracing | Pin sessions, change replicas, inject late HTTP errors, deny telemetry and lose a response through the adapter. Test TLS failure without fallback. |
| S7 · integration | Storage and embedded batch adapters, qualified RowBinary and file transfers | Compare ordered values against independent readback on admitted schemas. Inject late source corruption and a failing sink. Preserve storage constraints, offsets, partial receipts and ownership. |

Broader type coverage, schema generation, Arrow interoperability and
specialized ML consumers remain future extensions. Measure direct columns
and record mapping separately on identical validated data. Pair throughput
with first-row latency, tail latency, CPU, peak memory and allocation volume.
Measure cold compilation separately. No performance threshold or ranking
is inferred from existing part-reader benchmarks.

## Verification and maintenance

Run the [SDK interoperability and loader checks](02-reference-probes.md#sdk-interoperability)
and the [storage guard](02-reference-probes.md#storage-guard). On Crystal
1.22.3, S1 passed the [focused suite](../../spec/sdk/native_format_spec.cr)
and both transfer directions with ClickHouse local 26.9.22.1 and 26.11.1.2919.
S2 passed [TCP and TLS checks](02-reference-probes.md#native-client) on
disposable servers from both builds.
Require correct values and expected negative failures. A self-round-trip
alone is insufficient. Stop at the first incompatible profile, isolate the
adapter and keep the existing loaders usable. Roll back a failed slice as
one scoped change.

Refresh the affected matrix cells when the server, revision, format settings,
type parser, ownership or compiler changes. Record the exact build, command,
scope, controls and residual exclusions here before promoting a slice.
Keep [project status](../PROJECT_STATUS.md) and the [README](../../README.md)
aligned.

### Primary references

The [Native format](https://clickhouse.com/docs/resources/develop-contribute/native-protocol/format)
and [Native protocol](https://clickhouse.com/docs/resources/develop-contribute/native-protocol/protocol)
define different layers. Compare the pinned
[NativeReader](https://github.com/ClickHouse/ClickHouse/blob/0ca8150d9b1d0886edb2e3b4ab65eebb768d0357/src/Formats/NativeReader.cpp#L156-L245)
before changing the header profile. The [HTTP interface](https://clickhouse.com/docs/concepts/features/connect-to-clickhouse/protocols/http),
[async insert acknowledgement](https://clickhouse.com/docs/concepts/features/operations/insert/asyncinserts),
[retry deduplication](https://clickhouse.com/docs/concepts/features/operations/insert/deduplicating-inserts-on-retries)
and [Crystal DB pool](https://crystal-lang.org/reference/master/database/connection_pool.html)
constrain the transport and adapter contracts.
