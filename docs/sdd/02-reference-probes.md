# ClickHouse reference probes for the SDK

These checks anchor the [architecture](00-crystal-click-sdk.md) and
[query diagnostics](01-query-observability.md) to observed behavior. They ran
on 2026-12-26 with official ClickHouse 26.9.22.1 and 26.11.1.2919 binaries
on macOS arm64. The SDK and storage checks use Crystal 1.22.3. The remaining
probes exercise ClickHouse directly. They do not qualify a network driver,
TLS, HTTP streaming, cancellation, Cloud, distributed queries or general
type coverage.

## Native block

Run the following with Python 3 and `clickhouse` on PATH, or set `CLICKHOUSE`
to an individual binary. Each local invocation uses its own disposable path.
The assertions target these two default format profiles. A new version that
changes the bytes requires inspection before broadening the fixture.

```sh
python3 - <<'PY'
import json
import os
import struct
import subprocess
import tempfile

ch = os.environ.get("CLICKHOUSE", "clickhouse")
print(subprocess.check_output([ch, "local", "--version"], text=True).strip())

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
assert local("SELECT toUInt8(number) AS k FROM numbers(0) FORMAT Native") == b""
sql = "SELECT number % 4 AS k, sum(number) FROM numbers(64) GROUP BY k FORMAT TSVRaw"
plan = json.loads(local("EXPLAIN PLAN json=1 " + sql))[0]["Plan"]
assert "Node Type" in plan and "Plans" in plan
graph = local("EXPLAIN PIPELINE graph=1, compact=0 " + sql)
assert graph.lstrip().startswith(b"digraph") and b"->" in graph
print("Native layout, reciprocal readback, empty stream, plan and pipeline passed")
PY
```

Both builds produced the same 59-byte block. The NULL slot has a physical
value of 7 in this fixture. Another valid encoder may choose a different
placeholder. Compare decoded values across writers and require one physical
slot per row. The two rows are `([0,1], NULL)` and `([1,2], 7)`. The empty
standalone result has zero bytes. A zero-row Native TCP header needs a
separate protocol fixture.

## SDK interoperability

Run from the repository root. The [driver](../../scripts/check_native_format.py)
compiles a [Crystal consumer](../../scripts/support/native_format_probe.cr)
and uses fresh temporary paths for ClickHouse local. Pass `--clickhouse`
once per binary to repeat the matrix. The default is `clickhouse` on PATH.

```sh
crystal spec spec/sdk/native_format_spec.cr
crystal spec --release spec/sdk/native_format_spec.cr
python3 -B scripts/check_native_format.py --clickhouse clickhouse
```

Both official builds passed the following checks for the default standalone
text headers, without compression or a negotiated revision.

| Input | ClickHouse to Crystal | Crystal to ClickHouse |
| --- | --- | --- |
| Two-row reference | Check the 59-byte layout, ordered fields, both array values and NULL semantics | Build columns independently in Crystal. Inspect headers and compare ClickHouse JSONEachRow with the expected rows. |
| Three rows followed by two rows | Generate separate blocks with all three types. Check boundaries, empty middle and last arrays, 0, 255 and NULL. | Write both blocks with distinct nonzero NULL placeholders. Inspect both headers and check the decoded rows in order. |
| Empty standalone stream | No block or inferred schema | An unused writer emits no bytes. ClickHouse returns no rows with an explicit input structure. |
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
partial output failure and rejection of a bad second block. Repeated names
are a Crystal-side check only.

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
Refresh the guard when the source, fixtures, compiler or loader changes.
Refresh server observations when the build, configuration, format options
or projection of system tables changes.
