# SDK platform and sustained-load qualification

## Acceptance boundary

Qualify the minimum compiler declared in `shard.yml` on Linux arm64 and
macOS arm64. Run against real 26.9, 26.11 and 27.1 builds in disposable
loopback directories. Record build identities and distinguish testing builds
from stable releases. A passing local test does not certify hosted Cloud,
distributed query attribution or a production latency target.

* Publish staged part and table directories only through a no-replace
  filesystem operation. Existing empty directories and symlinks must survive.
  Never fall back to a check followed by a replacing rename. Exercise reader
  and writer locks across processes and verify attached parts independently.
* The SDK may borrow bytes from immutable input for the lifetime of each
  column. Mutable caller IO remains isolated. The next read, a closed
  connection, a failed block and garbage collection must leave prior views
  usable. Keep the existing logical allocation limits and detached accessors.
  Check pointer identity as well as decoded values, including binary strings.
* A full soak runs at least 1,800 seconds per server. Concurrent Native
  readers, HTTP queries, acknowledged writes and cancellations must all
  advance. Require independent row and tag checks and drained pools. Reject
  client RSS samples above 128 MiB or a median rise above 16 MiB between
  seconds 60–90 and the last 30 seconds. These are workload-specific guards.

## What a slice owns

The [accessor guide](../sdk-guide.md#keep-a-slice-without-copying-its-payload)
shows how to borrow physical bytes and when to detach them. The important
boundary is the allocation carrying those bytes.

| Input | Where a view points | When data moves |
| --- | --- | --- |
| Native TCP or TLS | An immutable interval of a 16 KiB [receive slab](../../src/crystal-click/internal/native/receive_slabs.cr), a [64 KiB string buffer](08-native-read-cost.md#wide-string-windows-on-linux) or a dedicated allocation | A fragmented read can append into the same allocation. A lane that cannot fit gets contiguous storage. Copy the received prefix once and read the rest straight into that storage. |
| Immutable Native input | An interval of the original binary Crystal String | Decode unaligned UInt64 array ends in place. Allocate schema, headers and indexes separately. |
| HTTP | An interval of the bounded, completed response | Assemble the body, check framing and trailers and validate every block before delivery. The transport and TLS have their own buffers. |
| Arbitrary IO | Private storage filled by the [reader](../../src/crystal-click/internal/native/reader.cr) | Caller-owned mutable IO can be changed or reused. Small strings share private append-only storage. |
| Mutable column factory input | An isolated copy | A caller can still modify the original buffer after construction. |

The SDK never overwrites a live published interval. A copied, unpublished
prefix can be reused for subsequent receives. Crystal's tracing GC keeps the
allocation reachable through a live slice, including an interior pointer.
Releasing a pool lease or closing a client does not release a retained
slice. Dropping the last reference makes storage eligible for collection
and [bounded receive reuse](08-native-read-cost.md#recycling-receive-storage).
There is no explicit free operation or guarantee of immediate RSS reduction.
Retaining one byte can keep the whole response or slab alive. Copy a small
value with `.dup` if its lifetime greatly exceeds that of the query. Raw
pointer mutation and manual freeing are outside this contract.

`Column#string_view` avoids creating a Crystal String. Logical string,
array and map access can materialize values. Public `values`, `offsets`
and `null_map` stay detached. The [Native writer](../../src/crystal-click/internal/native/writer.cr)
can forward original payload lanes directly to IO. RowBinary still has to
change layout and stage validated output. The existing per-block and
aggregate [logical budgets](06-production-hardening.md#expanded-native-buffers)
remain conservative, independent of the number of physical copies.

The [buffer tests](../../spec/sdk/retained_buffers_spec.cr) compare the
addresses passed to the output IO with the input addresses and check exact
re-encoding, every truncated nonempty prefix of the fixture, mutation
isolation, duplicate keys, invalid UTF-8 and empty slots. The
[socket tests](../../spec/sdk/receive_slabs_spec.cr) record transport
destinations with 1, 3 and 65,536 byte read limits. They check rollover,
a 70,000-byte slot, EOF and a pending INSERT reply already in the slab
while the socket itself is idle. A round trip alone cannot prove sharing.

### How much a small view can retain

The [retention probe](../../benchmarks/sdk_retention.cr) creates 64 distinct
immutable Native inputs, each with a 512 KiB filler and one 5–6 byte tag.
It checks that the tag points at the exact end of its input, then keeps
only the views or their detached copies. It validates every tag after GC
and measures again after the array of tags goes out of scope. Each mode
ran in three fresh release processes on each platform.

| Platform | Live views | After dropping views | Live detached copies |
| --- | --- | --- | --- |
| macOS, Crystal 1.22.3 | 32.25–32.26 MiB | 4–8 KiB | 4 KiB |
| Linux, Crystal 1.21.0 | 32.76–33.26 MiB | 0.51–3.03 MiB | 1.51–2.52 MiB |

Values are changes from a warmed baseline in `GC.stats.heap_size` minus
`free_bytes`, after three forced collections per sample. The Linux
processes retained some additional heap even with detached copies.
The comparison illustrates allocation lifetime for an entire frozen input.
It does not estimate the cost of one tag from a 16 or 64 KiB buffer or
promise when the collector will return memory to the operating system.

## Platform and build identity

The 2026-12-26 runs used clean source exports with the SDK changes applied,
the public fixtures and crystal-db 0.13.1. The Linux guests used Ubuntu
24.04.5 LTS arm64, kernel 6.8.0-147-generic, glibc 2.39 and local ext4.
The minimum compiler was Crystal 1.21.0 (`57cf7da50`, LLVM 20.1.8 on Linux,
LLVM 15.0.7 on macOS). The macOS 26.7.3 arm64 runs also used Crystal 1.22.3
and the [three S8 binaries](06-production-hardening.md#qualification-and-coverage).

| Linux ClickHouse | Server revision | Server Git revision | Executable SHA-256 |
| --- | --- | --- | --- |
| 26.9.59.12 stable | 54572 | `e7f9150367502ac54ae5a594f381bda2adaad8b0` | `80d765b2d205c98c87c89ef3618ba4a10f229399ce3d5c6c1edb876d6caf7132` |
| 26.11.32.9 stable | 54547 | `c8f5e28b9f2df2fdb2e03f3f65731e6459658efe` | `9c14cbb0209de4cdc53d42d9b7b4e4313ac2427c86a15190e4dec59072792576` |
| 27.1.1.2336 testing | 54518 | `5f2e91a82b9486d3a1db1f539907aaebf4c7a346` | `a87f0e392272ed8bcca31e2428c7cf2831ec79d76d3825b45af6841f283c823d` |

The stable executables came from the ClickHouse arm64 common-static Debian
packages. The 27.1 testing executable came from a moving master build.
Compare the unpacked executable hash before treating a rerun as a repeat.
Keep the empty Native header and inferred LowCardinality controls specific
to the observed 27.1 builds. Requalify a stable release independently.

### Test scope

The SDK runtime files in these runs match `82cf078`. Debug SDK and
integration runs passed 205 examples on Linux 1.21.0, macOS 1.21.0 and
macOS 1.22.3. The SDK-only release run passed 192 examples and the separate
crystal-db suite passed four in each environment. The combined Linux
storage guard passed 327, including the 205 SDK and integration examples.
On Linux the combined release build also passed all 205 with seed 86019.
Counts overlap. The seven audit controls and fourteen soak-runner controls
also passed on Linux and macOS.

The [four-worker check](05-production-audit.md#reproduce-the-audit) passed
all 205 examples with seeds 2712331, 642671 and 480209 on Linux 1.21.0
and macOS 1.22.3. These schedules sample concurrent execution. The timed
soak below uses cooperative fibers on the default runtime.

The macOS minimum-compiler check also ran Native TCP/TLS, Inspector,
INSERT, deployment, HTTP, crystal-db, transfers and all 12 guide examples
against 27.1.1.2331. Both guide profiles passed on all six binaries with
11 examples per server in the base profile and 12 with crystal-db.

The [instrumented audit](../../scripts/audit_sdk.py) passed all twelve
drivers on Linux with Crystal 1.21.0 and macOS with Crystal 1.22.3, using
each platform's three binaries. Both compiler inventories contained the
same 261 explicit concrete SDK methods. The union of per-stage entries
covered 261/261. The generated API included comments for 262/262 explicit
methods (including one abstract declaration) and 129/129 types. The gate
also type-checked all twelve standalone examples. These counts exclude
generated accessors, hidden and private methods and the wider storage API.
They measure method entry and comment presence. Branch coverage, correctness
of every documented statement and all possible concurrent schedules remain
outside this metric. The documentation compiler reported skipped HTML
sanitization without LibXML2. Use trusted input for these local builds.
The optional crystal-db version produced two deprecation warnings.

### Install and roll back

For the current version, follow the [shard installation guide](../sdk-guide.md#install-the-shard).
The instructions below reproduce the earlier qualification.

The client and codec source for this qualification is
`82cf078f6af0d6a42b973e30502bb99dd72fca64`. This is a local Git identity.
Use a repository that contains the commit. The check used a local Git URL
and Shards 0.20.0 on macOS. It does not establish remote availability or
publish a release. The manifest version alone cannot identify this build.

```yaml
dependencies:
  crystal-click:
    git: file:///absolute/path/to/crystal-click
    commit: 82cf078f6af0d6a42b973e30502bb99dd72fca64
```

Run `shards install` once, check the commit in `shard.lock`, and version
that file with the consuming application. Use `shards install --frozen`
and `shards check` in fresh builds. The optional adapter used crystal-db
0.13.1. Test it with the same application lockfile before rollout.

Two clean consumers installed this revision and the preceding S8 baseline
`ad7e94806ff3e00fe0527092a4b9d8748ec06ab7`. Restoring each manifest and
lockfile in another empty directory with `shards install --frozen --local`
from the populated cache left the locks unchanged. Both passed a binary
String round trip with an embedded NUL. The current client also returned a
read-only slice at the original input address.

Roll back the application and its lockfile together, or redeploy the
previously tested binary. The older baseline lacks the new view accessors
and Linux publisher. Switching only the dependency can break compilation
or disable writes. Stop admitting new writes, drain outstanding groups and
reconcile uncertain receipts before changing versions. Changing the client
does not undo stored rows.

## Operating-system boundaries

The [publisher](../../src/crystal-click/internal/part_writer_infrastructure/part_directory_publisher.cr)
uses `renamex_np(RENAME_EXCL)` on Darwin and
[`renameat2(RENAME_NOREPLACE)`](https://man7.org/linux/man-pages/man2/rename.2.html)
on GNU/Linux. The latter requires the glibc wrapper (2.28 or newer) and
kernel and filesystem support. The stage and destination share a parent.
A pre-existing target, including an empty directory or dangling symlink,
survives a collision. Unsupported operations fail without a replacing
rename. Embedded operations require cooperative local
[advisory locking](https://man7.org/linux/man-pages/man2/flock.2.html).
These tests address visibility across processes. Power-loss durability,
network filesystems, musl and other CPU architectures remain unqualified.

The Linux checks include cooperating readers and writers, reopening a
table, and independent ClickHouse attachment and `CHECK TABLE` for String
and typed JSON parts on all three binaries. The crash worker originally
published an empty signal file briefly. Publishing the completed signal
by rename preserved the phase check in the parent. All four SIGKILL
windows then passed for 25 seeds (54459 through 54483).

On macOS with Crystal 1.21.0, a refused IPv6 connection could return without
a connected peer. The [dialer](../../src/crystal-click/internal/deadline_dialer.cr)
checks the peer inside the original pre-dispatch budget. A loopback test
supplies refused IPv6 followed by a listening IPv4 address. This change
does not retry an already dispatched query.

### Late server exceptions

A six-row `throwIf` query sometimes failed before a complete block was
sent. The stock Linux 27.1 client received zero rows in one of 18 runs,
two rows in ten and three in seven. With the failure at row 65,536 and
1,024-row blocks, all 18 runs received 63,488–65,536 rows before the
exception. The [Native probe](../../scripts/support/native_client_probe.cr)
and [transfer probe](../../scripts/support/transfers_probe.cr) require a
positive prefix of at most 65,536, exact agreement with delivery counters,
server code 395 and successful recovery. A failed file must stay unpublished.
The precise number of rows before a real server error is schedule-dependent.

### Live observation during dispatch

The client can publish an attempt ID before the server registers that ID
in `system.processes`. A Linux run caught this interval with the client in
`AwaitingResponse` and the first observation returning `NotObserved`.
The [Inspector check](../../scripts/support/native_inspector_probe.cr)
allows up to one second for registration or a change in live rows, subject
to the existing Inspector poll interval. It stops on a terminal local
state or any diagnostic error. It still requires two running observations
with increasing counters, separate diagnostic IDs, a stale-ID miss, an
overlapping plan and pipeline, and independent evidence of a single
execution. The public one-sample `observe` behavior is unchanged.

## Read allocation measurements

These are historical results for the retained reader through `dece283`.
See [Native read costs](08-native-read-cost.md) for the subsequent string
index, receive-tail reuse and matched client CPU measurements.

The [release benchmark](../../scripts/benchmark_sdk_read.py) ran against
27.1.1.2331 testing on macOS arm64 with Crystal 1.22.3. It compared the S8
export (`ad7e948`) and the retained reader in forward and reverse mode
order, with two warmups and 25 measured iterations at both 65,536 and
655,360 rows. Each iteration validates two UInt64 values and a four-byte
tag in order on every row. Network paths require a reused connection.
The decoder-only fixture is obtained before timing. The buffered path
also freezes its input before timing.

| Path at 655,360 rows | S8 GC B/row | Retained GC B/row | Retained mean client CPU ms | Retained median wall ms |
| --- | --- | --- | --- | --- |
| TCP columns, materialized tag | 80.16 | 72.17 | 57.57–74.11 | 216.02–361.23 |
| TCP columns, tag view | — | 40.17 | 41.22–48.97 | 92.96–223.02 |
| TCP rows | 80.15 | 72.16 | 68.72–81.50 | 125.84–247.41 |
| TCP records | 80.15 | 72.16 | 72.26–86.28 | 117.92–256.28 |
| Native mutable IO, materialized tag | 80.15 | 68.99 | 42.89–43.89 | 51.42–64.32 |
| Native immutable input, tag view | — | 16.13 | 22.31–24.85 | 26.86–50.73 |
| RowBinary | 175.10 | 151.09 | 93.87–94.16 | 107.53–414.78 |

GC bytes per row are medians from the change in `GC.stats.total_bytes`.
At 65,536 rows the same TCP comparison was 80.25–80.26 B/row for S8 and
40.23–40.25 for tag views. Indexes, metadata and receive storage still
allocate. Materializing a tag loses much of the saving. For mutable Native
IO, mean CPU time rose from 35.31–37.30 ms to 42.89–43.89 ms despite the
lower allocation count. Other workloads shared the host. The wall times
cannot support a general speedup or a comparison with the server's storage
engine.

The [pool pressure probe](../../scripts/benchmark_sdk_pressure.py) ran
each combination of one or four busy readers and one or four queued groups
of 8,192 rows against three versions per platform. All 24 cases drained and
passed independent row, ID and tag checks. Process high-water RSS ranged
from 7.00 to 10.50 MiB on Linux and 6.34 to 10.17 MiB on macOS. These
measurements include fixture setup.

## Sustained workload

The [worker](../../benchmarks/sdk_soak.cr) holds only the first numeric
and string slices from separate Native and HTTP sentinel queries. After
pool reuse, cancellation, draining and a forced collection it checks that
these distinct bytes are unchanged and still read-only.

Each server gets a release worker with four concurrent Native readers and
two connections in the shared pool. Every reader checks all 256 IDs and
tags before pausing for 100 ms. Independent HTTP and sync INSERT loops
pause for one second. A fourth workload waits for server progress, cancels
an aggregate, waits for a terminal server boundary, checks a successor
SELECT, then pauses for 30 seconds. The worker checks that no lease is
busy and no checkout is waiting at completion.

The [runner](../../scripts/soak_sdk.py) starts disposable loopback servers,
checks binary and server versions, and samples each client process roughly
every two seconds. A 30-second progress watchdog applies separately to
reads and writes, with 60 seconds for cancellation. The final CLI query
checks count, exact uniqueness, minimum, maximum and every tag in the
Memory table. This verifies what was stored during the run. It cannot
establish persistence after a restart. The JSON report includes counters,
sampled RSS, window medians and per-operation p95, p99 and maximum
latencies. Percentiles use bounded, rounded-up millisecond buckets.
A sampled peak can miss a short spike.

### Results on Linux with Crystal 1.21.0

All three release workers ran concurrently for at least 1,800 seconds
each. All three passed. Each sent 359 progress events, drained its pool
and preserved both sentinel pairs. RSS changes compare window medians
in MiB. Counts below exclude setup, sentinels and post-cancel probes.

| ClickHouse | Native SELECT | HTTP SELECT | Confirmed batches | Stored rows | Cancellations | Peak RSS, MiB | RSS change, MiB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 26.9.59.12 | 58,701 | 1,749 | 1,651 | 422,656 | 60 | 9.40 | +0.86 |
| 26.11.32.9 | 58,064 | 1,744 | 1,651 | 422,656 | 60 | 9.42 | -0.15 |
| 27.1.1.2336 | 58,698 | 1,749 | 1,655 | 423,680 | 60 | 9.45 | +0.76 |

The independent CLI checks found 1,268,992 rows across the three tables.
Each table had unique, consecutive IDs starting at zero and zero mismatched
tags. The 2,514 client RSS samples stayed within the two workload limits.

| ClickHouse | Native p95 / p99, ms | HTTP p95 / p99, ms | INSERT p95 / p99, ms | Cancel and reuse p95 / p99, ms |
| --- | --- | --- | --- | --- |
| 26.9.59.12 | 77 / 193 | 92 / 233 | 199 / 405 | 626 / 800.0 |
| 26.11.32.9 | 85 / 203 | 119 / 286 | 199 / 415 | 601 / 969.4 |
| 27.1.1.2336 | 76 / 188 | 101 / 206 | 194 / 381 | 631 / 902.3 |

Cancellation includes waiting for progress and the successor SELECT.
With 60 cancellations per build its p99 is the maximum. Other qualification
jobs shared the host. One INSERT took 2.63 seconds and one Native SELECT
took 2.52 seconds. Evaluate the full distribution on representative
hardware before adopting service latency targets.

The 1,800-second worker and all SDK source files stayed unchanged during
the run. The runner's failure cleanup was subsequently checked with a
dead worker and a live sibling on both platforms. It now stops the owned
child directly for compatibility with hosts that limit process-group
signals. A separate 60-second run with this cleanup passed on all three
Linux builds. The smoke run is excluded from the sustained counts.

### Linux rerun for the streaming reader

The [streaming reader](08-native-read-cost.md#streaming-io-without-a-complete-peek)
rerun used the same Linux platform, Crystal 1.21.0, the two stable
executables above and a newer 27.1 testing binary. Run
`SELECT version(), revision()` and check the unpacked executable hash
before comparing a different master build.

| Linux ClickHouse | Server revision | Server Git revision | Executable SHA-256 |
| --- | --- | --- | --- |
| 27.1.1.2343 testing | 54518 | `5990dbacadd0f1d4cfbc52e5301140dd274fb90a` | `99c67ef9c58cfdfd43e41218c59a46963b1cdac90ab149c4f355a6eca1ce43c5` |

The original [Native check](../../scripts/check_native_format.py) expected
zero bytes from an empty SELECT on an unlisted build. Three local runs
on 27.1.1.2343 returned the exact 11-byte zero-row header for `id UInt8`.
Both stable builds returned zero bytes each time. The transfer expression
also inferred `LowCardinality(Nullable(String))` on this testing build
and `Nullable(String)` on both stable builds. The Native check, the
[transfer probe](../../scripts/support/transfers_probe.cr) and the
[part source matrix](../../scripts/check_part_source.py) now include
this exact build. Other 27.1 versions still need qualification.

The first attempt stopped after about 493 seconds with an HTTP error on
26.11.32.9. A concurrent SDK test compilation in the same 8 GiB guest
exhausted memory. Linux killed the compiler shortly after the failure.
The worker reported only the exception class, so the cause of the HTTP
error is unknown. The failed attempt contributes no counts to the rerun.
Use separate guests for large compilations and the timed workload.

With compilation moved to a different guest, all three workers passed
the full 1,800-second workload concurrently in the 8 GiB guest. Each
sent 359 progress events, drained its pool and preserved both sentinel
pairs. Hashes of the SDK source, both test programs and server binaries matched
before and after the run. The workload and limits were unchanged.

| ClickHouse | Native SELECT | HTTP SELECT | Confirmed batches | Stored rows | Cancellations | Peak RSS, MiB | RSS change, MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 26.9.59.12 | 68,301 | 1,791 | 1,716 | 439,296 | 60 | 9.48 | +0.93 |
| 26.11.32.9 | 68,178 | 1,790 | 1,715 | 439,040 | 60 | 9.48 | +0.90 |
| 27.1.1.2343 | 68,284 | 1,790 | 1,716 | 439,296 | 60 | 9.49 | +0.94 |

The independent CLI readback found 1,317,632 rows across the three
tables. In each table the IDs were unique and consecutive from zero
and every tag matched its ID. All 2,565 client RSS samples and the
three window comparisons passed the original limits.

| ClickHouse | Native p95 / p99, ms | HTTP p95 / p99, ms | INSERT p95 / p99, ms | Cancel and reuse p95 / p99, ms |
| --- | ---: | ---: | ---: | ---: |
| 26.9.59.12 | 13 / 34 | 12 / 32 | 64 / 101 | 267 / 306.1 |
| 26.11.32.9 | 13 / 34 | 12 / 35 | 67 / 97 | 265 / 324.8 |
| 27.1.1.2343 | 13 / 34 | 13 / 36 | 64 / 88 | 252 / 380.1 |

The soak exercises TCP receive slabs and complete HTTP bodies.
It does not time the caller-owned streaming IO path. Host load and
the 27.1 testing binary differed from the earlier run, so differences
in counts and latency cannot be attributed to the new reader.

## Reproduce

Use a clean checkout with public fixtures. Install Crystal 1.21.0, the
development files for its runtime and OpenSSL, libzstd, Python 3, OpenSSL
CLI, `ps` and `/usr/bin/time`. Put the chosen Crystal first on `PATH`.
Set `DB_SRC` to the crystal-db source directory containing `db.cr`, and
`CH_A`, `CH_B`, `CH_C` to the three unpacked executables in table order.
For the streaming reader rerun, substitute 27.1.1.2343 for `CH_C`.
Use separate compiler caches for concurrent runs. The servers use fresh
disposable directories, local ports and a test CA. No external account or
existing database is required.

Allow extra memory for the combined SDK and storage spec build. Linux
killed Crystal 1.21.0 during compilation in an 18 GiB guest. In a 32 GiB
guest with `CRYSTAL_WORKERS=3`, the same 337 examples passed with seed
54459. GNU `/usr/bin/time -v` reported 18.08 GiB peak RSS for the
compile-and-test command. This figure describes the build workload.
The client RSS limits above apply only to the running soak workers.

```sh
mkdir -p build/sdk-platform
crystal version
python3 -B scripts/test_sdk_hardening.py
python3 -B scripts/test_sdk_soak.py
crystal spec spec/sdk spec/integration --order 54459
crystal spec spec/sdk --release --order 86019
crystal spec spec/sdk spec/integration --release --order 86019
crystal spec spec/sdk spec/integration spec/offline_catalog_spec.cr \
  spec/compact_columnar_mark_spec.cr spec/embedded_merge_tree_table_spec.cr \
  spec/embedded_merge_tree_json_spec.cr spec/embedded_merge_tree_fault_spec.cr \
  spec/embedded_merge_tree_pk_range_spec.cr spec/writer_infrastructure_refactor_root_spec.cr \
  spec/compact_part_writer_w265_publication_spec.cr --order 54459
crystal build -Dcrystal_click_test_failpoints spec/embedded_merge_tree_fault_spec.cr \
  -o build/sdk-platform/faults
for seed in $(seq 54459 54483); do
  build/sdk-platform/faults --order "$seed" || exit 1
done
python3 -B scripts/audit_sdk.py --gate --db-src "$DB_SRC" \
  --clickhouse "$CH_A" --clickhouse "$CH_B" --clickhouse "$CH_C" \
  --report build/sdk-platform/surface.json
python3 -B scripts/check_sdk_examples.py --db-src "$DB_SRC" \
  --clickhouse "$CH_A" --clickhouse "$CH_B" --clickhouse "$CH_C"
python3 -B scripts/check_sdk_examples.py \
  --clickhouse "$CH_A" --clickhouse "$CH_B" --clickhouse "$CH_C"
python3 -B scripts/build_sdk_docs.py --db-src "$DB_SRC"
python3 -B scripts/build_sdk_docs.py --output build/sdk-platform/docs-base
crystal build benchmarks/sdk_retention.cr --release -o build/sdk-platform/retention
for mode in view dup dup view view dup; do
  build/sdk-platform/retention "$mode" || exit 1
done > build/sdk-platform/retention.jsonl
python3 -B scripts/benchmark_sdk_pressure.py --report build/sdk-platform/pressure.json \
  --clickhouse "$CH_A" --clickhouse "$CH_B" --clickhouse "$CH_C"
python3 -B scripts/soak_sdk.py --require-full --duration 1800 \
  --rss-peak-mib 128 --rss-drift-mib 16 --report build/sdk-platform/soak-linux.json \
  --clickhouse "$CH_A" --clickhouse "$CH_B" --clickhouse "$CH_C"
```

For a short harness check omit `--require-full` and use `--duration 60`
with a separate report. Only Linux, Crystal 1.21.0, one build from each
of the three families and at least 1,800 seconds qualify as a full run.
This classification checks version families. Match the exact hashes
separately. A nonzero exit or a report without `status: passed` fails the
run. The [runner controls](../../scripts/test_sdk_soak.py) exercise missing
or regressing counters, early completion, a dead sibling process, stalled
operations, insufficient samples, threshold violations and bad readback.

To repeat the allocation comparison, run both commands below in each of
two clean exports (the S8 baseline and this revision), with the same
compiler and server executable. Keep each export's reports separately.

```sh
python3 -B scripts/benchmark_sdk_read.py --clickhouse "$CH_C" \
  --rows 65536 --rows 655360 --repeats 25 --report build/sdk-platform/read.json
python3 -B scripts/benchmark_sdk_read.py --clickhouse "$CH_C" --reverse \
  --rows 65536 --rows 655360 --repeats 25 --report build/sdk-platform/read-reverse.json
```

Refresh the affected checks after changing buffer ownership, GC or runtime,
query scheduling, server binary, compiler, transport, filesystem, locking,
schema, row sizes or concurrency. Use deployment-specific limits and a
representative workload before selecting production pool and memory sizes.
