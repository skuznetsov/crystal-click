# CrystalClick SDK architecture

**Status · S9 MergeTree comparisons, 2026-12-27.**
[S9](09-mergetree-performance.md) defines the storage comparison and its
[results by type](../mergetree-types.md). This is separate from client qualification.

[S8 qualification](06-production-hardening.md) covers the five findings in
the [S1–S7 audit](05-production-audit.md), the migration to explicit buffer
budgets and the measured limits of the tested profiles.
[Platform qualification](07-platform-qualification.md) extends those checks
to the minimum compiler, Linux publication, retained slices and sustained load.

[Batch transfers](04-transfers.md) connect a Native SELECT, standalone files,
selected immutable parts, an offline catalog and embedded tables to owned
batch consumers. Destinations include synchronous Native and HTTP INSERTs.
The [S7 matrix](02-reference-probes.md#s7-batch-transfers) checks both directions
of RowBinary and distinguishes accepted prefixes from terminal success.

[Deployment](03-deployment.md) adds bounded Native pools, explicit routing,
pinned sessions, buffered HTTP, verified Cloud transport profiles, optional
crystal-db and operational telemetry. The [S6 matrix](02-reference-probes.md#s6-deployment)
uses isolated local servers. A hosted Cloud tenant remains unqualified.

[Writers](#writes-and-acknowledgement) bind ordered blocks to a server sample
and preserve one receipt per group. The [S5 matrix](02-reference-probes.md#s5-native-insert)
covers TCP and TLS on two direct servers and lost acknowledgements over TCP.

The [Inspector](01-query-observability.md#s4-native-inspector) follows running
queries by ID, requests fresh plans and pipelines and reads logged evidence
for a specific execution. [S4 controls](02-reference-probes.md#s4-native-inspector)
cover two builds over TCP and TLS. Cluster, proxy and Cloud attribution
remain unqualified.

[Typed requests and delivery](#typed-requests-and-delivery)
share the [Native SELECT](#native-select-over-tcp-and-tls) executor and
[local query handle](01-query-observability.md). The [22-type profile](#s3-type-profile)
also applies to [standalone Native IO](#standalone-native-io). The storage baseline
is [`040ae91`](https://github.com/skuznetsov/crystal-click/tree/040ae911b829af9c66ec2db0095f7b2d3cdb34da).
Existing storage contracts still govern their callers.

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

Arrows mean “depends on”. The loaders for `core`, `formats`, `client`,
`storage` and optional `db` are implemented. The graph also shows where
future transport compression belongs.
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
core                    -> schema, columns, ownership, transfers, errors
```

The executor takes transport implementations as dependencies. It never calls
the inspector to decide success. Diagnostic requests bypass automatic
inspection, recursion and application retries. Storage has no transport
dependency. Formats need neither sockets nor a catalog. Add narrow requires
before moving owners. Preserve the [umbrella require order](../../src/crystal-click.cr)
and the [legacy checkout forwarder](../../src/crystal_click.cr) for existing users.
Keep `crystal-db` optional and leave native library requirements explicit for
each build profile. Prove isolation in small consumer programs, including a
combined import in either order.

## Existing owners and boundaries

| Baseline owner | Reuse and limit |
| --- | --- |
| [BinaryDataType](../../src/crystal-click/internal/binary_data_type.cr), [canonical parser](../../src/crystal-click/internal/binary_recursive_data_type_name_reader.cr), [binary descriptors](../../src/crystal-click/internal/binary_data_type_codec.cr) | Preserve nominal parameters and bounded parsing. Default Native names are textual. Binary headers require an explicit profile. An unrecognized spelling is unsupported until qualified. |
| [BinaryValue](../../src/crystal-click/internal/binary_value.cr), [value codec](../../src/crystal-click/internal/binary_value_codec.cr), [bulk encoder](../../src/crystal-click/internal/binary_bulk_encoder.cr) | Reuse exact scalar semantics, ordered map pairs and reference values. Keep scalar envelopes, row encodings, physical role streams and Native column encodings separate. |
| [Codec budget](../../src/crystal-click/internal/binary_codec_budget.cr), [compressed frames](../../src/crystal-click/internal/compressed_block.cr) | Share bounds and qualified checksum, LZ4 and ZSTD primitives. A storage frame reader assumes a bounded byte span. A socket adapter must handle short reads, frame boundaries, revision and packet context. |
| [WidePartTableBatch](../../src/crystal-click/internal/wide_part_table/wide_part_table_batch.cr), [CompactColumnarView](../../src/crystal-click/internal/compact_columnar_view.cr) | The first borrows arrays during a callback. The second retains a mark and occurrence span. Neither is the universal wire representation. |
| [TypedPartTable](../../src/crystal-click/internal/typed_part_table.cr), [OfflineTable](../../src/crystal-click/internal/offline_table.cr) | Adapt validated scans over explicit parts or a quiescent resolved catalog. Retain part, mark and source offset provenance. Candidate key pruning still requires a row predicate. |
| [EmbeddedMergeTreeTable](../../src/crystal-click/internal/embedded_merge_tree_table.cr) | Keep the existing UInt64 key and constrained String or JSON payload, locks, commit markers and exclusive Darwin or Linux/glibc publication. No general SQL or server durability claim. |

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
- **Lifetimes.** Each published column owns its payload or retains immutable
  backing storage. Read-only byte views can escape the callback. GC reachability
  protects the referenced allocation. Never reset a slab or return it to a
  pool while views may exist. Detach mutable caller input and copy small
  values deliberately when retaining the entire allocation would be costly.
  No retry or telemetry component acquires query payloads implicitly.
- **Limits.** Charge actual schema work, nesting, elements, compressed and
  expanded bytes before allocation. Bound live batches, queue bytes, retained
  buffers and pending inserts separately. Use checked integer arithmetic.
  Released storage becomes eligible for collection. A per-query work ceiling is a separate
  option. Logical codec limits alone cannot bound process RSS.

Compatibility is a matrix keyed by source or sink, direction, server build
and negotiated revision where relevant, format settings, serialization,
type tree and access mode. Publish supported cells with tests. Reject unknown
combinations explicitly before yielding the affected block. Discard a network
connection whose remaining framing cannot be validated. Never guess a new
encoding from the values seen so far.

## Standalone Native IO

The [core loader](../../src/crystal-click/core.cr) exposes [owned batches](../../src/crystal-click/internal/batch.cr).
The [formats loader](../../src/crystal-click/formats.cr) adds
[`Native::Reader`](../../src/crystal-click/internal/native/reader.cr) and
[`Native::Writer`](../../src/crystal-click/internal/native/writer.cr) under `CrystalClick`.
Both accept `(io : IO, limits : Native::Limits = Native::Limits.new)`.
See the [runnable example](../../README.md#standalone-native-streams).

**Wire profile.** Concatenate uncompressed standalone blocks. Each starts
with column and row counts, then repeats a byte-length-prefixed name,
byte-length-prefixed canonical text type and its data for each column.
Counts and lengths use minimal VarUInt within nonnegative Int32 range.
The three original S1 shapes below remain available. [S3](#s3-type-profile)
widens `ColumnType` without importing the storage descriptor graph.
Widening requires an explicit binding and fixtures for each added type.

| Type and factory | Physical representation | `column[row]` |
| --- | --- | --- |
| `UInt8` · `Column.uint8(name, values)` | One byte per row | `UInt8` |
| `Array(UInt8)` · `Column.array_uint8(name, offsets, values)` | Nondecreasing little-endian UInt64 ends from an implicit zero, followed by flattened bytes. The final end equals the byte count. Equal ends encode empty arrays. | Detached `Bytes` |
| `Nullable(UInt8)` · `Column.nullable_uint8(name, null_map, values)` | One flag (0 or 1) per row, then one byte per row, including a physical slot under each NULL | `nil` for flag 1, otherwise `UInt8` |

**Ownership and streaming.** `Batch.new(columns)` checks row counts.
`Native::Reader.new(data : String)` retains the immutable input. TCP and TLS
keep published receive intervals immutable. HTTP first validates a bounded response.
All three share contiguous payloads through [read-only views](../sdk-guide.md#keep-a-slice-without-copying-its-payload).
Public constructors isolate mutable input. The original `values`, `offsets`,
`null_map` and array cells return detached copies. Use
`batch[ordinal]` for repeated names. Missing and ambiguous names raise
`KeyError`. Keep one owner per stream. `read` and `each` consume from the
current position. A break leaves the next block available. `write(batch)`
appends one block. The caller manages flushing and closing.

- The first complete block fixes the ordered schema for that reader or
  writer. Until then `schema` is `nil`. Clean EOF before a new block returns
  `nil`. A zero-row block with at least one column retains its schema.
  Zero-column blocks, including a TCP terminator, are outside this profile.
- [Limits](../../src/crystal-click/internal/native/limits.cr) default to 1,024 columns,
  1,048,576 rows, 65,536 bytes per name, 16,777,216 flattened array elements
  across all columns and 64 MiB of encoded bytes including headers per block.
  `max_expanded_bytes` independently limits each decoded Native block and
  defaults to `max_block_bytes`. Raise it explicitly for compact data with
  large decoded lanes. The writer checks encoded size independently.
- Before allocating, the reader charges column and schema metadata, names,
  value and NULL lanes, string references and nonempty string storage, offsets,
  keys and conservative allowances for historical ownership copies and
  offset scratch space. Check the final UInt64
  offset before narrowing. Pass one `Native::AllocationBudget` through
  `allocation_budget:` to cap cumulative charges across sequential reads.
  Discard a failed budget with its reader. Charges are never refunded.
  Runtime overhead, IO, other operations and user retention still need
  separate memory headroom. See the [file example](../sdk-guide.md#read-a-file-with-a-known-schema).
- Schema or budget rejection during writer preflight emits zero bytes.
  After a sink failure the prefix may already be visible. Retire the writer.
  A read failure publishes no part of that block and retires the reader.
  Earlier batches stay valid. Unsupported type names raise
  `UnsupportedFormatError`, malformed data raises `Native::FormatError`,
  and `Native::LimitError` is a subtype for exhausted budgets. Other IO
  failures propagate to the caller.

**Excluded.** No negotiation, block info, custom serialization flags, binary
type headers, compressed frames, callback-only views or part adapters. The caller
selects the input profile. Arbitrary bytes cannot reliably identify it.

## Native SELECT over TCP and TLS

The [client loader](../../src/crystal-click/client.cr) adds Crystal sockets,
OpenSSL and UUIDs to `formats`. The [example](../../README.md#native-select)
uses the public [Client](../../src/crystal-click/internal/client.cr) and
[QueryHandle](../../src/crystal-click/internal/query_handle.cr). No storage or DB
adapter import is required.

**Endpoint.** Pass named arguments for `host`, `port`, `database`, `user`,
`password`, `tls` and an optional `ca_file`. Defaults are localhost, port
9000 (9440 with TLS), database and user `default`, empty password and TCP.
A password requires TLS. TLS validates the peer chain and the requested
DNS name or IP address. A failed handshake ends the attempt without sending
SQL or falling back to TCP. The [socket API](https://crystal-lang.org/api/1.22.0/OpenSSL/SSL/Socket/Client.html)
uses the supplied host for verification. A custom CA can be supplied for
a private endpoint.

**Exchange.** The [protocol](../../src/crystal-click/internal/native/protocol.cr)
uses 54429 for fresh ordinary connections and [54459 for parameters](#typed-requests-and-delivery).
Require a server advertising at least the selected revision. Keep both
revisions in the attempt. Encode with the client revision throughout. See the pinned [revision gates](https://github.com/ClickHouse/ClickHouse/blob/0ca8150d9b1d0886edb2e3b4ab65eebb768d0357/src/Core/ProtocolDefines.h)
and [TCP handler](https://github.com/ClickHouse/ClickHouse/blob/0ca8150d9b1d0886edb2e3b4ab65eebb768d0357/src/Server/TCPHandler.cpp).

- Exchange Hello before assigning a query ID. Send one initial Query,
  ClientInfo, string settings, Complete stage, uncompressed SQL and the
  empty external Data terminator. The API accepts trusted SQL up to 1 MiB
  beginning with SELECT. It requests `readonly=2` and `send_logs_level=none`.
  The prefix check is an API guard. Enforce privileges at the server and
  account for [settings constraints](https://clickhouse.com/docs/operations/settings/permissions-for-queries).
- Read an empty table name and BlockInfo before the column layout. Empty
  headers preserve schema. Only nonempty Data reaches the consumer. A 0/0
  block marks the data boundary. Read through EndOfStream or Exception.
  Keep ProfileInfo, Totals and Extremes separate. Reduce the five negotiated
  Progress counters. A later Exception preserves partial delivery.
- Enforce `Native::Limits` separately per block, a 64 KiB limit per control
  string and eight nested server errors. Invalid flags, incomplete frames,
  schema drift, unsupported columns and unexpected packets retire the
  connection. Custom serializations, Native ProfileEvents and Log packets,
  compressed frames and external tables remain unsupported. Use the
  [separate write API](#writes-and-acknowledgement) for inserts.

**Lifetime.** `Client.open` closes on scope exit. `Client.new` requires
`close`. Each lease serializes exchanges. The [pool](03-deployment.md#native-admission-and-routing)
defaults to one slot. The defaults are 5 seconds for DNS
and connection establishment, 30 seconds per IO wait, 60 seconds per query
from submission and 2 seconds for cleanup. All four timeout arguments take
positive `Time::Span` values. A timer interrupts stalled IO by closing the
raw transport. DNS, TCP address attempts and route failover share one
monotonic dial budget bounded by the remaining query time. Dispatch also
checks expiry synchronously. See [resolver limits](03-deployment.md#native-admission-and-routing).
A running callback must return cooperatively.

Use `start(sql)` for a handle or `query(sql)` to consume inline and obtain
a `QueryOutcome`. The latter raises `QueryError` on a failed or stopped
outcome and supports a nonlocal `break`. There is no retry. Reuse requires
successful delivery through EndOfStream. Stop, break, error and uncertain
framing all retire the socket, including a cancellation that drained cleanly.
See [local state and boundaries](01-query-observability.md#s2-local-api)
and the [server matrix](02-reference-probes.md#native-client).

## S3 type profile

The [Native reader and writer](#standalone-native-io) and [client mappings](../../src/crystal-click/internal/mapping.cr)
admit exactly 22 nominal shapes. The [two-way checks](02-reference-probes.md#s3-type-matrix)
use canonical textual headers, uncompressed bytes and ordinary serialization.

| ClickHouse type | Crystal representation | Physical constraints |
| --- | --- | --- |
| `Int` and `UInt` at 8, 16, 32, 64 and 128 bits | Same signedness and width | Fixed little-endian slots |
| `Float32`, `Float64`, `Bool` | Same nominal type | Preserve float bits in blocks. Bool bytes must be 0 or 1. |
| `String` | `String`, possibly invalid UTF-8 | VarUInt byte length and exact bytes |
| `Nullable(UInt8)`, `Nullable(UInt64)`, `Nullable(String)` | Corresponding `T?` | One flag and one physical slot per row, including NULL |
| `Array(UInt8)`, `Array(UInt64)`, `Array(String)` | `Bytes` for UInt8, otherwise `Array(T)`. Typed access also accepts `Array(UInt8)`. | UInt64 cumulative ends then flattened values |
| `Map(String, UInt64)`, `Map(String, String)` | `Array(Tuple(String, T))` | UInt64 cumulative ends, all keys, then all values. Preserve order and duplicate keys. |

Use the [column factories](../../src/crystal-click/internal/batch.cr) with arrays
of values, for example `Column.uint64("id", [UInt64::MAX])` and
`Column.map_string_uint64("counts", [[{"x", 1_u64}, {"x", 2_u64}]])`.
The three original factories above retain their physical buffer arguments.
Array elements and map pairs share the per-block element budget. Encoded
bytes include empty strings' length prefixes and slots under NULL.

## Typed requests and delivery

The [runnable example](../../README.md#typed-requests-and-results) uses a
[QueryRequest](../../src/crystal-click/internal/query_request.cr) with an unchanged
SQL string and detached values. A request has no live connection or query
ID. Use trusted SELECT text and `params:` with a Crystal named tuple.
Parameter names are ASCII identifiers. Declare each as `{name:Type}`.
The scanner skips SQL comments, quoted text and heredocs. Reusing a name
requires the same type. Missing, unused, incompatible or unsupported
bindings raise `ParameterError` before checkout. Raw SQL strings keep
server-side parsing and supply no parameter list.

- Match the type table exactly. A nullable placeholder accepts `nil` or
  its underlying type. A byte slice can also bind a String. Float inputs
  must be finite. Identifier substitution and `_request_body` are excluded.
  Limit SQL and the sum of encoded names and values separately to 1 MiB.
- Replace an idle 54429 connection before dispatching a bound query.
  A 54459 connection also accepts ordinary queries with an empty parameter
  section. Reject an older Hello before dispatch. Never retry or interpolate.
  Send the quota addendum, revision-specific ClientInfo and empty interserver
  hash. Send parameters after SQL as CUSTOM fields containing quoted strings.
  Escape the inner value for its declared type before quoting the field.
  See the [server parameter writer](https://github.com/ClickHouse/ClickHouse/blob/0ca8150d9b1d0886edb2e3b4ab65eebb768d0357/src/Core/Settings.cpp#L11797-L11829)
  and [value parser](https://github.com/ClickHouse/ClickHouse/blob/0ca8150d9b1d0886edb2e3b4ab65eebb768d0357/src/Interpreters/ReplaceQueryParameterVisitor.cpp#L150-L190).
- At 54459 consume one serialization flag per column, including empty
  headers. Only zero is supported. Request `send_profile_events=0`.
  A peer that still sends an unexpected packet loses its lease. Revision
  alone cannot qualify a server build.
- `query(q, as: Hit)` and `start(q, as: Hit)` bind a Crystal `record` once
  by exact field name. Reject ambiguous, missing, extra and mistyped fields
  on the first schema, even with zero rows. Check schema drift per block.
  `scalar(q, as: T)` checks for one column and exactly one row across the
  whole stream. An empty result differs from one nullable NULL. A synchronous
  mapping failure raises `QueryError` with a `MappingError` cause.
- `query_rows` delivers a `Row` retaining its batch. Use `row[ordinal]`,
  `row[name]` or `row.get(selector, T)`. `query_columns` and ordinary
  `query` deliver owned batches. `batch.column(selector, T)` retains the
  column and checks its nominal type. Returned nested values are detached.
  These are retaining views. Callback-scoped borrowed views remain future
  work. Each invocation executes again with fresh IDs.

## Further type coverage

Each remaining family needs independent read, write and mapping tests.
The following matrix includes boundary cases beyond S3. Part-reader
coverage alone cannot qualify a wire profile.

| Family | First discriminating case |
| --- | --- |
| Signed and unsigned integers through 256 bits, Float32/64, BFloat16, Bool | Maximum unsigned value, signed minimum, NaN payload and invalid Bool byte. Never route exact values through Float64. |
| Decimal, Date/Date32, DateTime/DateTime64, Time/Time64 | Preserve raw coefficients, scales, ticks and zone metadata across a daylight-saving transition. |
| String, FixedString, UUID, IPv4/6, Enum | Embedded zeroes, invalid UTF-8, byte order and unknown labels. |
| Nullable, Array, Tuple, Map, Nested | Empty and ragged arrays, nonzero NULL placeholders, named children and repeated keys in order. |
| LowCardinality | Dictionary changes across blocks, invalid indices and explicit materialization. Storage dictionary scope cannot be assumed on a socket. |
| JSON, Dynamic, Variant, Geo, QBit, aggregate states | Distinguish missing paths, NULLs, alternatives, dimensions and version-specific state layouts. Refuse unqualified representations. |

## Client contract

The implemented subset includes [reads](#typed-requests-and-delivery) and
[synchronous writes](#writes-and-acknowledgement) under the
[qualified deployment profiles](03-deployment.md).
The following contract also includes future transports and request options.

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

S5 admits one synchronous INSERT per group with explicit `ack: :sync`.
The [write API](../../src/crystal-click/internal/insert.cr) accepts `insert` for a
`Batch`, `insert_columns` for an array of columns, `insert_batches` for
ordered blocks and `insert_rows` for a finite array of records or named
tuples. [Batch.from_rows](../../src/crystal-click/internal/insert_rows.cr) builds
owned columns from field order and exact [S3 types](#s3-type-profile).
Declare nullable fields explicitly and retain duplicate map entries as pairs.
The input array and conversion allocations belong to the caller's memory
budget. The row helper checks the client row limit before conversion.

**Before dispatch.** Accept `table` or `database.table` and unique column
names matching `[A-Za-z_][A-Za-z0-9_]*`. Generate one quoted column list and
`VALUES`. Input values travel in Native blocks. There is no SQL, settings,
`INSERT SELECT` or `RETURNING` argument. Reject an empty group, a zero-row
batch, schema drift or a limit violation before checkout. Validate every
block against the larger 54459 layout, including a default serialization
flag per column. The standalone format and 54429 omit that byte.

**Exchange.** Share the SELECT lease, identity, TLS checks and watchdog.
The [INSERT exchange](../../src/crystal-click/internal/native/insert.cr) sets
`async_insert=0` as an important setting, including on a server with
non-waiting async inserts enabled. The SELECT entry point keeps `readonly=2`.
After the external Data terminator accept at most one bounded `TableColumns`
packet and require an exact zero-row Data sample. Check selected names,
order and nominal types. Omitted columns retain server defaults. Send
the blocks in order, a separate empty Data marker, then read to the
terminal response. Only a successful, fully consumed exchange permits reuse.

One fiber owns both directions. It services buffered and readable replies
before sending chunks of at most 32 KiB and before the marker. It accumulates
Progress and retains ProfileInfo. An exception interrupts the upload.
The readiness check uses POSIX `poll`, Crystal's buffered IO state and
OpenSSL `SSL_pending`. A partial packet or blocked write remains subject
to the IO and query deadlines. Requalify on runtime or TLS changes.

| `InsertReceipt.status` | Evidence and limit |
| --- | --- |
| `NotSent` | Dispatch never became possible. Includes validation, checkout and Hello failures. |
| `Rejected` | A server refusal before upload or a mismatched sample. No input row was sent. |
| `Confirmed` | Observed EndOfStream after sending the group and final marker under synchronous settings. |
| `Unknown` | Dispatch was possible but delivery remains uncertain. Examples include lost replies, invalid framing and server errors after upload began. Zero, some or all rows may be present. |

`ack` records the requested policy. `rows` and `blocks` count requested
input when known. They cannot measure the applied prefix. Keep `error`,
`outcome` and `attempt?` for the cause, local lifecycle and dispatch ID.
Only the observed server boundary can confirm delivery. The client never
replays an INSERT. Reconcile `Unknown` at the destination. A query ID is
an observation key. Deduplication would need a separate token and qualified
engine, window, settings and block construction. No extra replication,
durability, atomicity or exactly-once promise follows from `Confirmed`.
Server-side async modes, including a possible future `Buffered` receipt,
remain outside S5.

**Local buffering.** [Client#inserter](../../src/crystal-click/internal/buffered_inserter.cr)
owns one background writer and a fixed target, policy and ordered schema.
Each nonempty batch is indivisible. Seal a group at 100,000 rows, 16 MiB
of Native block bytes or one second from first admission by default.
Seal early if another block would exceed either size limit. Age governs
group formation. Time queued behind the writer can delay dispatch. The
byte charge includes block headers and the conservative revision flags.
Packet envelopes, application objects and socket buffers are separate.

- `max_pending_groups` defaults to four, including the open, queued and
  active groups. `enqueue` waits up to its timeout for capacity. An
  oversized batch, expired admission, closed inserter or invalid schema
  raises before that batch is accepted. A zero timeout never waits.
- All admissions in a group share a ticket. `receipt?` is nil while pending.
  `await` returns the same terminal receipt to every observer. A later
  failure leaves prior results intact. Keep tickets for all submitted work.
- `flush` seals the open group and waits through that sequence only. `close`
  also stops admission and wakes blocked producers. Each returns a drain
  report with `timed_out?` and remaining groups, batches and rows. Zero
  remaining work means all covered tickets resolved, including failures.
  An expired wait leaves the writer running. Rejoin with `close` before
  closing the client. Admission and drain timeouts default to 30 seconds.
  In-memory work does not survive a process exit.

## Delivery order and falsifiers

Each slice adds evidence for its own surface. A later row cannot certify an
earlier row by implication. [S1](02-reference-probes.md#sdk-interoperability)
through [S9](09-mergetree-performance.md) have executable evidence
within the stated profiles.

| Slice | Minimum useful result | Falsifier or required control |
| --- | --- | --- |
| S1 · formats | Independently loadable core and Native IO, default textual headers, ordinary UInt8, Array(UInt8) and Nullable(UInt8), owned batches | [Reference fixture](02-reference-probes.md#native-block) in both directions. Vary block boundaries, empty arrays, NULL payload and short reads. Reject truncated, oversized and decreasing offsets without partial block publication. |
| S2 · client | One TCP/TLS SELECT, the revision-specific block and control packet profiles it requires, a handle before the first row, bounded streaming, progress and cancellation | Replay interleaved packets and run a real server query. Break and issue a second query with pool size one. Verify clean reuse or replacement, late error and one terminal outcome. |
| S3 · usability | Typed parameters, records, dynamic rows, scalar and column views. Widen to exact numeric, byte String and common nested profiles by test | Same input through all paths. Preserve repeated aliases by ordinal, duplicate Map entries, nulls, precision and retained values after reuse. Refuse lossy mappings. |
| S4 · diagnosis | Independent observation by ID, fresh plans and pipelines, captured plans, execution history and processor profiles where available | Run the [observability controls](01-query-observability.md#acceptance-cases) with missing rights, delayed logs, absent estimates, cancellation races and changed settings. |
| S5 · ingestion | Sample-bound Native insert, typed and column writers, buffered inserter | Disconnect before and after apply, fail a later group, saturate the queue and expire shutdown. Check server rows and every receipt. No hidden replay. |
| S6 · deployment | Bounded pools, routing, HTTP, Cloud profiles, optional DB adapter, metrics and tracing | Pin sessions, change replicas, inject late HTTP errors, deny telemetry and lose a response through the adapter. Test TLS failure without fallback. |
| S7 · integration | Storage and embedded batch adapters, qualified RowBinary and file transfers | Compare ordered values against independent readback on admitted schemas. Inject late source corruption and a failing sink. Preserve storage constraints, offsets, partial receipts and ownership. |
| S8 · hardening | Validate HTTP completion and decode identity, bound expanded Native buffers and DNS, reject contradictory histories | Inject late trailers, oversized retained results, a stalled resolver and conflicting timestamps. Repeat the [public API and server checks](06-production-hardening.md). |
| S9 · storage performance | Compare the same physical columns with ClickHouse on Linux x86-64 and macOS arm64 | Check [all registered witnesses](09-mergetree-performance.md), ordered bytes, checksums, pinned source and native architecture. Reject incomplete or mismatched comparisons. |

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
disposable servers from both builds. S3 repeated those checks, added the
54459 parameter and cancellation paths and verified both directions of the
[22-type matrix](02-reference-probes.md#s3-type-matrix). S4 repeated the
client matrix and checked [diagnostics](02-reference-probes.md#s4-native-inspector)
during a slow aggregate and after log publication. S5 repeated these matrices
and [compared receipts with MergeTree rows and query starts](02-reference-probes.md#s5-native-insert)
under normal operation, admission pressure and forced disconnects.
S6 added two-server routing, verified service TLS, late HTTP errors, failed
exporters and replay controls through the Native, HTTP and DB paths.
S7 adds [ordered readback and fault controls](02-reference-probes.md#s7-batch-transfers)
for RowBinary, file publication, storage imports, embedded parts and server
transfers. Each physical reader retains its own admission policy.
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
before changing the header profile. For INSERT see the pinned
[server sample](https://github.com/ClickHouse/ClickHouse/blob/0ca8150d9b1d0886edb2e3b4ab65eebb768d0357/src/Server/TCPHandler.cpp#L1423-L1445),
[client upload](https://github.com/ClickHouse/ClickHouse/blob/0ca8150d9b1d0886edb2e3b4ab65eebb768d0357/src/Client/ClientBase.cpp#L2795-L2827)
and [serialization flags](https://github.com/ClickHouse/ClickHouse/blob/0ca8150d9b1d0886edb2e3b4ab65eebb768d0357/src/Formats/NativeWriter.cpp#L215-L226).
The [HTTP interface](https://clickhouse.com/docs/concepts/features/connect-to-clickhouse/protocols/http),
[async insert acknowledgement](https://clickhouse.com/docs/concepts/features/operations/insert/asyncinserts),
[retry deduplication](https://clickhouse.com/docs/concepts/features/operations/insert/deduplicating-inserts-on-retries)
and [Crystal DB pool](https://crystal-lang.org/reference/master/database/connection_pool.html)
constrain the transport and adapter contracts.
