# S8 · Production hardening

The five [S1–S7 audit findings](05-production-audit.md) now have executable
regression checks. This qualification covers the [SDK contract](00-crystal-click-sdk.md)
on three disposable local ClickHouse builds. Use it to select a tested
profile and set application limits. It leaves the type set, wire revisions,
retry rules and scope of an INSERT acknowledgement unchanged.

## Upgrading an application

1. **Check the block size and retained data.** The new
   [Native limits](../../src/crystal-click/internal/native/limits.cr) apply
   `max_expanded_bytes` per decoded block. By default it equals
   `max_block_bytes` (64 MiB), even when the caller sets a smaller wire
   budget. A block that used to fit can now raise `Native::LimitError`.
   Reduce the result block size or explicitly raise the expanded limit
   after checking your schema and concurrency. The writer still enforces
   encoded size. RowBinary retains its [own limits](04-transfers.md).
2. **Account for buffered HTTP results.** `max_response_bytes` independently
   caps the body and the cumulative Native decoder charges. Both can coexist.
   Raising the per-block limit alone cannot raise the response limit.
   For streaming use the Native client. For a retained file read, share
   one sequential `Native::AllocationBudget` as in the
   [file example](../sdk-guide.md#read-a-file-with-a-known-schema).
   Reserve additional memory for IO, runtime overhead, concurrent requests
   and application retention. These budgets cannot cap process RSS.
3. **Handle dispatch and delivery separately.** Check `HTTPError#phase`,
   `dispatched`, `status` and `cause` for HTTP decoding problems. Treat
   server messages and identifiers as sensitive. Reconcile every `Unknown`
   write using application data before any resend. The SDK never retries a
   dispatched write. [Recovery rules](00-crystal-click-sdk.md#writes-and-acknowledgement)
   apply even when the HTTP status was 200.
4. **Set a total connection budget.** `connect_timeout` spans lookup,
   addresses and eligible routes within the remaining query time. Native
   checkout also consumes query time. Use a Crystal runtime with execution
   contexts for hostnames. Review the [routing limits](03-deployment.md#native-admission-and-routing)
   before configuring DNS, TLS, failover and pool size.
5. **Preserve ambiguous diagnostics.** Store the local outcome separately
   from history. An ambiguous history can explain a mismatch without
   identifying a terminal event. A fresh EXPLAIN cannot fill that gap.

## Failure controls

### HTTP completion

The [HTTP client](../../src/crystal-click/internal/http_client.cr) reads through EOF
and inspects chunk trailers before publishing a batch or confirming a write.
A late exception code or a conflicting identity, format, framing, encoding,
summary or exception tag invalidates the response. A clean response and
unrelated tracing metadata remain usable.

The [controlled peer](../../scripts/check_http_client.py) injects declared
and undeclared trailers, malformed fields and truncated replies. A late
exception produces zero SELECT callbacks and an `Unknown` synchronous
INSERT with its original ID. The [audit reproducer](../../scripts/support/sdk_readiness_probe.cr)
requires `Confirmed` for clean completion and `Unknown` for an exception
in either headers or trailers. A separate proxy discards a successful
reply from a real server. Independent readback checks one applied write
without replay. The synthetic trailer is an injected condition.

### Expanded Native buffers

The [reader](../../src/crystal-click/internal/native/reader.cr) charges metadata,
names, value and null lanes, reference arrays, string storage, map keys,
and conservative allowances for offset scratch space and ownership copies.
[Retained views](07-platform-qualification.md) preserve these logical charges.
Cumulative reservations include temporary storage and are never refunded.
Discard a failed reader and its budget. Prior owned batches remain valid.

The [allocation tests](../../spec/sdk/s8_memory_spec.cr) check the exact
limit, one byte less, missing payloads, nested data and a retained first
batch followed by a rejected second batch. A 1,012-byte block of 1,000 empty
strings exceeds a 1,100-byte expanded allowance. A real Native query also
fails before publication, retires the affected connection and admits a
successful successor. The HTTP controls admit one compact block and reject
two under the same aggregate allowance. The block count is checked before
decoding a further block.

### Inspector attribution

[History classification](01-query-observability.md) checks coordinator,
start key, phases and event times. A terminal earlier than its observed
start or an exception before start paired with a start yields `Ambiguous`
in either order. The [Inspector tests](../../spec/sdk/inspector_spec.cr)
preserve conflicting rows without selecting a terminal, captured plan or
associated counters. Equal timestamps and a single valid terminal remain
usable. The contradictions are constructed controls. Live progress,
PLAN, PIPELINE and logged execution profiles use real servers.

### Decode failures

An unsupported `Date` result from each real HTTP server produces
`HTTPError` with phase `:decode`, status 200, `dispatched == true`, the
request ID and an `UnsupportedFormatError` cause. No batch reaches the
consumer. [Telemetry checks](../../scripts/support/http_client_probe.cr)
compare the same ID on both spans with ID export enabled. Consumer errors
still propagate unchanged. The test exercises unsupported input and does
not add a Date decoder.

### DNS and dispatch deadlines

A [shared dialer](../../src/crystal-click/internal/deadline_dialer.cr) divides the
remaining monotonic budget among eligible addresses. Both transports check
expiry again before dispatch. At most eight isolated DNS lookups run per
process. Cancellation or timeout releases the caller. A blocked OS lookup
keeps its slot until it returns, and its late answer cannot send a request.
If all slots stall, new hostname calls can time out in admission. Plain IP
literals bypass DNS and still require a matching certificate under TLS.

The [deadline tests](../../spec/sdk/s8_deadline_spec.cr) delay resolution
and two address attempts, cancel a waiting caller, occupy all eight slots,
check both transports for a single unsent outcome and verify recovery.
These are controlled delays. Timers depend on runtime scheduling. User
callbacks, a permanently stalled OS service and arbitrary scheduler pauses
cannot be preempted by this contract.

## Qualification and coverage

The 2026-12-26 run used a clean SDK export, public fixtures, Crystal 1.22.3,
LLVM 23.1.8 and crystal-db 0.13.1 on macOS 26.7.3 arm64 (Apple M2 Max).
The [twelve drivers](02-reference-probes.md) use isolated ClickHouse local
processes and loopback servers, including verified TLS and HTTPS.

| ClickHouse build | Profile | Result |
| --- | --- | --- |
| 26.9.22.1 | Direct local server | All twelve drivers and twelve guide examples passed |
| 26.11.1.2919 | Direct local server | All twelve drivers and twelve guide examples passed |
| 27.1.1.2331-testing | Direct local testing build, revision 54518 | All twelve drivers and twelve guide examples passed |

The 27.1 binary reported Git revision
`dfe42b6c3b729908d37decd3b43787f2dc989428`. Its executable SHA-256 was
`57b920b9f25f0fc38832f0b419a4a6bb02fe2a5f496143941aa5c5ce71f10627`.
Keep the [27.1 compatibility controls](05-production-audit.md#compatibility-and-remaining-scope)
for the schema-bearing empty Native block and inferred LowCardinality.
Qualify a stable 27.1 build separately. The tested client revisions remain
54429 and 54459.

| Compiler-indexed SDK inventory including crystal-db | Audit baseline | S8 |
| --- | --- | --- |
| Explicit concrete public methods entered | 247 / 254 | 256 / 256 |
| Public method declarations with documentation | 171 / 255 | 257 / 257 |
| Documented SDK types | 90 / 128 | 129 / 129 |

The [audit driver](../../scripts/audit_sdk.py) instruments a disposable
copy. SDK and integration specs entered 227 methods. Adding the DB specs
raised the union to 239. The complete union includes the server drivers.
All prior method names and overload counts remain in the inventory.
`Native::AllocationBudget` adds a constructor and `charge_bytes`.
The abstract `BatchSink#accept` counts only for documentation. Each explicit
method needs both a local comment and compiler-visible documentation.
The gate fails on missing hits or missing comments.

These are method-entry and documentation presence metrics. They exclude
generated accessors, macro-generated methods, private and hidden code and
the larger storage API. They cannot measure line, branch, assertion or
race coverage. For example, [the slow consumer test](../../spec/sdk/native_client_spec.cr)
checks zero queued bytes during a blocked callback and after completion.
Merely calling that accessor would not establish backpressure.

The SDK and integration suites passed 196 examples in debug and release.
The combined storage guard passed 309 including those 196. The optional
DB suite passed four. Three shuffled runs with four workers passed all
196 each. The separate 27.1 deployment and transfer checks reached 83 of
83 S6 methods and 44 of 44 S7 methods, with all 44 S7 comments present.
These counts overlap. A few schedules cannot rule out races.

The [guide runner](../../scripts/check_sdk_examples.py) executes each
example in its own process with loopback endpoints and a local CA. It
checks individual outputs, internal assertions and stored IDs. The audit
also type-checks all 12 snippets independently. The base profile runs 11
without crystal-db. The [offline builder](../../scripts/build_sdk_docs.py)
checks every local link and fragment, counts rendered tables against the
source and resolves the actual Client method signatures. The
[negative controls](../../scripts/test_sdk_hardening.py) cover missing
hits, inherited comments, changed anchors, broken tables and mixed output.
Both sites contain 30 semantic guide tables. The DB site has 141 HTML
pages and the base site has 133. Browser checks at 360 and 1,440 pixels
cover the landing page and all eight guides, including the two method
links in the deployment table.

## Resource measurements

The [pressure probe](../../benchmarks/sdk_pressure.cr) holds one decoded
8,192-row block per occupied Native lease. A single buffered writer waits
behind the readers with one or four full groups of 8,192 rows. Admission of
another group must fail immediately. A zero-time close reports all pending
rows. Releasing the readers allows one distinct confirmed receipt per group,
an empty pool queue and a successful follow-up SELECT.

| Readers | Pending groups | Peak client RSS, MiB | GC heap in use at the barrier, MiB | Verified rows |
| --- | --- | --- | --- | --- |
| 1 | 1 | 6.44 | 1.20 | 8,192 |
| 4 | 1 | 8.56–8.58 | 2.45–2.52 | 8,192 |
| 1 | 4 | 8.31–8.34 | 2.36 | 32,768 |
| 4 | 4 | 10.16–10.19 | 3.62 | 32,768 |

Each range spans one observation per server build. The heap estimate is
GC heap size minus free bytes after collection. RSS includes the entire
client process. The [independent CLI](../../scripts/benchmark_sdk_pressure.py)
checks row count, unique and contiguous IDs and every corresponding tag.
The fixture uses a Memory table and makes no durability claim.

The [read benchmark](../../scripts/benchmark_sdk_read.py) ran twice on
27.1 testing with reversed mode order, 65,536 and 655,360 rows, two warmups
and 25 measured iterations per case. The probe verifies each value. These
ranges cover both runs at 655,360 rows with two UInt64s and one four-byte
String. First is median time to the first value check. CPU is mean client
time. Allocation is median GC bytes per row. RSS includes fixture setup.

| Path | M rows/s | Median ms | First ms | p95 ms | CPU ms | B/row | Peak MiB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Columns | 3.63–4.94 | 132.76–180.46 | 5.40–10.90 | 286.90–308.63 | 63.54–66.14 | 80.2 | 6.36–6.42 |
| Rows | 3.72–5.19 | 126.35–176.13 | 6.73–10.60 | 171.27–328.89 | 59.87–72.57 | 80.2 | 6.25–6.50 |
| Records | 3.36–4.45 | 147.25–194.86 | 5.54–6.88 | 208.84–298.09 | 82.05–88.40 | 80.2 | 5.92–6.34 |
| Native IO | 15.50–16.34 | 40.11–42.28 | 0.20–0.23 | 49.46–51.23 | 36.13–38.60 | 80.1 | 65.17–65.58 |
| RowBinary | 6.09–6.72 | 97.49–107.64 | 0.80 | 161.19–240.36 | 85.94–95.29 | 175.1 | 68.52–74.94 |

The S8 reader at that revision filled immutable String storage directly. The previous
[audit workload](05-production-audit.md#read-performance) measured about
96.2 B/row for Native paths. This run measured about 80 B/row. RowBinary
remained near 175 B/row. Fresh-cache compilation took 11.64 and 16.93 s.
Other work shared the machine. The variation in wall time rules out a
delivery API ranking or a production latency target from these samples.

## Reproduce

Use a clean checkout, Python 3, Crystal, OpenSSL, libzstd and the public
fixtures. Set `DB_SRC` to the source directory containing `db.cr` and
`CH_A`, `CH_B`, `CH_C` to the three respective executables above.
Verify binary identity before running. Reports and generated pages belong
under the ignored `build` directory. Use distinct Crystal cache directories
when running commands concurrently.

```sh
mkdir -p build/sdk-s8
python3 -B scripts/test_sdk_hardening.py
crystal run scripts/support/sdk_readiness_probe.cr
crystal spec spec/sdk spec/integration --order 54459
crystal spec spec/sdk spec/integration --release --order 86019
CRYSTAL_PATH="$PWD/src:$(crystal env CRYSTAL_PATH):$DB_SRC" \
  crystal spec -Dcrystal_click_db spec/db_adapter
python3 -B scripts/audit_sdk.py --gate --db-src "$DB_SRC" \
  --clickhouse "$CH_A" --clickhouse "$CH_B" --clickhouse "$CH_C" \
  --report build/sdk-s8/surface.json
python3 -B scripts/check_s6_coverage.py --gate --db-src "$DB_SRC" \
  --clickhouse "$CH_C" --report build/sdk-s8/s6-27.json
python3 -B scripts/check_s7_coverage.py --gate --clickhouse "$CH_C" \
  --report build/sdk-s8/s7-27.json
python3 -B scripts/build_sdk_docs.py --output build/sdk-s8/base
python3 -B scripts/build_sdk_docs.py --db-src "$DB_SRC"
python3 -B scripts/check_sdk_examples.py --clickhouse "$CH_C"
python3 -B scripts/check_sdk_examples.py --db-src "$DB_SRC" \
  --clickhouse "$CH_A" --clickhouse "$CH_B" --clickhouse "$CH_C"
python3 -B scripts/benchmark_sdk_pressure.py --report build/sdk-s8/pressure.json \
  --clickhouse "$CH_A" --clickhouse "$CH_B" --clickhouse "$CH_C"
python3 -B scripts/benchmark_sdk_read.py --clickhouse "$CH_C" \
  --report build/sdk-s8/perf-forward.json
python3 -B scripts/benchmark_sdk_read.py --clickhouse "$CH_C" --reverse \
  --report build/sdk-s8/perf-reverse.json
```

Repeat the [combined storage command](02-reference-probes.md#storage-guard)
with seed 54459. Use the [four-worker harness](05-production-audit.md#reproduce-the-audit)
with seeds 2712331, 642671 and 480209. Exercise both base and DB sites and
check the landing page, guide navigation, local table scrolling and the
session and Inspector method targets on narrow and wide screens.

## Release boundary

Requalify on a change to the server build, runtime, protocol, resolver,
decoder, adapter or schema. Run the pressure tests at application-specific
sizes before setting pool limits. Hosted Cloud, distributed attribution,
other operating systems, the minimum advertised Crystal compiler and a long
soak were outside this original S8 run. See [platform qualification](07-platform-qualification.md)
for the follow-up evidence. Crystal reported skipped HTML
sanitization in this build without LibXML2. Use trusted sources locally and
review the publishing compiler before distributing generated pages.
crystal-db 0.13.1 also emits two deprecation warnings.
