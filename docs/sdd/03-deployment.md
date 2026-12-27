# S6 deployment profiles

**Status · 2026-12-26.** The [S6 probes](02-reference-probes.md#s6-deployment)
exercise two real server builds on loopback. The Cloud profile uses verified
Native TLS and HTTPS against a local service name. Managed Cloud routing,
service-specific permissions and production proxies need separate qualification.

## Choose a transport

| Application need | Entry point | Delivery and ownership |
| --- | --- | --- |
| Long SELECT, progress, cancellation, exact types or high-volume writes | [Client](../../src/crystal-click/internal/client.cr) | Stream owned Native batches. Keep the outcome even after a delivered prefix. Close the pool. |
| Temporary state across requests | [Client#session](../../src/crystal-click/internal/session.cr) | One reserved pool slot and one fresh socket for the block. Run calls on the owning fiber. |
| Node-local query analysis | [Client#inspector](../../src/crystal-click/internal/diagnostics.cr) | A separate bounded connection to one direct endpoint. Pass the dispatched attempt on a routed client. |
| HTTPS-only network or bounded SELECT | [HTTPClient](../../src/crystal-click/internal/http_client.cr) | One socket per exchange. Validate the complete response before delivery. The caller bounds concurrency. |
| Service DNS behind a load balancer | [Cloud](../../src/crystal-click/internal/cloud.cr) | Verified TLS on both transports. Native attempts identify the service endpoint. Physical coordinator identity remains unknown. |
| Existing crystal-db application | `require "crystal-click/db"` | Optional Native driver. The DB pool controls concurrency. SELECT results are buffered. Writes require explicit receipts. |

See the [SDK guide](../sdk-guide.md) for runnable examples and the
[client contract](00-crystal-click-sdk.md#client-contract) for shared invariants.

## Native admission and routing

Configure one host and port or one nonempty list of distinct, equivalent
[Endpoints](../../src/crystal-click/internal/native/pool.cr). The SDK copies the list.
All endpoints share credentials, database, TLS policy and CA roots. Supplying
a second address grants it access to the same requests and credentials.
Use only trusted destinations with compatible schemas and access rules.
The SDK does not discover replicas, verify replication or ensure read-after-write
consistency across servers.

| Option | Default | Effect |
| --- | --- | --- |
| `pool_size` | 1 | Bounds occupied slots plus idle sockets. A pending connection and a pinned session each occupy one slot. |
| `max_waiters` | 128 | FIFO admission. Zero rejects contention immediately. Overflow raises `PoolFullError` through the operation result. |
| `checkout_timeout` | `query_timeout` | Queued checkout expires with `CheckoutTimeoutError`. The query deadline can win first. A stopped waiter leaves the queue without dispatch. |
| `routing` | `:round_robin` | Advance once per admission. With `:ordered`, start at the first endpoint every time. |
| `failover` | `true` | Try the next endpoint only after an eligible DNS or TCP connection error. Each configured route is visited at most once per acquisition. |
| `proxied` | `false` | Set true for a proxy or service alias. Managed `clickhouse.cloud` names require TLS and disable node-local inspection automatically. |

The connect budget defaults to five seconds capped by the remaining query
time. One monotonic deadline covers DNS and all TCP attempts. Divide the
remaining time between eligible routes, then between addresses returned
for that route. Early failures leave the unused time for later attempts.
The dialer verifies the connected peer before handing off a socket. If a
refused IPv6 connection returns without an error on Crystal 1.21/macOS,
an IPv4 candidate can still be tried within that budget, before dispatch.
Native and HTTP both check expiry again before dispatch, independently of
the watchdog. See [Native deadlines](00-crystal-click-sdk.md#native-select-over-tcp-and-tls)
for overall and cleanup behavior.

Both transports share eight concurrent DNS lookups per process. A waiter
uses its existing dial budget. Literal IPs without a zone bypass the resolver.
Blocking OS resolution runs in an isolated Crystal execution context. On a
timeout or cancellation the owner stops waiting. The lookup retains its
slot until the OS returns, and its late result cannot connect or dispatch.
If all eight stall, subsequent hostname dials can expire while waiting.
Use a runtime with execution contexts for DNS. Builds without that facility
fail hostname resolution rather than blocking the calling scheduler. IPs
still require a matching certificate for TLS. These timers depend on runtime
scheduling and do not preempt user callbacks.

TLS validation, Hello, authentication,
an unsupported protocol and any failure after dispatch end the operation.
A failure on a reused socket also ends it. No SELECT or INSERT is replayed.
Only a successful, completely drained exchange can be reused on its route.

`pool_stats` reports capacity, busy slots, idle sockets, current waiters,
cumulative failovers and closure. Inspect the operation's `attempt?` for the
route actually used. A wait or rejected checkout has no attempt. Closing
the pool rejects admission, releases idle sockets and requests active stops.
Await handles and let running callbacks return. Drain buffered inserts before
closing the client.

## Session lifetime and diagnostics

`session` reserves a slot even before its first query. First use opens a
new connection at revision 54459, so subsequent typed parameters need no
reconnect. The session accepts synchronous SELECTs, batch or row inserts,
positive Int32 values for `:max_threads` and `:max_block_size`, and temporary
tables built from validated names and a batch schema. Server permissions
still apply. Avoid acquiring a second parent lease from a one-slot session.

On exit the socket is discarded, including successful exits. If the socket
is retired earlier, further session work fails with `SessionLostError` in
the query outcome or receipt. Re-establish state explicitly in a new block.
The [ClickHouse client documentation](https://clickhouse.com/docs/concepts/features/connect-to-clickhouse/native-tools/clickhouse-client)
describes the effects of reconnecting on session state.

Use `db.inspector(outcome.attempt?.not_nil!)` only after checking an attempt
exists. It requires a matching user, database, TLS policy and direct configured
endpoint. A multi-endpoint client cannot choose an Inspector without that
reference. Diagnostic SQL has its own connection and budget. It cannot see
session-local temporary state or reconstruct a previous plan from a fresh
EXPLAIN. See [identity and lifetime](01-query-observability.md#identity-and-lifetime).

## HTTP and HTTPS

The [HTTP interface](https://clickhouse.com/docs/interfaces/http) can report
an error after sending status 200. The SDK sends a single POST with a fresh
query ID, `wait_end_of_query=1` and `Connection: close`. SELECT requests use
`readonly=2` and request Native format. The body carries SQL for reads or
one Native batch for an INSERT. The user and key go in headers. Typed HTTP
parameters, database and generated INSERT statement can appear in the URL.
Protect proxy and access logs. Never log authentication headers.

1. Require status 200, matching query ID, no exception header and Native
   format for SELECT. Reject redirects, content encodings and ambiguous or
   incomplete framing. Require a complete Content-Length or chunked body.
   Inspect trailers at EOF even without a Trailer declaration. An exception
   code, including an invalid one, or a late identity, format, summary, tag,
   framing or encoding field invalidates the entire exchange. Unrelated
   tracing metadata is allowed.
2. Enforce `max_response_bytes` (64 MiB by default) twice, independently
   for the encoded body and for cumulative expanded Native buffers across
   all blocks. Apply per-block [Native limits](00-crystal-click-sdk.md#standalone-native-io)
   as well. Check `max_blocks` (4096) before decoding another block. Body
   storage and decoded batches can coexist. Account separately for IO,
   runtime overhead, concurrent requests and retained application objects.
3. Reject a tagged exception or invalid Native stream. Check schema continuity
   across every block before yielding. Valid binary Strings can contain error
   text. A zero-byte SELECT requires a summary reporting zero result rows.
4. Yield validated batches and return `HTTPResult` with both IDs and row
   count. A consumer exception propagates unchanged. A transport or server
   failure raises `HTTPError` with phase and available server evidence.
   An unsupported type, invalid block or allocation limit during decoding
   reports `:decode`, HTTP status 200, `dispatched == true`, the query ID
   and the original exception as `cause`. With ID export enabled the attempt
   and operation spans retain the same ID. Never log raw causes by default.

The defaults are five seconds to connect, 30 seconds per IO wait and 60
seconds for the network exchange. Application callbacks and decoding have
separate costs. There is no HTTP streaming, connection reuse, session,
capture, progress handle, cancellation, automatic redirect or retry.

`insert(table, batch, ack: :sync)` sets `async_insert=0`. Confirmation
requires the correct query ID and a completely framed, empty success body.
A local preparation or connection failure returns `NotSent`. Ambiguity
after dispatch returns `Unknown`, including a late error trailer or loss
of an otherwise successful response. Use `receipt.query_id` for investigation. Follow the
[write recovery contract](00-crystal-click-sdk.md#writes-and-acknowledgement)
before attempting any resend.

## Cloud configuration

`Cloud.new` takes a bare service DNS hostname, account, database and optional
`ca_file`. The [standard ports](https://clickhouse.com/docs/concepts/features/security/network-ports)
are 9440 for Native TLS and 8443 for HTTPS. Override the ports for private
listeners. Both clients verify hostname and issuer. There is no plaintext
fallback. Use the scoped `native` overload or close its pool explicitly.

For a separately authorized service, `crystal run scripts/check_cloud.cr`
reads `CLICKHOUSE_HOST`, `CLICKHOUSE_USER` and `CLICKHOUSE_PASSWORD` from
the process environment. Optional overrides are `CLICKHOUSE_DATABASE`,
`CLICKHOUSE_CA_FILE`, `CLICKHOUSE_NATIVE_PORT` and `CLICKHOUSE_HTTPS_PORT`.
The check runs one constant SELECT per transport. Keep credentials out of
shell history and logs. The normal integration suite supplies only isolated
local listeners.

## Optional crystal-db driver

Install crystal-db in the application and load `crystal-click/db` explicitly.
`crystalclick://` uses Native TCP on 9000 and `crystalclicks://` uses verified
TLS on 9440. A nonempty password requires TLS. Use a simple identifier for
the database. Keep credential-bearing connection URIs private.

The [DB pool](https://crystal-lang.org/reference/master/database/connection_pool.html)
defaults here to four slots, zero retries and one single-slot Native client
per DB connection. The driver rejects retry overrides, prepared statements,
bound arguments, SQL exec and transactions. SELECT is unprepared and must
succeed completely before a result set becomes visible. The bounds are
100,000 rows, 1,000,000 cells and 64 MiB of logical column payload. Integer
values must fit Int64. Arrays and maps require the Native client.

Use `db.using_connection` and call `connection.as(CrystalClick::DBConnection).insert`
to receive the original delivery receipt. A lost acknowledgement remains
`Unknown`. The adapter never converts that uncertainty to a retry signal.

## Operational response

| Signal | Interpretation and response |
| --- | --- |
| Rising queue depth, rejections or timeouts | Compare `pool_stats` with callback time, pinned sessions and the queue budget. Check service capacity before increasing concurrency. |
| Long first-batch time with low pool wait | Compare acquisition and dispatch timing with Native progress. Inspect a direct coordinator if authorized. |
| `insert_count(:native, :unknown)` or `insert_count(:http, :unknown)` increases | Retain the affected receipts. Reconcile application keys against the destination before retrying. |
| `export_dropped` or `export_errors` increases | Inspect exporter capacity and failures. Local counters remain available. Close the caller-owned telemetry object after clients finish. |

See [operational visibility and privacy](01-query-observability.md#operational-visibility-and-privacy)
for measurement scope. Repeat the [deployment matrix](02-reference-probes.md#s6-deployment)
after changes to topology, TLS roots, server, HTTP framing, scheduler, driver
or compiler. Revert the slice as a unit if an earlier delivery or loader
contract regresses.
