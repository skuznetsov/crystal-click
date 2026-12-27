# Query observability and execution analysis

**Status · S6 operational telemetry, 2026-12-26.** Companion to the
[SDK architecture](00-crystal-click-sdk.md). The [Native client checks](02-reference-probes.md#native-client)
exercise progress, cancellation and terminal boundaries on real servers.
The [S4 matrix](02-reference-probes.md#s4-native-inspector) adds independent
observation, planning and historical analysis over TCP and TLS.
[S6](02-reference-probes.md#s6-deployment) adds a bounded exporter and
ties inspection to the original direct route. Distributed coverage and
session reconstruction remain outside this profile.

A user should be able to follow a long aggregation before its first result
row and investigate that same execution later.

1. Is the application waiting for a connection, receiving data or waiting on my consumer?
2. What work has the server reported, and how recent is that evidence?
3. Can I stop my operation and safely reuse the client?
4. Which plan would ClickHouse build, and what did the observed run actually do?

## S2 local API

[`Client#start(sql)`](../../src/crystal-click/internal/client.cr) returns a
[`QueryHandle`](../../src/crystal-click/internal/query_handle.cr) at submission.
See the [runnable example](../../README.md#native-select). A single execution
owner reads the response, updates [shared state](../../src/crystal-click/internal/query_execution.cr)
and delivers batches or typed records inline. Pass a string or a reusable
[request](00-crystal-click-sdk.md#typed-requests-and-delivery). A busy consumer
stops further reads. No decoded queue accumulates and `queued_bytes` is zero.
The owner publishes delivery counters at the end of each block. Count only
callbacks that returned normally, including the completed prefix when a
row callback fails or stops. Payload bytes include fixed-width slots, string
lengths and contents, map keys, null flags and UInt64 offsets. Headers and
packet framing are excluded. Input bytes come separately from Progress.

- `snapshot` returns the latest immutable value. `next_snapshot(after: seq,
  wait: span)` waits for an update or a timeout, coalescing notifications
  while retaining all accepted deltas. `skipped` counts missed intermediate
  sequences. `progress_age` uses the last Progress packet. A zero estimate
  remains unknown. The selected revision has no server elapsed counter.
- `snapshot.attempt?` and `outcome.attempt?` identify the single dispatch.
  Read the raw server Hello from `attempt.server` and the client revision
  from `attempt.protocol_revision`. `reused?` reports whether
  this operation checked out a previously used socket. Keep the operation
  ID even when cancellation or a handshake failure leaves `NotSent`.
- `cancel` freezes the stop request if the exchange has no decision yet.
  The owner can send Cancel between complete packets and drain within
  the cleanup budget. If a read is stuck, the watchdog can retire the
  connection without sending Cancel. `cancel_sent?` records a flushed
  packet. `boundary` records `NotSent`, `Unknown`, `EndOfStream` or
  `ServerException`. None proves how much work the server avoided.
- `await` returns the same terminal outcome after lease disposition.
  Inspect `error` and `failure_phase` on failure, or `stop_reason` on stop.
  A callback in progress must return. Use synchronous `query` for `break`
  and `job.cancel` for asynchronous cancellation. No automatic status SQL,
  administrative cancellation or second connection is involved.

## One request, three independent views

| View | Access and cost | What it can establish |
| --- | --- | --- |
| `QueryHandle` | Local, no SQL or extra connection | Application phase, latest protocol counters, delivered rows, consumer pressure, cancellation request and final client outcome. |
| `Inspector` | Explicit, separately budgeted SQL | Live observations and historical events on named nodes, subject to visibility, permissions, sampling and retention. Works from another process with an attempt reference. |
| `Explain` and `ExecutionProfile` | A separate planning request or retrieval of already collected runtime data | A fresh plan and processor topology, or a captured plan and measurements of a specific past attempt. Each report identifies its source. |

The [runnable example](../../README.md#inspect-a-query) uses a generated
data source. For a sales application the same interface looks like this.
The block consumes owned batches on the execution fiber.
`start` returns before checkout completes. The observer can run on the caller's
fiber even if the aggregate returns a single row after minutes of work.

```crystal
request = db.request("SELECT category, sum(amount) FROM sales " \
                     "WHERE account = {id:UInt64} GROUP BY category",
  params: {id: 42_u64})

job = db.start(request) { |batch| consume(batch) }
snapshot = job.snapshot
until snapshot.terminal?
  render(snapshot)
  snapshot = job.next_snapshot(after: snapshot.sequence, wait: 1.second)
end
outcome = job.await

if ref = outcome.attempt?
  db.inspector do |inspector|
    # Another process can use the same ID and dispatch time under this scope.
    observation = inspector.observe(ref.query_id, dispatched_at: ref.dispatched_at)
    profile = inspector.profile(ref)
  end
end

# These issue distinct diagnostic requests with their own IDs.
plan = db.explain(request, kind: :plan, format: :json)
pipeline = db.explain(request, kind: :pipeline, format: :dot)
```

The example assumes a dispatched attempt. Before dispatch there may be no
`AttemptRef`. A running handle exposes its current reference through
`snapshot.attempt?`, so another observer can attach while the query runs.
A handle never requires the caller to drain a second event stream. `await`
returns the same immutable result on repeated calls. Synchronous helpers
translate failed outcomes to typed errors and keep the underlying outcome.

## S4 Native Inspector

`db.inspector { |i| ... }` owns one independent Native lease with the same
database, credentials and verified TLS configuration. The non-block form
requires `i.close`. Reuse one Inspector for repeated work. `db.explain` is
a convenience that opens a temporary Inspector for that call. Neither
construction nor a local `job.snapshot` issues SQL. Explicit diagnostics
run synchronously and use fresh diagnostic IDs. With several configured
endpoints, use `db.inspector(attempt)` to follow the actual route. A proxied
service cannot provide the required coordinator affinity.

| Operation | Evidence and limits |
| --- | --- |
| `i.observe(ref)` | A `Diagnostic(LiveQuery)` with state, server observation time in microseconds, elapsed seconds, read/write counters and memory bytes. A zero row estimate yields `estimated_rows == nil`. Poll starts on this Inspector are spaced at least 200 ms apart. |
| `i.watch(ref, timeout: 30.seconds, interval: 1.second, cancel: stop) { ... }` | Yields live observations on the caller's fiber. Close the optional `Channel(Nil)` to stop only the watch. After disappearance, consult history. Stop on terminal, denied or ambiguous evidence, cancellation or deadline. Returns the decisive history if available, otherwise `nil`. Add up to 10% jitter and back off on empty polls. No background subscription or cached results. |
| `i.history(ref)` | Up to 16 ordered, scoped log events with start and event times, rows, bytes, memory, duration, error code and ordered ProfileEvents. A start alone has no terminal meaning. Multiple starts, conflicting terminals or scopes remain `Ambiguous`. A terminal before the observed start, or a start paired with `ExceptionBeforeStart`, also prevents attribution. Equal timestamps are allowed. Input order does not select a winner. |
| `i.profile(ref)` | An [ExecutionProfile](../../src/crystal-click/internal/execution_profile.cr) keeps history, recorded plan, processor samples and metric samples separate. Each section has its own status. A terminal event never replaces the original client outcome. |
| `i.explain(request, kind: :plan, format: :json, indexes: true)` | Explicit fresh planning with the original parameters. PLAN supports text or JSON, PIPELINE supports text or DOT. Defaults are PLAN and text. `indexes: true` enables the two per-query overrides below. A captured request reports `capture_omitted?` on the fresh artifact. |
| `i.capture(request, plan: :best_effort, processors: :required, metrics: :off)` | Returns a new request with `capture.settings` and `capture.gaps` available before sending. Each mode defaults to `:off`. Check visibility and writability of the settings and, for plans, the log column. Required gaps raise `CaptureError`. Enabled metrics request 1,000 ms samples. Capture is explicit and can increase log cost and retention of sensitive details. |

For the first four operations pass the `AttemptRef` from `snapshot.attempt?`
or `outcome.attempt?`, or pass a string ID with `dispatched_at: time`.
The endpoint, port, TLS mode, authenticated user and database must match.
Only initial coordinator events with the same current and initial user and
ID qualify. Match query starts within ±10 s of dispatch. Live starts are
estimated from the server clock and elapsed time. Keep server clocks
synchronized. `query_log.hostname` is matched against `FQDN()`. This
profile assumes a **direct single-node endpoint**. A different server Hello
invalidates a reference or negotiation. Identical Hello fields do not
uniquely identify a replica. The SDK cannot validate identity behind a load
balancer. `partial?` is always true for cluster coverage. `covered_nodes`
lists observed node names, `missing_nodes` stays unknown without topology.

Each [diagnostic](../../src/crystal-click/internal/diagnostics.cr) carries its
source, status, scope, target ID, available diagnostic attempt, UTC observation
time, monotonic age, optional value and optional server error code. No raw
SQL or exception is selected from history. The default diagnostic timeout
is three seconds, configurable up to 30 seconds. Profile sections share a
deadline. A stalled exchange has an additional 100 ms cleanup budget.
Blocking application callbacks must return. Bound each diagnostic block
to 4 MiB, 64 columns and 8,192 rows and each log result to 4 MiB of accepted
payload. Retain at most 4,096 rows per auxiliary source and mark overflow.
Fresh artifacts have an adjustable `max_bytes` up to 1 MiB and 8,192 lines.
Recorded plans have a 1 MiB limit. `Truncated` never exposes a parsed graph.
Unrecognized complete JSON returns `RawOnly` with the original text. The
[parser](../../src/crystal-click/internal/plan_graph.cr) validates each schema,
including roots, depth, duplicate keys, IDs, references and cycles.

[Capture negotiation](../../src/crystal-click/internal/capture.cr) probes on each
call, caches nothing globally and expires after 30 seconds. Renegotiate on
a changed endpoint or server. Lazy table creation can cause a gap even on
a capable server. Per-setting constraints and permissions can still change
between preflight and dispatch. No automatic retry follows a server error.
Supply a trusted, self-contained SELECT. Mark session dependencies with
`requires_session: true` to reject planning locally. The scanner rejects
statement separators, output directives and conflicting diagnostic settings.
It cannot resolve arbitrary SQL dependencies or reconstruct a pinned session.

Auxiliary logs lack an authenticated user field. They require one visible
scoped terminal, a separate check for visible overlapping IDs and a matching
node. `correlation_only?` is true for both sources. Use unique IDs. Sampled,
unflushed or hidden conflicting events cannot be excluded. Metrics use the
execution interval. Processor rows can be stamped during teardown, so their
upper bound and the collision check allow one additional second. Multiple
teardown timestamps are ambiguous. Processor and metric logs can appear
after query history. Poll explicitly if needed. Selected row and byte
counters in metric samples are interval deltas, while memory is a snapshot.
The [processor profile](../../src/crystal-click/internal/processor_profile.cr) retains
edges, missing links, work and wait times. Its duration sums can overlap.

The sections below describe the lifecycle contract, including the limits
for future transports, retries and cluster inspection.

## Identity and lifetime

- Allocate an opaque local `operation_id` at submission. Before each send,
  allocate a fresh `query_id` and attempt index. Freeze these in `AttemptRef`
  with logical target, authenticated scope, dispatch time and actual node
  when known. An unresolved load balancer is not a node identity. Use monotonic
  time locally and a bounded wall-clock range with skew allowance for log lookup.
  A caller correlation label, trace ID and insert deduplication token serve
  different purposes. An ID alone grants no access.
- Publish a reference before the first query byte. Keep earlier attempts
  separately, including their outcomes. Never combine retry counters or apply
  a stale cancellation to a later attempt. Bound retry count and history
  together. An externally supplied ID without scope or with multiple plausible
  matches yields an ambiguous observation.
- The handle owns a bounded snapshot, attempt history and completion signal.
  One execution owner controls the lease, decoder, delivery and terminal
  transition. An independently scheduled cancel signal can interrupt waits
  without a second packet reader or interleaved writes. Only the owner may
  release or retire the lease. No callback runs under the snapshot lock.

### State and termination

`Queued → Acquiring → Sending → AwaitingResponse → Streaming → Draining` is
the normal local path. A stage may be skipped. Draining includes cleanup after
early exit. The snapshot also reports whether delivery is blocked by the
consumer. Local phase names make no assertion about server scheduling.

| Observed event | Local record and action |
| --- | --- |
| Timeout or cancel before dispatch | Finish with the reason and `NotSent`. Remove the waiter. |
| Header, empty block, first row, last apparent row, progress near 100% | Keep reading. None terminates a query. |
| Full valid response and completed delivery | `Succeeded` with a summary, totals and extremes if supplied. |
| Server exception, decode error or consumer exception | `Failed` with phase, cause and partial delivery. Preserve the primary cause through cleanup. |
| Break, deadline or requested stop wins the race | Record `Stopped`, reason and partial delivery. Attempt cancellation and bounded cleanup. Keep server acknowledgement separate. |
| Lost transport after send | `Failed` locally. Server outcome may be unknown even if rows arrived. Apply the [write receipt rules](00-crystal-click-sdk.md#writes-and-acknowledgement). |

Freeze the first terminal decision exactly once. An observed full completion
that wins the race stays successful. A later clean protocol boundary after a
local stop only proves the exchange ended. It cannot restore discarded rows
or prove that cancellation prevented server work. Cleanup status and server
history are additional evidence. Neither can turn failure into delivered success.

`job.cancel` is idempotent. Stop new attempts and new delivery, signal the
current exchange and bound the wait for cleanup. On Native, send Cancel at a
legal packet boundary and consume through EndOfStream or handled Exception,
otherwise discard the socket. Bound blocked reads and writes. A user callback
already executing must cooperate to return. A wakeup cannot preempt arbitrary
Crystal code. On HTTP, closing a response can leave server work running.
No implicit `KILL QUERY`, broad predicate, cluster-wide action or connection
reuse after uncertain framing. Out-of-band administrative cancellation is
outside the initial inspector. A future explicit operation must match the
authorized attempt and report no match, failure and racing completion separately.

## Progress without invented precision

`QuerySnapshot` carries sequence, phase, attempt, time since submission,
checkout and dispatch durations, observation age, optional source counters,
delivered rows and bytes, queued bytes, consumer wait and stop reason. Keep
the last server event time distinct from a local UI refresh. Missing fields
stay unknown. Show the server and client clocks separately.

| Source | Reduction within one attempt |
| --- | --- |
| Native [Progress](https://clickhouse.com/docs/resources/develop-contribute/native-protocol/protocol) | Accumulate each negotiated delta once, including increments to estimated input totals and server elapsed time. Check overflow. Reset at the next attempt. |
| Native ProfileInfo, ProfileEvents, Log | Decode under the negotiated revision. Keep event names, units, scope and counter or gauge semantics. Preserve unknowns separately. Never sum every block as if all fields were deltas. |
| [HTTP progress headers and summary](https://clickhouse.com/docs/concepts/features/connect-to-clickhouse/protocols/http) | Use qualified snapshot semantics. Headers may be absent, coalesced or delayed by a proxy. Never add them to Native deltas or application delivery. |
| `system.processes` and log rows | Keep timestamped snapshots by node and source. Never add successive polls, child totals and coordinator totals, or log values to the stream counters. |

Render “12 M rows read, 840 MiB, 18 s elapsed, no result rows yet” when totals
are unknown. When a positive estimate is available, an optional read fraction
is `read_rows / estimated_rows`. It can decrease as sources appear or exceed
one. Label it as an estimate of **input read**, preserve raw numbers and omit
a misleading percentage if inconsistent. Sorting, joining, aggregation or
delivery may continue after all reads. No completion percentage, ETA or
automatic stall verdict follows from this ratio. Rates require two comparable
samples on one monotonic clock. Silence can also mean consumer backpressure.

Fold deltas before coalescing notifications. `next_snapshot` waits for a
newer sequence or a bounded timeout, returning the current snapshot on timeout.
Slow observers can miss intermediate snapshots. Expose skipped updates and
keep terminal state readable. Cap diagnostic logs and profile detail. The
consumer queue applies real backpressure. Telemetry subscribers must never
block a query, consume its rows or convert a successful query to failure.

## Observing by ID

Inspection is opt-in. Use a separate bounded connection budget with short
timeouts, capped rows and bytes, a minimum polling interval, jitter and
backoff. Share an in-flight poll only within the same authenticated scope,
target and attempt. Stop watches on cancellation, deadline or terminal
evidence. A stale sample carries its age. Do not wake the server on every
`job.snapshot` call. Each poll has its own ID and no inherited target session.

1. Query [system.processes](https://clickhouse.com/docs/reference/system-tables/processes)
   for the exact attempt and authorized user on the known coordinator.
   Return `Running` or `Cancelling` when supported, with elapsed time,
   reads, writes, approximate total and memory where available. A missing
   row means `NotObserved`. Queueing, completion, routing and permissions
   can all affect visibility.
2. For historical evidence look up bounded, scoped
   [system.query_log](https://clickhouse.com/docs/reference/system-tables/query_log)
   rows. `QueryStart` proves a start. `QueryFinish` records server completion.
   `ExceptionBeforeStart` and `ExceptionWhileProcessing` preserve the phase.
   A pending or missing log is inconclusive. Never issue `SYSTEM FLUSH LOGS`
   from the SDK. Preserve conflicting evidence and its timestamps.
3. Return source, observation time, endpoint, covered nodes, missing nodes
   and any `Unavailable`, `Denied`, `TimedOut` or `Ambiguous` reason alongside
   the evidence. A disabled log can be indistinguishable from missing data.
   A control query error only affects inspection. Stop at the observation
   deadline, even if no terminal evidence was found.
4. Cluster scope requires explicit topology and authorization. Separate
   initial rows from children linked by `initial_query_id` and retain the
   child's own node and `query_id`. A Cloud endpoint can reach a different
   replica. Mark uncertain coverage partial. Never silently fan out or
   manufacture a cluster total. Cluster-wide inspection requires a separate
   qualification from single-node lookup.

## Plans, pipelines and measured work

| Question | Explicit operation | Output |
| --- | --- | --- |
| Which scans, filters, joins and aggregations are planned? | `EXPLAIN PLAN json=1` | Ordered step tree, node IDs, descriptions, child plans and optional index details. |
| Which processors and parallel branches would run? | `EXPLAIN PIPELINE`, optionally `graph=1, compact=0` | Text or DOT graph, including fan-in, fan-out and parallel lanes. |
| Which plan did attempt X use? | `inspector.profile(ref).recorded_plan` | The optional `query_plan` from the original log event, with step statistics when present. No SQL replay. |
| Where did X spend time? | `inspector.profile(ref)` | Query log summary, optional ProfileEvents, processor records and sampled memory history of X. |
| What happens if I execute it again with instrumentation? | Separate, future `analyze` operation | [EXPLAIN ANALYZE](https://clickhouse.com/docs/reference/statements/explain) actually executes SQL and discards result rows. Never invoke it as an explanation fallback. |

**Planning.** Accept one supported read request with its original typed
parameters, database, settings and required session context. Use an allowlist
of explain kinds and options. Reject unsupported multi-statements and
non-replayable dependencies before sending. A temporary table on a busy pinned
session cannot be assumed to exist on the inspector. Require an idle matching
lease or report missing context. Treat planning as separate server work with
its own deadline, privileges and costs. No automatic EXPLAIN on slow queries.
Never reconstruct executable SQL from logs.

Return a bounded, caller-visible raw artifact plus optional parsed form,
kind, diagnostic query ID, server version, time, relevant setting overrides
and context differences. Preserve unknown fields. Unsupported syntax or
changed output yields an explicit unsupported or raw-only result. Mark
truncation and refuse a definitive partial graph. Treat DOT as data.
On servers [documenting index diagnostics](https://clickhouse.com/docs/reference/statements/explain)
that require `use_query_condition_cache=0` and `use_skip_indexes_on_data_read=0`,
offer explicit per-diagnostic overrides. Never mutate the original request.

**Captured plan.** Inspect capabilities on the actual node and under the
caller's identity. Check `system.settings` for `log_query_plans` and
`system.columns` for `system.query_log.query_plan` separately. A log table
can be created lazily. A missing or denied probe must not poison a global
capability cache. Key results by endpoint, server build and access scope,
bound their lifetime and invalidate on reconnect or schema mismatch.

For a requested capture, expose the negotiated settings before dispatch.
Use `log_queries=1` and `log_query_plans=1` only with caller opt-in and
permission. A required but unsupported capture fails preflight. Best-effort
mode declares the gap and runs the original request once. Even accepted
settings cannot guarantee later log visibility. Read the exact scoped
terminal [query log event](https://clickhouse.com/docs/reference/system-tables/query_log).
`QueryStart` can have an empty plan. A failed attempt may have a partial
plan without statistics. Return an explicit missing reason if available.
Never substitute a newly explained plan for a missing historical one.

Decode captured JSON independently of `EXPLAIN PLAN json=1`. The
[26.11 probe](02-reference-probes.md#recorded-plan) produced a list of
`Nodes` with `NodeId`, `Children` and `Statistics`. Fresh planning returned
a nested `Plan` with `Node Id` and `Plans`. Preserve the original source,
schema, units and bounded raw representation. Validate references, repeated
IDs, cycles and limits before traversal. A combined display may compare
them, but must label which edges and measurements belong to which run.

**Processor and time-series evidence.** If requested before execution and
permitted, enable `log_processors_profiles` on that attempt. Read
[system.processors_profile_log](https://clickhouse.com/docs/reference/system-tables/processors_profile_log)
where configured. Scope processor IDs and parent links to node and attempt.
Show processor names, input/output rows and bytes, work time and input/output
wait in microseconds. Preserve missing links and parallelism. Waiting for
input suggests upstream delay. Waiting for output suggests downstream pressure.
Neither establishes root cause. Sum of concurrent processor times is not
wall time. A fresh plan can differ after settings, schema, statistics or
replica changes. Never join it to old processors solely by name, position or
coincidentally equal IDs. Keep profiles and plans side by side when identity
cannot be proved. Where available, use
[system.query_metric_log](https://clickhouse.com/docs/reference/system-tables/query_metric_log)
for bounded, timestamped memory and counter samples. Leave gaps visible.
The absence of samples for a short or unlogged query says nothing about
peak memory.

### Operational visibility and privacy

Pass one [Telemetry](../../src/crystal-click/internal/telemetry.cr) to a client or
Cloud profile. Its caller owns it. `snapshot` returns detached cumulative
counters and duration sums. With a shared meter, totals cover all attached
clients. Use `Client#pool_stats` for occupancy on a particular pool.

- Count local operations, dispatched attempts and diagnostic operations
  separately. `operations` includes diagnostics and excludes attempts.
  `count` partitions the fixed kind, transport, status and scope labels.
  A Native operation starts before admission. A dispatch creates an attempt.
  A route rejected during connect has no attempt span.
- `pool_wait_seconds` measures checkout. Native span `checkout_wait` also
  includes connection establishment and Hello. Compare the first-batch
  latency with the operation duration and the snapshot's consumer time.
  An empty query may have no first batch. Concurrent duration sums overlap.
  The HTTP first batch follows validation of the complete response.
- `rows` and `bytes` count delivered data. `confirmed_insert_rows` counts
  requested input in confirmed groups. `insert_count` separates receipt
  status by transport, including validation failures before any attempt.
  Each buffered group contributes one receipt. A local stop and server
  delivery evidence are independent.
- `coalesced` sums missed sequence numbers reported by observers. Two readers
  may report the same gap. Queue depth is the last report from a pool,
  while the peak is the largest observed depth.

With an exporter block, a dedicated execution context consumes a bounded
queue (default 256 spans). A full or closed queue increments `export_dropped`.
An exporter exception increments `export_errors`. `close` stops accepting
exports and discards pending spans without waiting for a running callback.
A permanently blocked callback retains its execution context. Give exporters
their own I/O deadlines. Local counters continue to work.

Exported spans exclude SQL, parameters, endpoint names, credentials, raw
exceptions, logs and plans. Canonical UUIDs require `include_query_ids: true`.
Limit trace access and retention. Raw outcomes and diagnostic artifacts can
contain sensitive data. Treat them separately from operational telemetry.

## Acceptance cases

The [S2 and S3 controls](02-reference-probes.md#native-client) cover Native
local paths. The [S4 checks](02-reference-probes.md#s4-native-inspector)
qualify single-node inspection and logged evidence. [S6](02-reference-probes.md#s6-deployment)
covers route affinity, pre-dispatch failover, buffered HTTP and exporter
isolation. Distributed child attribution and continued execution after
transport loss need separate evidence.

| Test | Required signal |
| --- | --- |
| Aggregate with no early rows, totals initially zero, deltas `10, 15` and estimate increments `20, 80` | Local snapshot before delivery. Read rows 25, estimated input 100. A slow observer sees the same totals and exactly one terminal outcome. |
| Header and empty block, then rows, then server exception or HTTP 200 with late error | Native reports any delivered prefix. Buffered HTTP yields zero callbacks. No successful whole result, replay or poisoned lease. |
| One lease, blocked consumer, simultaneous cancel, timeout and completion | Interruptible I/O, bounded cleanup, one decision and clean next query. An expired attempt cannot cancel its successor. Polls do not queue behind the original lease. |
| Original connection lost, query still running, delayed finish, denied or disabled logs | Preserve local failure, optional running observation and subsequent server evidence independently. Monitoring failure never terminates data work. |
| Two nodes with parent and child, a missing replica and an unrelated reused ID | Keep identity and partial coverage. No false success, duplicate accounting or cross-user attribution. |
| Alter parameters, schema or settings between plan and execution. Remove a processor parent or add an unknown plan field | Preserve context mismatch, raw evidence and incomplete edges. No invented linkage. Assert zero extra executions of the target SQL during inspection. |
| Capture on a capable node, reconnect to a node without the setting, then read an empty start event | Decode the first recorded plan and keep its statistics. No unsupported column query on the second node, stale capability or replay. |
| Missing plan privilege, unsupported options, unresponsive exporter, SQL containing a unique test literal | Bounded diagnostic failure. No fallback to ANALYZE. No literal in default telemetry. |

Recheck reducer and cancellation tests after protocol, scheduler or pool
changes. Refresh identity, plan and profiling controls on server upgrades,
proxy changes, settings or topology changes. Keep unsupported capabilities
disabled until the corresponding behavior is observed.
