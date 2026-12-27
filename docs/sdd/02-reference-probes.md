# ClickHouse reference probes for the SDK

These checks anchor the [architecture](00-crystal-click-sdk.md) and
[query diagnostics](01-query-observability.md) to observed behavior. They ran
on 2026-12-26 with official ClickHouse 26.9.22.1 and 26.11.1.2919 binaries
on macOS arm64. The SDK and storage checks use Crystal 1.22.3. The
[Native client](#native-client) matrix covers two uncompressed TCP/TLS revisions.
The [S4 Inspector](#s4-native-inspector), [S5 INSERT](#s5-native-insert),
[S6 deployment](#s6-deployment) and [S7 transfers](#s7-batch-transfers)
matrices exercise the SDK. The separate
direct SQL probes are server observations. HTTP streaming, managed Cloud
service behavior and distributed query attribution remain unqualified.

The [S1–S7 audit](05-production-audit.md) repeats all twelve SDK
drivers with a third binary, **27.1.1.2331-testing**, and records the
differences. The two-build results and earlier example counts below retain
their original scope. [S8 qualification](06-production-hardening.md) reruns
these drivers after hardening and adds the documentation, method entry and
pool pressure checks. The testing build adds no blanket release guarantee.
The [Linux and minimum compiler matrix](07-platform-qualification.md)
records the additional build identities and the sustained workload.

## Native block

Run the following with Python 3 and `clickhouse` on PATH, or set `CLICKHOUSE`
to an individual binary. Each local invocation uses its own disposable path.
The assertions target the audited default format profiles. Inspect
any new version that changes the bytes before broadening the fixture.

```sh
python3 - <<'PY'
import json
import os
import struct
import subprocess
import tempfile

ch = os.environ.get("CLICKHOUSE", "clickhouse")
version = subprocess.check_output([ch, "local", "--version"], text=True).strip()
print(version)

def local(sql, *options, data=b""):
    with tempfile.TemporaryDirectory() as path:
        return subprocess.check_output(
            [ch, "local", "--path", path, *options, "--query", sql], input=data)

query = ("SELECT [toUInt8(number), toUInt8(number + 1)] AS a, "
         "if(number = 0, CAST(NULL, 'Nullable(UInt8)'), "
         "CAST(7, 'Nullable(UInt8)')) AS n FROM numbers(2)")
block = local(query + " FORMAT Native")
expected = bytes.fromhex("020001010201020007")
assert len(block) == 59
assert block[17:33] == struct.pack("<QQ", 2, 4)
assert block[33:37] == bytes([0, 1, 1, 2])
assert block[-4:] == bytes([1, 0, 7, 7])
assert local(query + " FORMAT RowBinary") == expected
assert local("SELECT a, n FROM table FORMAT RowBinary", "--input-format",
             "Native", "--structure", "a Array(UInt8), n Nullable(UInt8)",
             "--file", "-", data=block) == expected
empty = local("SELECT toUInt8(number) AS k FROM numbers(0) FORMAT Native")
if version in {
    "ClickHouse local version 27.1.1.2331 (official build).",
    "ClickHouse local version 27.1.1.2336 (official build).",
    "ClickHouse local version 27.1.1.2343 (official build).",
}:
    assert empty == bytes.fromhex("0100016b0555496e7438")
else:
    assert empty == b""
sql = "SELECT number % 4 AS k, sum(number) FROM numbers(64) GROUP BY k FORMAT TSVRaw"
plan = json.loads(local("EXPLAIN PLAN json=1 " + sql))[0]["Plan"]
assert "Node Type" in plan and "Plans" in plan
graph = local("EXPLAIN PIPELINE graph=1, compact=0 " + sql)
assert graph.lstrip().startswith(b"digraph") and b"->" in graph
print("Native layout, reciprocal readback, empty result, plan and pipeline passed")
PY
```

The tested builds produced the same 59-byte block. The NULL slot has a physical
value of 7 in this fixture. Another valid encoder may choose a different
placeholder. Compare decoded values across writers and require one physical
slot per row. The two rows are `([0,1], NULL)` and `([1,2], 7)`. The empty
standalone result has zero bytes on the tested 26.x builds. The listed 27.1
testing builds emit a zero-row schema block of 10 bytes for `k` or 11 bytes
for `id`.
The [client fixtures](#native-client) exercise the distinct zero-row Native
TCP header.

## SDK interoperability

Run from the repository root. The [driver](../../scripts/check_native_format.py)
compiles a [Crystal consumer](../../scripts/support/native_format_probe.cr)
and uses fresh temporary paths for ClickHouse local. Run it once per binary with a single `--clickhouse` option. The default
is `clickhouse` on PATH.

```sh
crystal spec spec/sdk/native_format_spec.cr
crystal spec --release spec/sdk/native_format_spec.cr
python3 -B scripts/check_native_format.py --clickhouse clickhouse
```

All three binaries passed the following checks for the default standalone
text headers, without compression or a negotiated revision.

| Input | ClickHouse to Crystal | Crystal to ClickHouse |
| --- | --- | --- |
| Two-row reference | Check the 59-byte layout, ordered fields, both array values and NULL semantics | Build columns independently in Crystal. Inspect headers and compare ClickHouse JSONEachRow with the expected rows. |
| Three rows followed by two rows | Generate separate blocks with all three types. Check boundaries, empty middle and last arrays, 0, 255 and NULL. | Write both blocks with distinct nonzero NULL placeholders. Inspect both headers and check the decoded rows in order. |
| Clean EOF | No block or inferred schema | An unused writer emits no bytes. ClickHouse returns no rows with an explicit input structure. |
| Empty SELECT | Verify the exact version-specific bytes and the 27.1 schema under short reads | Re-encode the 27.1 header byte for byte. |
| Crystal-written zero-row block between ClickHouse blocks | Crystal preserves the mixed stream byte for byte, including the schema block | Check the empty block's header independently. ClickHouse reads all five surrounding rows in order. |
| 2,049 arrays and a 128-byte name | Check multi-byte counts and read across two full offset buffers and a tail | Re-encode the decoded block byte for byte. Compare ClickHouse RowBinary readback with 2,049 independently constructed rows. |

The first three inputs use read caps of 1, 3 and 17 bytes. The large array
uses 17. Inspecting real headers prevents an explicit input structure from
masking a missing column with a default. The driver also rejects decreasing
offsets, a missing final byte and an oversized count before publication.

**Order control.** With default parallel settings, ClickHouse local sometimes
returned the second block first on its own two-block input. In 32 repeats per
build this happened once on 26.9.22.1 and twice on 26.11.1.2919. The JSON
readback uses `max_threads=1, input_format_parallel_parsing=0`. All 32 repeats
per build preserved order under these settings. Compare rows without sorting.
This is a test configuration, with no general SQL ordering guarantee.

The [focused suite](../../spec/sdk/native_format_spec.cr) passed 19 examples
in normal and release builds. It cuts the reference at every nonempty
incomplete prefix, corrupts an offset at a buffer boundary, exercises exact
and exceeded limits, and checks schema drift, detached buffers, early exit,
partial output failure and rejection of a bad second block. The S3 server probe below also exercises repeated names.

### Loader guards

Run each import configuration in a fresh compiler process. From the root,
make the shard's sources visible to consumers. The following commands also
check the legacy examples without linking them.

```sh
export CRYSTAL_PATH="$PWD/src:$(crystal env CRYSTAL_PATH)"
crystal eval 'require "crystal-click/core"
  {% if CrystalClick.has_constant?("Native") || CrystalClick.has_constant?("OfflineCatalog") %}
    {% raise "unexpected dependency in core" %}
  {% end %}
  raise "column" unless CrystalClick::Column.uint8("x", Bytes[1])[0] == 1'
crystal eval 'require "crystal-click/formats"
  {% if CrystalClick.has_constant?("OfflineCatalog") || CrystalClick.has_constant?("BinaryDataType") %}
    {% raise "storage dependency in formats" %}
  {% end %}
  raise "EOF" if CrystalClick::Native::Reader.new(IO::Memory.new).read'
for first in crystal-click crystal-click/formats; do
  if [ "$first" = crystal-click ]; then second=crystal-click/formats; else second=crystal-click; fi
  crystal eval "require \"$first\"
    require \"$second\"
    raise \"catalog\" unless CrystalClick::OfflineCatalog::MAX_PART_CANDIDATES > 0
    raise \"EOF\" if CrystalClick::Native::Reader.new(IO::Memory.new).read"
done
make examples CRYSTAL_FLAGS=--no-codegen BUILD_DIR="$(mktemp -d)"
```

The standalone consumers and both combined import orders compiled and ran.
All 15 top-level legacy examples passed semantic compilation.

## S3 type matrix

Run the [type driver](../../scripts/check_native_types.py) from the repository
root. It defaults to the two versioned paths below and accepts repeated
`--clickhouse` options. The [Crystal fixture](../../scripts/support/native_types_probe.cr)
constructs the writer input independently of the SQL generator.

```sh
python3 -B scripts/check_native_types.py \
  --clickhouse "$HOME/.clickhouse/versions/26.9.22.1/clickhouse" \
  --clickhouse "$HOME/.clickhouse/versions/26.11.1.2919/clickhouse"
```

Both builds passed all [22 shapes](00-crystal-click-sdk.md#s3-type-profile)
with five rows split 3+2. Check SQL output independently as RowBinary,
then compare the Crystal reader's ordered schema and values with the oracle.
Insert an independently constructed zero-row header and cap reads at 1, 3
and 17 bytes. In the reverse direction, decode the Crystal-written blocks
with ClickHouse local and compare RowBinary bytes. Cases include 128-bit
limits, signed zero, NaN payloads, infinities, subnormals, non-UTF-8 strings,
NULLs, empty arrays and repeated map keys.

Eight malformed blocks failed before publication. They cover truncation,
invalid Bool and nullable flags, decreasing or excessive offsets, oversized
string length, short map values and a short UInt128. [Budget tests](../../spec/sdk/native_types_spec.cr)
also cover the 127/128 string-length boundary, physical NULL slots and a
preflight failure that leaves the sink empty.

## Native client

Run the [loopback harness](../../scripts/check_native_client.py) with Python
3.10+, Crystal, the OpenSSL CLI (including `req -addext`) and a ClickHouse
binary with `server` and `client` subcommands. Pass `--clickhouse` once per
build. Without that option the harness uses `clickhouse` on PATH.

```sh
crystal spec spec/sdk/ --order 54459
crystal spec --release spec/sdk/ --order 86019
python3 -B scripts/check_native_client.py \
  --clickhouse "$HOME/.clickhouse/versions/26.9.22.1/clickhouse" \
  --clickhouse "$HOME/.clickhouse/versions/26.11.1.2919/clickhouse"
```

The harness compiles the [Crystal probe](../../scripts/support/native_client_probe.cr),
starts each official server with fresh directories, loopback listeners,
a temporary CA and a certificate for `localhost`. It uses no application
tables. It shuts the server down and removes the temporary root on exit.

| Check | Observed on both builds |
| --- | --- |
| TCP and TLS SELECT | Two ordered rows with scalar, array and nullable values. 26 delivered payload bytes. A second query returned 42 on the reused connection. |
| Verification | The trusted DNS name passed. Both the SDK and a separate Python TLS control rejected an untrusted issuer and a mismatched IP. A missing database user failed Hello before Query. |
| Empty SELECT and metadata | Empty result retained its schema. Two result rows, one total, both extremes and ProfileInfo stayed distinct. Unsupported Date failed before a callback. |
| Early exit and failures | A synchronous break, a consumer exception and a late server exception each allowed a fresh SELECT. The consumer kept its original exception. The server failure retained delivered rows. |
| Parameter upgrade and reuse | A fresh ordinary query used 54429. The first parameter request replaced that connection with a 54459 lease. Repeated and ordinary queries on that lease had fresh IDs. All 22 parameter types were exercised over TCP and TLS. |
| Mapping and ownership | One UInt64 maximum reached scalar, record, row and column APIs. A typed handle and synchronous records agreed. Retained rows and columns survived reuse. Duplicate aliases required ordinal access. Map keys repeated in order. All 256 byte values survived nullable and array string binding. NULL, literal `\N`, empty strings, signed zero, subnormal floats and the largest finite floats stayed distinct. |
| Failure and cleanup | A mistyped record with zero rows failed on its header. Scalars rejected zero rows, two single-row blocks, multiple columns and a lossy type. A throw on row three retained two rows and 16 bytes. Row-loop break and callback failure allowed a fresh SELECT. |
| Cancel before the first result | TCP and TLS on both revisions each exposed positive read progress with zero delivered rows. A separate `clickhouse client` found the exact attempt in `system.processes`. After two cancel calls, the SDK flushed Cancel, drained to EndOfStream, returned one stopped outcome and served a new SELECT on a replacement connection. The original ID disappeared. |

The slow aggregate runs over 500 rows with `sleepEachRow(0.04)`, one thread
and one row per block. The harness waits for a progress marker, checks the
live ID under the same user and only then releases the cancellation step.
The probe must return within ten seconds of the signal. Disappearance alone
would be ambiguous. The harness also accepts a handled Exception as a known
boundary after cancellation. All eight observed cancellations reached
EndOfStream. The data client sends no implicit monitoring SQL.

The [wire tests](../../spec/sdk/native_protocol_spec.cr) use independent
bytes, one-byte reads, truncated prefixes of Hello, Data, Progress,
ProfileInfo, Totals and Extremes, oversized fields,
invalid metadata and bounded exception nesting. The
[client tests](../../spec/sdk/native_client_spec.cr) control scheduling
and partial responses over loopback. They check delta sums of 25 read rows
and 100 estimated rows, unknown estimates, overflow, missed updates, a
blocked consumer, schema drift, stalled IO, cancellation before dispatch,
a stale handle on the same socket and one immutable terminal outcome.
The [binding tests](../../spec/sdk/query_request_spec.cr) check local rejection,
escaped fields, detached input and byte limits. [Mapping tests](../../spec/sdk/mapping_spec.cr)
cover field order, ambiguity, type mismatch, empty results and retention.
The loopback peer also rejects a parameter request on a 54429-only server
before dispatch and interrupts typed delivery inside one block. The full
SDK suite passed 62 examples in each build mode (orders 54459 and 86019).

### Client import guards

Run separately from the formats and storage checks above.

```sh
export CRYSTAL_PATH="$PWD/src:$(crystal env CRYSTAL_PATH)"
crystal eval 'require "crystal-click/client"
  {% if CrystalClick.has_constant?("OfflineCatalog") || CrystalClick.has_constant?("BinaryDataType") %}
    {% raise "storage dependency in client" %}
  {% end %}
  CrystalClick::Client.open { |db| db.close }'
crystal eval 'require "crystal-click/formats"
  {% if CrystalClick.has_constant?("Client") || CrystalClick::Native.has_constant?("Protocol") %}
    {% raise "network dependency in formats" %}
  {% end %}
  raise "EOF" if CrystalClick::Native::Reader.new(IO::Memory.new).read'
for first in crystal-click crystal-click/client; do
  if [ "$first" = crystal-click ]; then second=crystal-click/client; else second=crystal-click; fi
  crystal eval "require \"$first\"
    require \"$second\"
    raise \"catalog\" unless CrystalClick::OfflineCatalog::MAX_PART_CANDIDATES > 0
    CrystalClick::Client.open { |db| db.close }"
done
```

Both standalone imports and both combined orders ran successfully. Refresh
the matrix after changes to packet layout, revision, limits, checkout,
cancellation, TLS, compiler or server. Require explicit requalification for
new result types, compression and authentication profiles.

## S4 Native Inspector

Run the [diagnostic harness](../../scripts/check_native_inspector.py)
with the same prerequisites as the [Native client matrix](#native-client).
It compiles the [Crystal inspector probe](../../scripts/support/native_inspector_probe.cr)
and uses disposable single-node servers with one-second flush intervals
for `query_log`, `processors_profile_log` and `query_metric_log`. A separate
user can select `system.processes` and lacks access to `system.query_log`.

```sh
crystal spec spec/sdk/ --order 54459
crystal spec --release spec/sdk/ --order 86019
python3 -B scripts/check_native_inspector.py \
  --clickhouse "$HOME/.clickhouse/versions/26.9.22.1/clickhouse" \
  --clickhouse "$HOME/.clickhouse/versions/26.11.1.2919/clickhouse"
```

| Control | Observed on 26.9.22.1 and 26.11.1.2919 |
| --- | --- |
| Inspect a bound aggregate while its only data lease is busy | TCP and TLS each saw increasing reads before delivery. The CLI independently observed the same ID, alias and initial user in `system.processes`. A one-hour stale dispatch time missed. The single result was 1770. |
| Fresh planning on the original request | Distinct IDs for PLAN JSON with index overrides, PIPELINE DOT and the data query. Both text modes also passed. A 16-byte JSON limit returned `Truncated` without a graph. |
| History after asynchronous publication | The watch observed disappearance and waited for a logged terminal. One start and one finish with 60 rows read, one result and ProfileEvents. An unlogged successful SELECT had no history after a subsequent logged failure appeared. |
| Execution evidence | Nine processor rows and three metric samples per aggregate in these runs. Parent edges, positive work and timestamped samples were present. Counts and timings are workload-dependent. |
| Capture capability | After log creation, 26.9 rejected required capture and reported a best-effort plan gap. On 26.11 a required capture returned a version 1 recorded plan with an aggregation step reporting 60 input rows and one output row. The earlier start carried no usable plan. |
| Denial, failures and cancellation | The restricted account got code 497 for history and still queried data. A missing table yielded `ExceptionBeforeStart`. A runtime error yielded `ExceptionWhileProcessing`. Cancellation during observation left one stopped outcome and a usable data client. |
| Reuse of one ID | Two executions under the same user returned `Ambiguous` with four visible events. A subsequent use under a different user left only two authorized history events and blocked processor and metric attribution. |
| No replay | After a later logged sentinel, the harness counted exactly one marked target start and finish across all IDs per transport, and one separate PLAN and PIPELINE finish each. No logged ANALYZE, administrative cancellation or log flush was observed. |

The SDK suite passed 92 examples in both debug and release. The
[README example](../../README.md#inspect-a-query) ran against both fresh
servers with only the port adapted. On 26.11 the first best-effort request
reported a plan gap before lazy log creation. Required capture succeeded
in the matrix after the table appeared.

Two details affect the validity of the test. Server-side parameter binding
rewrote queries and removed SQL comments, so the replay check uses a
preserved column alias. Teardown stamped processor rows 170 µs and 178 µs
after the respective finish times in two measurements. An upper bound at
`QueryFinish` incorrectly discarded all nine rows. The client allows one
second for processor teardown and checks for visible ID collisions across
that same interval. The auxiliary logs have no user column. Delayed or
hidden conflicts remain possible. See [identity and limits](01-query-observability.md#s4-native-inspector).

The [inspector](../../spec/sdk/inspector_spec.cr), [plan](../../spec/sdk/plan_graph_spec.cr)
and [processor](../../spec/sdk/processor_profile_spec.cr) specs cover timeout,
interrupted watches, invalid scope, no estimate, changed server Hello, unknown
and malformed graphs, overflows, redaction, missing parents and duplicate
IDs. Run the matrix again after server, log schema, permissions, timing,
protocol, compiler or routing changes. No multi-node qualification follows.

## S5 Native INSERT

Run the [insert harness](../../scripts/check_native_insert.py) with the
[Native client prerequisites](#native-client). It compiles the
[Crystal probe](../../scripts/support/native_insert_probe.cr) and starts
a fresh single-node server per executable. Only disposable MergeTree tables
in those temporary roots receive writes. The CLI reads the rows and logs
through its own connection.

```sh
crystal spec spec/sdk/ --order 54459
crystal spec --release spec/sdk/ --order 86019
python3 -B scripts/check_native_insert.py \
  --clickhouse "$HOME/.clickhouse/versions/26.9.22.1/clickhouse" \
  --clickhouse "$HOME/.clickhouse/versions/26.11.1.2919/clickhouse"
```

| Control | Observed on 26.9.22.1 and 26.11.1.2919 |
| --- | --- |
| Explicit sync mode | The CLI verified server defaults `async_insert=1` and `wait_for_async_insert=0`. Every confirmed attempt logged `async_insert=0` at QueryFinish. |
| Columns, rows and multiple blocks | TCP and TLS returned `Confirmed` for columns, a two-block single query, records and a further INSERT after a parameterized SELECT upgraded the lease to 54459. The ordered main table held exactly IDs 1 through 7 with matching labels. An omitted column received its DEFAULT value. |
| Typed nested records | Independent readback preserved NULL, empty and nonempty arrays, UInt64 maximum, Bool and ordered duplicate Map keys. The CLI checked length and SHA-256 for a 176,000-byte string and a short string. |
| Preflight and sample | A later incompatible block and a target containing RETURNING yielded `NotSent` with no attempt. A mismatched UInt8 input for UInt64 and a missing table yielded `Rejected` with a mapping error and code 60 respectively. |
| Later flush failure | Two batches shared one `Confirmed` receipt. A subsequent group violated a constraint after upload. Its receipt retained code 469 and reported `Unknown`. Only IDs 11 and 12 were present. |
| Concurrent admission | Per transport, eight fibers submitted 256 one-row batches through two pending slots. The client returned 16 distinct confirmed groups at a cap of 17 rows. The CLI found each ID from 0 through 255 exactly once. |
| Loss before upload, TCP | A loopback proxy recognized the specific zero-row Data sample and closed before forwarding it. The attempt returned `Unknown`. No row was present. |
| Loss after application, TCP | The proxy forwarded the sample and withheld every subsequent response. A separate connection observed row 22 before the proxy cut the connection. The ticket resolved to `Unknown`. Exactly one row 22 was present. Both fault cases allowed a fresh SELECT. |
| Backpressure and shutdown | With one pending group allowed in the second fault case, immediate admission of row 23 timed out. A zero-timeout close reported one group, one batch and one row pending. A second close completed with zero remaining work. Row 23 was absent. |
| Replay detection | After a later sentinel appeared in `system.query_log`, the CLI checked initial QueryStart or ExceptionBeforeStart events both by ID and by table. Exactly 54 expected attempts per build appeared once each, including both disconnects. |

The SDK passed 115 examples in debug and release. The
[wire specs](../../spec/sdk/native_insert_spec.cr) also exercise premature
EndOfStream, duplicate metadata, a withheld terminal response, and Progress
followed by Exception while the peer stops reading a 4 MiB block. The
[buffer specs](../../spec/sdk/buffered_inserter_spec.cr) cover admission
during shutdown, byte and age limits, a throwing writer and later arrivals
during flush. The [row specs](../../spec/sdk/insert_rows_spec.cr) cover
the S3 mappings and owned values. The [README example](../../README.md#native-insert)
ran with only the port adapted on both builds. The CLI found the three
expected rows.

These checks cover synchronous uncompressed writes to a direct server.
The TCP proxy deliberately depends on the 54429 sample framing. Repeat
after changes to the server profile, client revision, packet layout, IO
buffers, OpenSSL, scheduler, timeout handling or queue implementation.
See [delivery semantics](00-crystal-click-sdk.md#writes-and-acknowledgement)
before interpreting any receipt as evidence of applied rows.

## S6 deployment

Run from the repository root. Set `CH_A` and `CH_B` to absolute paths to the
two ClickHouse executables and `DB_SRC` to the `src` directory of an installed
crystal-db shard. The checks used crystal-db 0.13.1. Each driver compiles its
Crystal probe, creates disposable loopback servers with temporary storage and
test certificates, then stops them. No credentials or external service are
required. Keep simultaneous Crystal builds in separate caches.

```sh
crystal spec spec/sdk --order 86019
crystal spec spec/sdk --release --order 86019
python3 -B scripts/check_deployment.py --clickhouse "$CH_A" --clickhouse "$CH_B"
python3 -B scripts/check_http_client.py --clickhouse "$CH_A" --clickhouse "$CH_B"
python3 -B scripts/check_db_adapter.py --db-src "$DB_SRC" --clickhouse "$CH_A" --clickhouse "$CH_B"
mkdir -p build
python3 -B scripts/check_s6_coverage.py --gate --report build/s6-coverage.json \
  --db-src "$DB_SRC" --clickhouse "$CH_A" --clickhouse "$CH_B"
python3 -B scripts/build_sdk_docs.py --db-src "$DB_SRC"
```

The [deployment contract](03-deployment.md) defines which results may be
promoted. Both server builds passed these controls.

| Control | Observed result |
| --- | --- |
| [Two servers](../../scripts/check_deployment.py) with independent route markers | Repeated reads alternated 1 and 2, including column and record delivery. The second pair reused the matching sockets. Four separate plans reached the intended coordinator. Two stopped consumers occupied two slots. A third request waited with no query ID, then completed. |
| Ordered failover and terminal failures | A refused dial fell through to the second server only when enabled. Authentication and hostname failures did not advance. A malformed Hello was terminal in the local spec. |
| Session ownership | A setting, a temporary table, two writes and a parameterized read shared one connection. After a server exception the next call failed before dispatch. The parent saw its original setting and no temporary table. |
| Lost routed Native acknowledgement | A relay cut the response after the row was visible. The receipt was `Unknown`. Independent row and INSERT start counts were 1 on the selected server and 0 on its alternate. |
| Service profile | Both verified TLS and HTTPS returned expected values through the Cloud constructors and the [read-only check](../../scripts/check_cloud.cr). Untrusted issuers failed. Proxy inspection was refused. Only local listeners were used. |
| [HTTP](../../scripts/check_http_client.py) and HTTPS | Real reads returned 0 through 4. Zero rows, quoted and nullable parameters, arrays, literal exception text and binary String bytes survived. A query throwing at row 65,536 returned code 395 with zero callbacks. Both certificate failures were rejected. |
| HTTP writes | A confirmed write stored 7 and 8. A relay consumed a second successful server response and dropped it. The SDK returned `Unknown`. The final sorted values were 7, 7, 8, 8. The two reads, failed read and two writes each had exactly one logged start by ID. |
| [DB adapter](../../scripts/check_db_adapter.py) | A late exception exposed zero result sets. The next query succeeded. A confirmed write and a lost response after apply each produced one logged start. The uncertain row was present exactly once. |
| Operational telemetry | A blocked exporter filled the bounded queue. Queries completed while spans dropped. A throwing exporter incremented its error counter. Tests checked omitted literals and IDs, per-attempt timing, queue pressure, coalescing, and receipt counters independently of local operation status. |

Scripted HTTP peers also exercised chunked framing, missing identity, a
different ID, an invalid empty result, truncated and unframed responses,
conflicting schemas, late tagged and legacy errors, redirects, encoding,
body and block limits, slow delivery, disconnects and consumer failure.
A valid String containing exception text remained data on both real builds.

### Coverage and documentation checks

The [coverage driver](../../scripts/check_s6_coverage.py) instruments a temporary
copy of the declared SDK surface and runs the SDK and DB suites plus all
three deployment checks. The final run observed 83 of 83 explicit public
method and constructor entries, including overloads, with 143 SDK and four
DB examples passing. The initial expanded run found two uncovered routed
read methods. Adding distinct column and record witnesses closed both gaps.
The gate fails for missed entries, missing inputs and failed commands. It
refuses to certify a run that skips the integration checks.

The JSON report lists the selected files, classes and methods, hits and
misses. The scope excludes generated accessors, private, protected and
`:nodoc:` declarations. Entry counts say nothing about line or branch
coverage. Require the behavioral assertions above as well. Repeat the
instrumented run when the SDK, compiler, driver or server changes.

The [documentation builder](../../scripts/build_sdk_docs.py) generates the
API from the Crystal loaders and comments, type-checks the
[guide examples](../sdk-guide.md) without network calls, and checks local
links and anchors across the guide and generated API. In a separate runtime
check all eight examples available at S6 ran on both builds with only the
loopback ports and test CA substituted. Omit `--db-src` for the base profile. Open
`build/sdk-docs/index.html` locally. Rebuild after source or guide changes.

## S7 batch transfers

The [contract and recovery guide](04-transfers.md) describes what each
receipt proves. Run the checks in a checkout with the public part fixtures,
Crystal, Python 3, OpenSSL, libzstd and both official ClickHouse executables.
The embedded matrix runs on macOS and Linux with glibc and a local filesystem
supporting exclusive rename and advisory locks. The tests use disposable local
stores and isolated loopback servers. No existing service credentials or
tables are needed. Set `DB_SRC` to a crystal-db source directory containing
`db.cr` or omit the optional adapter flag.

```sh
CH_A="$HOME/.clickhouse/versions/26.9.22.1/clickhouse"
CH_B="$HOME/.clickhouse/versions/26.11.1.2919/clickhouse"
crystal spec spec/sdk spec/integration --order 54459
crystal spec spec/sdk spec/integration --release --order 86019
for check in row_binary part_source embedded_batches transfers; do
  python3 -B "scripts/check_$check.py" --clickhouse "$CH_A" --clickhouse "$CH_B"
done
python3 -B scripts/check_s7_coverage.py --gate --report build/s7-coverage.json \
  --clickhouse "$CH_A" --clickhouse "$CH_B"
python3 -B scripts/build_sdk_docs.py --db-src "$DB_SRC"
python3 -B scripts/check_sdk_examples.py --db-src "$DB_SRC" \
  --clickhouse "$CH_A" --clickhouse "$CH_B"
```

| Independent check | Observation on each build |
| --- | --- |
| [RowBinary](../../scripts/check_row_binary.py) | All 22 fields and five ordered rows matched in both directions against ClickHouse local and independent fixture bytes. Batch limits of 1, 3 and 17 rows with matching short-read caps in bytes, empty input and 11 malformed records exercised the decoder. |
| [Part reader](../../scripts/check_part_source.py) | ClickHouse attached and checked copies of two Wide fixtures. Eight nullable strings and seven arrays matched. Each build then created Wide and Compact parts. Five ordered rows per layout and five rows through the quiescent Atomic catalog matched SQL. Compact admitted UInt64, String and Nullable(UInt64). Selecting Array(String) failed before the first row. |
| [Embedded writer](../../scripts/check_embedded_batches.py) | ClickHouse attached copies of a three-row String part and a two-row JSON part. It read all eleven declared scalar path types, including boundary integers and binary text, and returned success for each part from CHECK TABLE. |
| [Server transfers](../../scripts/check_transfers.py) | TLS SELECT, Native and RowBinary files, TLS and HTTP INSERT, two-lease direct movement and embedded reopen preserved seven ordered rows. The independent client and Python bytes agreed on NULLs, embedded zero and invalid UTF-8, empty arrays and repeated map keys. |
| Late input or output failure | Truncating the last RowBinary row preserved six confirmed rows in groups of three. A constraint on the second INSERT left IDs 0 and 1, a stopped source and no busy leases. A late SELECT exception left no published file. A Native sample mismatch was rejected before upload. |
| Lost response after apply | A separate connection observed the first row before the relay disconnected. The sink reported Unknown, left the next record unread and returned one attempt. The independent readback found exactly the value 22 and one matching query start. No automatic replay. |

The part reader check alone also passed against ClickHouse local 26.7.1.1315.
The other S7 checks cover the two builds listed above.

[File tests](../../spec/sdk/batch_file_spec.cr) cover nonzero IO positions,
headerless empty input, schema-only Native output, cuts between records,
limits, partial writes, dangling symlinks and a competing creator.
[Transfer tests](../../spec/sdk/transfer_spec.cr) exercise concurrent claims,
early break, schema drift including terminal metadata, and receipt exhaustion.
[Storage tests](../../spec/integration/part_source_spec.cr) retain detached
values across mixed parts and split marks. The [embedded controls](../../spec/integration/embedded_batches_spec.cr)
flip a checksum byte in a later part without changing its size. Only the
first part reaches the sink. They also test a refusing sink and two handles
on the same locked table.

The [coverage gate](../../scripts/check_s7_coverage.py) instruments a private
copy, runs the SDK and integration suites and repeats all four external
checks. Its initial run found one missed entry, the checksum evidence
accessor. The added assertion compares the level with the physical reader.
The final run exercised 44 of 44 explicit public concrete methods and
constructors in the S7 scope, counting overloads separately. Each had an
adjacent API comment. The gate tracks entries and comment presence. It
excludes abstract, private, protected, generated and `:nodoc:` declarations.
It does not measure line coverage, branch coverage or comment quality.

The [example driver](../../scripts/check_sdk_examples.py) runs the guide
against both loopback instances, substitutes the ephemeral listener ports
and test CA and independently reads the three inserted IDs. The documentation
builder itself stays offline. Its searchable index includes the SDK storage
adapters. The examples load the complete storage library. Fresh consumers
loaded core, formats, client and storage separately and combined client and
storage in both orders. Repeat after compiler or loader changes.

## Live observation

Use a disposable, single-node test server with two connections under the same
user. The local runs used separate temporary roots, loopback listeners, the
[benchmark server configuration](../../scripts/parallel_scan_benchmark.py)
with `query_log` and `processors_profile_log` flush intervals of 3000 ms, and
a dedicated `processors_profile_log` table in `system`. No user tables are
needed. Start with an empty test root to observe lazy table creation.
Do not flush logs between probes.

On the first connection, pass a fresh `--query_id` to `clickhouse client`.
Use its value as the bound `{qid:String}` parameter on the second connection.

```sql
SELECT sum(number + sleepEachRow(0.04))
FROM numbers(32)
SETTINGS max_threads=1, max_block_size=1, log_queries=1, log_processors_profiles=1
```

Poll the following during execution at roughly 100 ms intervals in this short
test only. The production inspector must have its own rate and cost limits.

```sql
SELECT is_initial_query, query_id = initial_query_id, elapsed,
       read_rows, total_rows_approx, memory_usage
FROM system.processes
WHERE query_id = {qid:String} AND user = currentUser()
```

Once the first connection returns, check the live view again, then check
`EXISTS TABLE system.query_log`. When available, poll for up to ten seconds
for the terminal row. Check for the processor table separately. The examples
use unique IDs in a private instance. Shared deployments also need the node,
time and identity restrictions in the [inspector contract](01-query-observability.md#observing-by-id).

```sql
SELECT type, read_rows, result_rows
FROM system.query_log
WHERE query_id = {qid:String} AND is_initial_query = 1
ORDER BY event_time_microseconds, type
```

```sql
SELECT count(), countIf(elapsed_us > 0), countIf(notEmpty(parent_ids)),
       countIf(input_wait_elapsed_us > 0), countIf(output_wait_elapsed_us > 0)
FROM system.processors_profile_log
WHERE query_id = {qid:String}
```

| Control | Observation on both builds |
| --- | --- |
| Slow aggregate | Multiple live observations with increasing reads before the sole result, 496. The process then disappeared. The fresh log table was initially absent. Later `QueryStart` and `QueryFinish` appeared with 32 rows read and one result row on finish. |
| Processor log | Nine processor rows in these runs. Some had parent links and nonzero input or output wait. Counts and timings depend on the build and scheduling. |
| `SELECT 42 SETTINGS log_queries=0` with a new ID | Result 42. No corresponding history row was observed even after the next logged control appeared. |
| `SELECT throwIf(number=2) FROM numbers(4) SETTINGS max_block_size=1, max_threads=1, log_queries=1` with another ID | Client failure and a `QueryStart` followed by `ExceptionWhileProcessing`. |

## Recorded plan

After log creation, check the following independently. If either check fails,
keep this capability unqualified. Do not send the optional setting blindly.

```sql
SELECT count() FROM system.settings WHERE name = 'log_query_plans'
```

```sql
SELECT count() FROM system.columns
WHERE database = 'system' AND table = 'query_log' AND name = 'query_plan'
```

Both returned 0 on 26.9.22.1 and 1 on 26.11.1.2919. On the latter, run a
fresh slow aggregate with `log_query_plans=1` added to its settings. After
the log becomes visible, inspect the corresponding events.

```sql
SELECT type, toJSONString(query_plan)
FROM system.query_log
WHERE query_id = {qid:String} AND is_initial_query = 1
ORDER BY type
```

The start plan was `{}`. The finish plan contained `Nodes` with child IDs,
stage timing and I/O statistics. The aggregation step read 32 rows and
produced one. The same build returned a different JSON structure for a
fresh `EXPLAIN PLAN json=1`. Treat the two as separate schemas. Do not infer
a version threshold from these two samples.

## Storage guard

On a clean archive of `040ae91`, Crystal 1.22.3 ran the following checks.

```sh
crystal spec spec/offline_catalog_spec.cr spec/compact_columnar_mark_spec.cr
```

Observed 70 examples with zero failures, errors or pending examples. S1
repeated that guard and also ran both files with `spec/sdk/native_format_spec.cr`
in one process on a clean export of `329afc8` plus the S1 sources and tests.
All 89 examples passed.

S2 ran the following on a clean export of `a7ff868` plus the client sources
and tests. All 110 examples passed in one process. The separate SDK runs
also passed with shuffled orders 54429 and 86019. Use distinct
`CRYSTAL_CACHE_DIR` paths for simultaneous spec commands. Two overlapping
invocations once lost the shared `crystal-run-spec.tmp` before execution.

```sh
crystal spec spec/sdk/ spec/offline_catalog_spec.cr spec/compact_columnar_mark_spec.cr
```

S3 repeated the combined command with `--order 54459` on a clean export
of `3eeb511` plus the S3 sources and tests. All 132 examples passed.
Client and formats isolation and both storage import orders also passed.
Keep the cache in a directory whose absolute path does not start with the
checkout path. Crystal 1.22.3 shortened a sibling `export-cache` path
relative to `export` and failed to emit objects. A separate `guard-cache`
directory resolved that build failure.

S4 repeated the combined command with `--order 54459` on a clean export
of `2dd05a1` plus the S4 sources and tests. All 162 examples passed.
Both standalone imports and both storage import orders passed.

S5 repeated the combined command with `--order 54459` on a clean export
of `901ee8a` plus the S5 sources and tests. All 185 examples passed.
Client and formats isolation and both storage import orders passed.

S6 repeated the combined command with `--order 54459` on a clean export
of `937bfd6` plus the S6 sources and tests. All 213 examples passed, including
70 storage guards. The 143 SDK examples also passed in release mode with
`--order 86019`. Client and formats isolation and both storage import orders
passed.

S7 extended the guard to embedded table behavior and SDK integration tests.
On a clean export of `1580a67` plus S7, all 296 examples passed with this
command, including 183 SDK and integration examples.

```sh
crystal spec spec/sdk/ spec/integration/ spec/offline_catalog_spec.cr \
  spec/compact_columnar_mark_spec.cr spec/embedded_merge_tree_table_spec.cr \
  spec/embedded_merge_tree_json_spec.cr spec/embedded_merge_tree_fault_spec.cr \
  spec/embedded_merge_tree_pk_range_spec.cr --order 54459
```

Refresh the guard when the source, fixtures, compiler or loader changes.
Refresh server observations when the build, configuration, format options
or projection of system tables changes.
