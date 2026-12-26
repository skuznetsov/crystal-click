# ClickHouse reference probes for the SDK

These checks anchor the [architecture](00-crystal-click-sdk.md) and
[query diagnostics](01-query-observability.md) to observed behavior. They ran
on 2026-12-26 with official ClickHouse 26.9.22.1 and 26.11.1.2919 binaries
on macOS arm64. Only the storage guard runs CrystalClick code. The probes
do not qualify a network driver, TLS, HTTP streaming, cancellation, Cloud,
distributed queries or general type coverage.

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

**First S1 test.** Pass the independently generated block to the Crystal
reader. Feed the Crystal writer's output to the `--input-format Native`
command above. Verify both directions and use a second input with an empty
middle array. Mutate the second offset to 1, truncate the final byte and
try a declared count above budget. Each bad block must fail before any row
from that block is published. Run short reads across every header boundary.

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

Observed 70 examples with zero failures, errors or pending examples.
Refresh the guard when the source, fixtures, compiler or loader changes.
Refresh server observations when the build, configuration, format options
or projection of system tables changes.
