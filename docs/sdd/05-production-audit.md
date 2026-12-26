# CrystalClick SDK production audit

**Historical baseline.** This page preserves the findings and reproduction
commands at `7bcf832`. Use [S8 production hardening](06-production-hardening.md)
for the current controls, defaults, qualification results and remaining limits.

**Decision at the audit on 2026-12-26 · Hold a general release.** A supervised pilot can
use uncompressed Native TCP/TLS on a direct endpoint with a fixed, tested
schema, explicit concurrency and memory budgets, and application reconciliation
of uncertain synchronous writes. Keep HTTP writes out of a pilot that
depends on definitive acknowledgement. Treat Inspector results as diagnostic
evidence.

This review covers the [S1–S7 contract](00-crystal-click-sdk.md#delivery-order-and-falsifiers)
at `64bf7fbb13577aadeef5185661f8cc93bcb26797`, plus the qualification changes
in this audit. Runtime SDK code was unchanged. The tests used a clean source
export, public fixtures, Crystal 1.22.3, LLVM 23.1.8, crystal-db 0.13.1 and
macOS 26.7.3 on an Apple M2 Max. All servers and tables were disposable.
The snapshot excludes parallel work on storage readers.

## What to fix before release

**1. Prevent a false HTTP INSERT confirmation.** In a controlled loopback
exchange the peer consumed the request and returned HTTP 200, the matching
query ID and a complete empty chunked body. With no error the receipt was
`Confirmed`. With `X-ClickHouse-Exception-Code: 60` in the initial headers
it was `Unknown`. With the same field declared in `Trailer` and sent after
the final chunk it was **`Confirmed`**. This is a synthetic peer. No tested
ClickHouse server was observed sending that trailer.

`src/crystal_click/http_client.cr` lines 146–155 and 233–288 check the initial
headers and body. Crystal 1.22.3 exposes trailing fields through
`HTTP::ChunkedContent#headers` at EOF. Reject conflicting late evidence before
returning a response. Require `Unknown` after dispatch, one attempt, no replay
and zero callbacks for a SELECT with a late error. Retain positive controls
for ordinary empty acknowledgements and valid chunked data. Until then use
[Native receipts](00-crystal-click-sdk.md#writes-and-acknowledgement) where
this distinction matters.

**2. Bound expanded allocations.** The [shared limits](00-crystal-click-sdk.md#shared-data-contract)
call for charging expanded bytes before allocation. The implemented
[Native profile](00-crystal-click-sdk.md#standalone-native-io) documents an
encoded limit. A 1,012-byte block of 1,000 empty strings passed a 1,100-byte
limit. Just one vector of string references needs 8,000 bytes on this host.
`native/reader.cr` lines 119–125 check the minimum encoded length, then allocate
that vector. `batch.cr` lines 158–186 duplicate the input buffers on admission.
HTTP also retains the body and decoded batches together. This example measures
a lower bound on representation size, without estimating process RSS.

Charge expanded string, key, offset, null and value buffers before allocation.
Cover the exact limit and one over it, many short strings, nested maps,
multiple HTTP blocks and retained batches. Reject the affected block before
publication and recover the lease. Separately measure peak live memory under
real pool and buffered writer concurrency. Until then constrain result shapes,
row counts, block size and concurrent consumers together.

**3. Preserve execution identity.** `HistoryEvent.classify` in `inspector.cr`
lines 21–36 returns `Present` for a finish event at 15 µs followed by a start
event at 20 µs with shared start key 12 µs. It also accepts `QueryStart` paired
with `ExceptionBeforeStart`. A valid pair in reverse input order is present
and duplicate finishes are ambiguous. `execution_profile.cr` lines 23–41 can
use a terminal from a present history to request plan and auxiliary evidence.
These are constructed events. They demonstrate inconsistent classification,
without establishing the frequency of conflicting logs on a real node.

Require `Ambiguous` for incompatible phases or timestamps in either input
order. Preserve the events, suppress terminal attribution, keep a lone valid
terminal usable, and test simultaneous timestamps, stale IDs and missing logs.
Continue to separate local outcomes from history and correlated samples.

**4. Retain HTTP error context.** On all three real servers
`HTTPClient#query` with `SELECT toDate('2024-01-02') AS d` raised a bare
`UnsupportedFormatError` with no callback. The documented `HTTPError` would
carry the query ID, dispatch state and phase. `http_client.cr` lines 72–76
and 103–115 only rescue `Native::FormatError` around the reader.
`native/reader.cr` lines 107–116 raise a separate exception for an unsupported
type. Wrap decoder failures with their cause, preserve consumer exceptions
unchanged and verify the same identity in telemetry. Keep `Date` outside the
type profile until independently qualified.

**5. Check total deadlines during resolution and connection.** Static review
found that `client.cr` lines 341–360 and `http_client.cr` lines 193–205 hand
DNS and connection timeouts to `TCPSocket.new` before the socket is available
for interruption. In the installed Crystal runtime `socket/addrinfo.cr` lines
39–41 limit DNS timeout support to Windows. `crystal/system/unix/addrinfo.cr`
calls `getaddrinfo` directly. `socket/tcp_socket.cr` lines 30–36 pass the same
connect timeout to each address. A slow resolver or several addresses may
exceed a shared deadline. No resolver outage was injected. Exercise a
controllable delayed resolver and two delayed addresses. Verify one terminal
outcome, no post-deadline dispatch, bounded slot recovery and a successful
successor. Document platform limits wherever hard bounds cannot be guaranteed.

## Compatibility and remaining scope

The twelve [qualification drivers](02-reference-probes.md) ran against
**26.9.22.1**, **26.11.1.2919** and **27.1.1.2331-testing**. Server
`revision()` values were 54535, 54516 and 54518 respectively. The SDK still
uses its tested client revisions 54429 and 54459. A server version does not
extend negotiated features. The [macOS arm64 build channel](https://builds.clickhouse.com/master/macos-aarch64/clickhouse)
moves. The tested binary reported `v27.1.1.2331-testing` and Git revision
`dfe42b6c3b729908d37decd3b43787f2dc989428` in `system.build_options`.
Its expanded executable had SHA-256
`57b920b9f25f0fc38832f0b419a4a6bb02fe2a5f496143941aa5c5ce71f10627`.
Pin the executable and requalify a stable release separately.

- **S1 · Native IO.** Both directions passed with short reads, malformed
  blocks, array boundaries and NULL placeholders. A zero-row `id UInt8`
  SELECT emits zero bytes on the two 26.x binaries and exactly
  `01 00 02 69 64 05 55 49 6e 74 38` on the 27.1 binary. The latter is a
  schema-bearing block. The driver verifies the exact bytes, short reads
  and re-encoding separately from clean EOF. Expanded allocation is open.
- **S2 · TCP/TLS.** Both client revisions passed SELECT, trust and hostname
  controls, cancellation, progress, early exit and late failure. Recheck
  cancellation under prolonged contention, stalled DNS and network loss.
  Compression and additional protocol profiles remain outside scope.
- **S3 · Types and delivery.** The bidirectional Native checks covered
  [22 nominal shapes](00-crystal-click-sdk.md#s3-type-profile), five rows and
  eight malformed blocks. S7 exposed a change in type inference. On 27.1
  `if(number % 2 = 0, NULL, concat('b', unhex('00FF')))` produced
  `LowCardinality(Nullable(String))`. The original transfer failed before
  delivery. The explicit control now checks the inferred type and rejection
  with zero rows delivered, then projects `CAST(... AS Nullable(String))`.
  Both 26.x runs retain the original expression. No dictionary decoding was
  added. Dates, decimals, UUIDs and further type trees need their own wire
  tests before advertising broader interoperability.
- **S4 · Inspector.** On each build a slow aggregate exposed progress before
  its first row, separate PLAN and PIPELINE requests, history, processor and
  metric samples, denied access and reused-ID controls over the tested paths.
  `log_query_plans` was absent on 26.9 and present on 26.11 and 27.1. The
  latter two checked measured aggregate statistics from 60 inputs to one
  output. No target replay was observed. Contradictory phases, continued
  server execution after transport loss and distributed attribution remain open.
- **S5 · INSERT.** TCP/TLS, grouped buffering, independent stored values and
  disconnects before upload and after apply passed with no replay. Stress
  the admission and shutdown bounds with overlapping producers and delayed
  acknowledgements. Only synchronous acknowledgement is qualified.
- **S6 · Deployment.** Two local replicas, routing, pinned sessions, TLS,
  HTTP/HTTPS, optional DB, exporter failure and lost replies were exercised.
  The Cloud check used local TLS endpoints. Managed Cloud, real proxies,
  prolonged load, Linux and the advertised minimum Crystal version remain
  unqualified here. HTTP and DB SELECTs buffer results. Apply the HTTP
  restrictions above.
- **S7 · Transfers.** RowBinary matched independent bytes in both directions,
  including 11 malformed inputs rejected. Wide and Compact reads, a quiescent
  catalog, embedded String and JSON readback with `CHECK TABLE`, ordered
  transfers and late source, sink and acknowledgement failures passed. The
  27.1 allowlist addition covers the exact part fixtures tested. Keep the
  [physical reader limits](04-transfers.md#storage-sources) and macOS-only
  embedded publication scope. A confirmed prefix survives a later failure.

## Test coverage

The uninstrumented SDK and integration suites passed **183 examples** in
debug and release. The [combined storage guard](02-reference-probes.md#storage-guard)
passed **296**, including those 183. The optional DB suite passed **4**.
These counts overlap. The loader and client import guards passed in both
import orders. All 15 top-level legacy examples passed semantic compilation.
The full legacy storage suite was outside this SDK audit.

Both four-worker runs passed all 183 examples with the default execution
context resized to four. This samples two test orders and cannot establish
race freedom. The deprecated `-Dpreview_mt` configuration failed to compile
on Crystal 1.22.3 because it lacks `Fiber::ExecutionContext::Isolated`
used by telemetry. Use the current execution context API for this check.

The [audit driver](../../scripts/audit_sdk.py) builds the compiler API index
with the optional DB adapter. It maps constructors and overloads back to
explicit public `def` source locations and instruments a disposable copy.
It records entries by suite and driver. The SDK and integration specs
entered 216 of 254 methods. Adding the DB specs raised the union to 228.
The full matrix entered **247 of 254 (97.2%)**. This inventory used a fixed
`Nullable(String)` projection in the transfer run. The final version-specific
inference check then passed separately on all three servers.

Seven explicit methods had no entry in that run.

- `Capture#inspect`, `InspectionScope#inspect`, `ExecutionProfile#inspect`,
  `Inspector#inspect` and `QueryOutcome#inspect` need assertions that sensitive
  literals and endpoint details stay out of inspection output.
- `PlanGraph#schema` needs expected labels for fresh and recorded graphs.
- `QuerySnapshot#queued_bytes` needs a blocked-consumer test proving inline
  backpressure and no accumulation of a decoded queue.

Separate 27.1 runs passed both scoped gates, 83/83 for S6 and 44/44 for
S7 with 44 adjacent comments. A paired instrumentation control added just
`PlanGraph#schema` to a graph reader. The hit set grew by that one entry.

Generated accessors, macro expansions, private, protected and hidden code,
and the full storage graph are outside the new
denominator. Method entry cannot establish line, branch, assertion or race
coverage. Count diagnostic reproductions and performance workloads separately.
Add fault controls for the five findings above before claiming release
coverage. Exercise debug, release and multithreaded runtimes with repeatable
seeds, the minimum supported compiler, Linux and macOS in CI.

## Documentation quality

With the DB adapter, 90 of 128 indexed SDK types and **171 of 255** explicit
public method declarations had nonempty API comments. The extra declaration
is the abstract `BatchSink#accept`. Across the 21 primary landing cards,
all 21 types and 96 of 104 methods had comments. All eight omissions there
are on `Batch` in `batch.cr` lines 336–358 and `mapping.cr` lines 133–141.
Document constructor invariants, ordinal and duplicate-name lookup, retention,
typed errors and iteration first. Then cover the remaining 76 method and 38
type omissions. Require useful examples and error semantics in review.

All 12 [guide](../sdk-guide.md) snippets type-checked individually. The
combined runtime program passed on each server, including readback of IDs
0, 1 and 2. Its aggregate output checks do not assert every example's output.
The README, examples README and SDD contain additional illustrative fragments
outside the guide check. Classify runnable snippets separately, test their
individual outputs and add a versioned optional DB installation example.

The pre-audit site passed 20,946 local link checks across 138 HTML pages.
Nevertheless 26 pipe tables became plain paragraphs in the five SDD pages.
The [deployment guide](03-deployment.md#choose-a-transport) labels two links
`Client#session` and `Client#inspector` while the generated targets are the
Session and Inspector type pages. `scripts/build_sdk_docs.py` maps by source
filename. Render semantic tables, link to the actual members and test rendered
structure, anchors and navigation on both narrow and wide layouts. A passing
link check proves target existence only.

The local compiler reported that it skipped HTML sanitization without
LibXML2. The optional crystal-db build emitted two deprecation warnings.
Check the publishing toolchain and adapter dependency before release.

## Read performance

The [release benchmark](../../scripts/benchmark_sdk_read.py) ran twice against
27.1.1.2331 on loopback, reversing path order on the second run. Each case
had a separate client process, two warmups and 25 measured iterations. Fresh
Crystal cache builds took 10.52 and 11.14 seconds. Compilation, server startup
and fixture creation are outside read timings. Other workloads shared this
machine. These observations establish a local baseline only.

The [Crystal probe](../../benchmarks/sdk_read.cr) uses one server thread,
a maximum block size of 8,192, two UInt64 fields and one four-byte String.
It verifies every ID in order, the score and tag, final count, and live
delivery outcome and connection reuse. A deliberately wrong score failed
on row zero in all five modes. Live paths include execution, uncompressed
Native TCP, decoding and validation. Decoder cases replay an in-memory file
created by an SDK transfer from the same query. They include validation and
exclude network IO. Reciprocal correctness uses separate ClickHouse oracles.

Each range spans the two runs at **655,360 rows**. The first value in each
range is the smaller measurement, independent of run order. Throughput is
rows divided by median total time. First is median time to reach the first
value check. Tail is nearest-rank p95 of total time. CPU is mean client
user plus system time. Allocation is median Crystal GC allocation volume
per row. RSS is the client process high-water mark including setup.

```text
Path         M rows/s   First ms     Total p50 ms   Total p95 ms   CPU ms      B/row   RSS MiB
Columns     3.72–5.81   5.03–12.32   112.8–176.3    270.6–275.9    65.5–74.2    96.2   6.4–6.5
Rows        3.53–4.30   8.69–13.05   152.3–185.7    254.5–289.6    69.8–87.8    96.2   6.4–8.3
Records     3.40–5.26   5.06–13.42   124.7–192.8    203.4–254.9    68.3–78.0    96.2   6.4–6.5
Native IO  12.53–14.42  0.29–0.31     45.4–52.3      66.5–67.6     44.8–45.1    96.2  65.9–66.0
RowBinary   6.46–8.29   0.73–0.75     79.0–101.5     93.9–179.8    78.3–88.0   175.1  68.6–72.2
```

At 65,536 rows the live modes reached 2.50–3.42 million rows/s and
6.4–7.3 MiB peak RSS. Live RSS stayed below 8.4 MiB at ten times the rows
on this input. Offline RSS grew from 12.8–15.4 MiB to 65.9–72.2 MiB.
It includes fixture creation and retention. Use a file-fed process for a
decoder-only memory comparison. Two sizes cannot prove a memory bound.

**Performance priorities**

1. Start with allocation profiles. RowBinary allocated about 1.82 times
   as many bytes per row as Native IO on this schema. Examine per-cell
   buffers in `row_binary.cr` lines 105–141 and the ownership copies in
   `batch.cr` line 186. Compare fixed-width, long-string, nullable and
   nested inputs before changing ownership. Require byte equality, early
   exit, retained-value safety and the same malformed-input failures.
2. The live winner changed from rows to columns when run order reversed.
   Avoid ranking delivery APIs from these runs. Measure block size, callback
   cost and the synchronized per-row decision in `query_execution.cr` lines
   123–130 and 161–163 while preserving cancellation and prefix counts.
3. Establish workload budgets on a dedicated host before optimizing. Add
   INSERT acknowledgement latency and rows/s by group size, HTTP and DB
   materialization, TLS and WAN latency, concurrent pool saturation, slow
   consumers, cancellation latency, telemetry on/off and an extended soak.
   Use more samples for p99, a pinned prior SDK revision and a matched
   external client control. No production SLO or cross-client speedup follows
   from these measurements.

## Reproduce the audit

Use a clean checkout with public fixtures, Python 3, Crystal, OpenSSL,
libzstd and the optional DB source. Set `CH_A`, `CH_B` and `CH_C` to the
three corresponding local executables and `DB_SRC` to the directory
containing `db.cr`. Verify `local --version` and the testing build identity
before using the results. The scripts do not install or select a default
server. Use a fresh report directory for each snapshot.

```sh
mkdir -p build/sdk-audit
crystal spec spec/sdk spec/integration --order 54459
crystal spec spec/sdk spec/integration --release --order 86019
CRYSTAL_PATH="$PWD/src:$(crystal env CRYSTAL_PATH):$DB_SRC" \
  crystal spec -Dcrystal_click_db spec/db_adapter
python3 -B scripts/audit_sdk.py --db-src "$DB_SRC" \
  --clickhouse "$CH_A" --clickhouse "$CH_B" --clickhouse "$CH_C" \
  --report build/sdk-audit/surface.json
python3 -B scripts/check_s6_coverage.py --gate --db-src "$DB_SRC" \
  --clickhouse "$CH_C" --report build/sdk-audit/s6-27.json
python3 -B scripts/check_s7_coverage.py --gate --clickhouse "$CH_C" \
  --report build/sdk-audit/s7-27.json
python3 -B scripts/check_sdk_examples.py --db-src "$DB_SRC" \
  --clickhouse "$CH_A" --clickhouse "$CH_B" --clickhouse "$CH_C"
python3 -B scripts/build_sdk_docs.py --db-src "$DB_SRC"
crystal run scripts/support/sdk_readiness_probe.cr
python3 -B scripts/benchmark_sdk_read.py --clickhouse "$CH_C" \
  --report build/sdk-audit/perf-forward.json
python3 -B scripts/benchmark_sdk_read.py --clickhouse "$CH_C" --reverse \
  --report build/sdk-audit/perf-reverse.json
```

For the four-worker check, place this file at `audit_workers.cr` in the
root of a disposable checkout.

```crystal
Fiber::ExecutionContext.default.resize(4)
require "./spec/sdk/**"
require "./spec/integration/**"
```

```sh
crystal build audit_workers.cr -o build/sdk-audit/workers
build/sdk-audit/workers --order 2712331
build/sdk-audit/workers --order 642671
```

Run the [combined guard](02-reference-probes.md#storage-guard) separately.
The audit command runs all twelve drivers under method instrumentation
and writes the full hit and omission lists. A zero exit means the commands
completed and produced consistent method IDs. Inspect `uncovered` and `docs`
in the report. The [diagnostic probe](../../scripts/support/sdk_readiness_probe.cr)
prints three observations independently of that metric. On the audited code
the trailer is `Confirmed`, both conflicting histories are `Present` and the
1,012-byte block is admitted. Treat these as reproduction signals to change.
The HTTP Date check requires a real HTTP listener and the query above.

## Release sequence

1. Resolve the acknowledgement, allocation, diagnostic and timeout findings.
   Add specific regression tests, including the adverse cases above. Recheck
   per-attempt delivery and avoid replay on every write path.
2. Publish a supported build, platform, revision, type and transport matrix.
   Automate the combined tests, independent server readback, coverage diff,
   guide execution and rendered documentation checks on each release.
   Gate each advertised capability on its own evidence.
3. Set service-specific latency, allocation and memory budgets and run the
   load matrix. Qualify hosted Cloud or distributed inspection separately
   before promising either. Keep untested profiles out of the support claim.
4. Prepare immutable installation instructions, release notes, compatibility
   policy and rollback to a known revision. The reviewed checkout had no
   tracked CI workflow or local tags. External automation was not inspected.
   `shard.yml` still describes storage only, advertises Crystal >= 1.21.0
   and identifies the shard as 0.1.0. The README uses the moving `main`
   branch. Record an exact release revision and a tested optional DB version.

Refresh this assessment after changes to SDK source, protocol or server
build, runtime, test instrumentation, platform or workload. Keep the old
measurements tied to the source that produced them.
