# Native read costs

## Acceptance conditions

Use the [previous qualification](07-platform-qualification.md#read-allocation-measurements)
as a historical observation. Rebuild the S8 reader (`ad7e948`), retained
reader (`dece283`) and candidate with one compiler. Compare client CPU and
GC allocation deltas at the same row count, schema and validation level
on isolated loopback servers. Separate String materialization from byte
views and compare a mixed-width workload as well as the four-byte tag.
The target is lower TCP view allocation and lower mutable-IO CPU than
the retained reader. Do not infer server CPU, RSS or universal throughput
from these metrics.

Keep the public API, canonical length validation, S8 budget rules and
failure semantics. Preserve retention across later reads, source mutation
and collection. Check fragmented input, nonuniform and empty strings,
multi-byte lengths, slab rollover, hidden NULL slots, duplicate keys,
flattened values and exact re-encoding. The old representation is the
rollback point if ownership, limits or value equivalence fail.

### Streaming follow-up

Compare mixed and fixed no-peek reads against `a716008`. Reduce calls
into the underlying IO and require a corresponding reduction in measured
client CPU before adopting a new path. Check the same values in the same
order, retain the packed layout, preserve exact wire and expanded charges
and never consume bytes from the next lane or block. Exercise short reads,
truncated and noncanonical lengths, empty slots and a one-byte-short budget.
Keep the long Linux TCP/HTTP workload separate from the direct IO check.

### Native TCP follow-up

Use `69fd718` as the control. Profile a reused connection, then alternate
release builds against the same server with the same validated rows.
Measure mixed and fixed tags separately on 26.9, 26.11 and 27.1. Require
lower client CPU on both profiles and lower GC bytes for mixed tags.
Count copies in a separate instrumented run so the counters cannot
explain a timing difference. Preserve typed bounds and nominal checks,
retained read-only slices, canonical prefixes, the next packet and
exact wire, expanded and cumulative limits even on fragmented reads.

### First-lane copies and segment lookup

Use `ab6525e` as the control for this follow-up. Reduce the bytes copied
when a final String column reads into the next Data block. A prediction
may shorten a refill only. It must never change the logical cursor,
budget, validation or ownership of any byte. Check a sudden change of
string width and fragmented, truncated or differently shaped tails.
Require fewer measured copies without a systematic increase in transport
reads on the repeated mixed and fixed scans. Check CPU on unmetered builds.

For string lookup keep random indexing, negative indices and independent
concurrent readers. Exercise the existing `string_view(i)` loop, segment
transitions and an allocation reused after a dedicated value. Reject
shared mutable cursors and an added per-slot directory. Keep a change
only if the measured benefit survives a matched comparison.

### Receive storage lifetime

Compare with `4064f57` on the same validated Native queries. Separate
fresh receive storage from copied prefixes, string indexes and detached
values. A pool hit must avoid a real allocation. Check process CPU, GC
bytes and peak RSS independently. A lower allocation counter alone
cannot justify unbounded retention or a slower reader.

An owned batch, a row, a column or just an interior read-only sub-slice
can survive every subsequent receive, lease return, client close and GC.
Returning from a callback cannot release borrowed bytes. A finalizer
on a separate owner is insufficient. Reject any strategy that reuses
an exposed range without a lifetime guarantee. Unpublished scratch
can be recycled only after the last internal read, preserving pending
packet bytes and independent Totals and Extremes. Check fragmentation,
mixed consumers, retained values, failure and cancellation, and exact
budget limits. Fall back to owned storage when eligibility is uncertain.

### Linux CPU on wide blocks

The regression case is a validated Native TCP scan of 655,360 rows
with mixed tags and `max_block_size=65536`. Compare `650ee73`, its
cache-disabled build and the candidate against the same real server.
Profile client work separately from timing. Require lower client CPU
than the recycling reader, check against the uncached control and keep
the allocation advantage. Also measure fixed tags and 8,192-row blocks.
Keep the idle cache bound, GC reachability of interior slices, the
unchanged wire and allocation budgets, and the scalar error path for
split and invalid slots. Reject a gain from skipping row validation,
omitting collection time, or limiting the lifetime of returned views.

For the follow-up against `2268a41`, verify the actual block counts on
every scan. Require ten full blocks at 65,536 rows, plus separate
small-block and partial-tail controls. Compare both tag profiles with
the same harness, alternate process order, and report client CPU,
wall time, peak RSS and GC allocation including refill-heavy samples.
Keep the allocation advantage over a cache-disabled build. Changing
slab ownership or shortening a returned slice's lifetime is out of scope.

### Reuse stability and GC cost

Compare against `7553dd7` with identical row and block checks. Measure
GC bytes across all queries, the distribution of misses by size and
client CPU including collection. Separate instrumentation from timings.
Keep the 4.5 MiB idle payload ceiling and the existing GC fallback.
Do not force collections, attach finalizers to detached owners or
expose stale bytes to a reader. A callback can retain a slice before
raising. Copying pending bytes into a dedicated lane must not allow a
later refill to overwrite a published range. Check failed callbacks,
partial reads and interior views under competing readers and GC.

## Where the allocations went

The benchmark scans 655,360 rows with 8,192 rows per block. It checks
both UInt64 columns and every tag in order. The fixed profile alternates
`even` and `odd!`. The mixed profile alternates `even` and `odd-value`.
Both columns of numbers and the tag are read on every path.

On arm64, a `Bytes` is a 16-byte slice descriptor. Returning one by value
does not require an allocation per lookup. Keeping an `Array(Bytes)` with
one entry per tag did require a backing array proportional to row count.
A frozen input isolated that cost at about 16.13 GC bytes per row even
with the input itself outside the timer.

For the former receive path, a separate deterministic replay of 80 fixed
blocks through `ReceiveSlabs` over memory gave the following breakdown.
The probe counted each 16 KiB slab, every dedicated allocation and each
already received prefix in `take_bytes` before reading the remainder.

| Component | Bytes per row | How to check |
| --- | ---: | --- |
| Two UInt64 lanes | 16 | Two 8-byte values |
| Tag on the wire | 5 | One length byte and four payload bytes |
| Retained slice table | 16 | `sizeof(Bytes)` per physical string |
| Prefix stored twice | 3.009 | Sum of `filled - cursor` on dedicated reads divided by row count |
| Remaining costs | about 0.14–0.17 | Headers, slab slack, container and GC overhead |

The replay reserved 8.025 slab bytes and 16.001 dedicated bytes per
row in total. Adding the table and the remaining container overhead
gave about 40.15 GC bytes per row. The copied prefix is already included
in the 8.025 slab bytes. Real socket fragmentation can change its size.
The live TCP results below measure GC bytes directly.

## Reader changes and failure boundaries

* [StringLane](../../src/crystal-click/internal/string_lane.cr) retains one
  segment per consecutive interval in a backing allocation. Equal byte
  lengths use a stride. At the first different length the lane allocates
  an end per slot, originally Int32 and now also UInt16 on TCP.
  Ends are relative to each segment, so a whole
  stream need not fit in an Int32. The uniform prefix remains implicit.
  A segment starts at a payload even if its length prefix was in a
  different slab. Later payloads skip the already validated wire prefix.
  Private packed segments contain no prefixes. Lookup never mutates a
  shared cursor. Interior segments use binary search.
* The [receiver](../../src/crystal-click/internal/native/receive_slabs.cr) reads
  a lane larger than the slab into its own allocation. It copies the
  pending prefix once and can fill that unpublished suffix again. Earlier
  borrowed bytes remain immutable. Short straddling slots consume their
  pending prefix normally to avoid repeated tiny transport reads.
* [Column](../../src/crystal-click/internal/batch.cr) resolves physical and
  logical counts at construction. It uses the charged wire length for
  a complete string lane. A partial row callback still accounts for
  exactly the completed prefix, including lengths and nested offsets.
* The [reader](../../src/crystal-click/internal/native/reader.cr) checks that
  every length in a string lane fits in one byte and that the entire
  lane fits inside the `IO#peek` window and wire allowance. On success it
  charges the lane before packing the bytes into private slabs of at
  most 16 KiB. A miss leaves the cursor and budgets available to the
  streaming decoder. Longer lengths, partial windows and streams without peek
  retain the canonical VarUInt and fragmented-read checks. No mutable
  caller buffer escapes. Allocation limits remain conservative logical
  charges, independent of the measured GC allocation savings.

The reader charges the actual size of each Column object against the
expanded budget. With Crystal 1.22.3 on arm64, the two counts increase
`instance_sizeof(CrystalClick::Column)` from 120 to 128 bytes. Allow
eight additional bytes per column per block when using a tight expanded
or cumulative limit. The per-slot allowance stays unchanged. A limit
right at the old metadata boundary can now reject a block.

## Why mutable IO used more CPU

The S8 reader materialized strings during decode. Its successor stored
views and constructed a String on each logical access. The timed `native`
path asks for a String on every row. It pays both for the private slabs
and for those Strings. It also repeatedly resolved the lane representation
to check row bounds, performed per-slot IO and rescanned strings to compute
the full payload size.

In an isolated change to the retained reader, caching only the two counts
reduced mean CPU from 36.47–36.82 ms to 29.39–30.11 ms for the same 655,360
rows on 27.1.1.2331. Allocation stayed near 69 bytes per row. This isolates
a cost of repeated bounds checks over multiple representations. It does
not attribute every remaining cycle to the decoder. The S8 control in
that run took 32.47–34.78 ms at 80.14 bytes per row. Different runs share
the host with other workloads. Compare variants within the same run.

The `native_views` and `native` controls use the same mutable fixture,
without and with tag materialization, respectively. On the fixed profile,
asking for a String costs approximately 32 additional GC bytes per row.
The `native_stream` control wraps the fixture with `IO::Sized`. The
`native_unbuffered` control disables only its optional peek window,
forcing the general streaming path.

## Matched results through `a716008`

These runs used Crystal 1.22.3 in release mode on macOS arm64 and a
loopback ClickHouse 27.1.1.2331 testing server. Both builds used the
[same validation loop](../../benchmarks/sdk_read.cr). The baseline is
`dece283` and the candidate is `a716008`. TCP modes run the query on
a reused connection. Decoder modes use Native bytes obtained by transfer
from the same server before timing.
The frozen input is also built before timing.

### GC allocation per row

Each cell reports the median of two process medians in bytes per row.
Each process ran two warmups followed by 25 timed reads of 655,360 rows.
The second pass reversed path and variant order. The counter is the
change in `GC.stats.total_bytes` during the scan divided by rows read.
It includes space for incoming TCP data and excludes a prebuilt fixture.

| Path | Fixed before | Fixed after | Mixed before | Mixed after |
| --- | ---: | ---: | ---: | ---: |
| TCP views | 40.165 | 21.245 | 42.17 | 27.78 |
| Frozen views | 16.13 | 0.155 | 16.13 | 4.16 |
| Mutable IO::Memory views | 36.99 | 20.16 | 38.82 | 26.70 |
| Mutable IO::Memory Strings | 68.99 | 52.17 | 70.82 | 58.70 |
| IO::Sized Strings | 68.99 | 52.17 | 70.82 | 58.70 |
| IO::Sized Strings without peek | 68.99 | 53.10 | 70.82 | 58.93 |

The fixed TCP path now allocates about 0.245 bytes per row above its
21-byte wire payload. The mixed TCP payload is 23.5 bytes per row and
its index adds four bytes. With materialized Strings instead of views,
fixed TCP fell from 72.17 to 53.25. The fixed TCP view comparison on
26.9.22.1 and 26.11.1.2919 reproduced 40.165 before and 21.24–21.25
after. Mutable IO::Memory with Strings fell from 68.99 to 52.17 on both.

### Client CPU per scan

Longer runs on the shared host showed substantial variation. In one
mixed unbuffered pass the new reader used more CPU in both orders.
To check this observation, the following comparison alternated variant
order across eight pairs of fresh processes per path and profile.
Each process performed two warmups and nine timed scans. Cells show
the median of the eight process medians in milliseconds of user plus
system CPU for 655,360 rows, including validation.

| Path | Fixed before | Fixed after | Mixed before | Mixed after |
| --- | ---: | ---: | ---: | ---: |
| Mutable IO::Memory Strings | 41.45 | 27.96 | 41.33 | 31.80 |
| IO::Sized Strings | 40.06 | 27.73 | 40.35 | 32.63 |
| IO::Sized Strings without peek | 40.58 | 36.44 | 39.43 | 39.60 |
| Mutable IO::Memory views | 28.85 | 18.08 | 29.62 | 22.57 |
| Frozen views | 19.19 | 14.18 | 23.18 | 16.19 |
| TCP views | 56.88 | 38.80 | 51.47 | 39.47 |

For mixed unbuffered IO the process medians overlapped at 39.1–40.4
and 38.7–40.2 ms. That comparison showed no reliable speedup. Fixed TCP
was particularly noisy, with baseline process medians from 34.6 to
70.2 ms. Transport timing and memory retention depend on the workload.
Use a representative stream before projecting these results to a service.

A separate three-way fixed IO::Memory run with String validation used
the original S8 harness for S8 and the current harness for the other
two readers. The SQL and checked values were the same. Median client
CPU was 31.28 ms for S8, 41.29 ms for the retained reader and 27.87 ms
for this revision. Only the latter two share identical benchmark source.

### Correctness and retention

The [string tests](../../spec/sdk/native_optimization_spec.cr) cover
fragmented blocks, a peek invalidated on skip, a late width change, long
and empty slots, arbitrary bytes, nested keys and values, partial counts,
exact limits, source mutation and views kept across collection. The
[receiver test](../../spec/sdk/receive_slabs_spec.cr) also checks the
address of the refilled suffix and the contents of both prior views.

On macOS arm64 the SDK and integration suites passed 211 examples on
Crystal 1.21.0 and 1.22.3, including a release run on 1.22.3. The 1.22.3
audit on 26.9.22.1, 26.11.1.2919 and 27.1.1.2331 entered all 261 indexed
concrete methods. The generated reference had comments for 129 of 129
types and 262 of 262 explicit methods including abstract declarations.
Entry coverage cannot establish line or branch coverage. All 12 guide
examples ran on each server. A 60-second smoke run on each build checked
15,104 inserted rows per server with unique IDs and no bad tags. The
[original Linux run](07-platform-qualification.md#sustained-workload)
used the earlier implementation.

In three fresh processes per mode the [retention probe](../../benchmarks/sdk_retention.cr)
kept about 32.25 MiB of additional used GC heap alive with 64 small
views into separate 512 KiB inputs. After the views went out of scope,
the difference was 0–4 KiB. Detached tags showed no measured increase
after collection. These measurements describe reachable heap at specific
collection points. RSS can remain higher.

## Streaming IO without a complete peek

In `a716008`, a nonempty string needed a length read followed by a
payload read, even when the next length was a single byte. A counting
IO that fills every request observed 16,391 calls to `read` for one
8,192-row mixed String column, including the block header. The updated
[reader](../../src/crystal-click/internal/native/reader.cr) made 8,207 calls.
Short underlying reads can increase both counts.

The streaming path now reads the first byte of the next length together
with the current payload when another slot exists in the same lane,
the wire budget permits that byte and the private slab has room. It
saves the byte by value before reusing that space. Only the payload
appears in the view. The next length decoder charges the saved byte once
and applies the same canonical VarUInt and overflow checks, including
when the byte is zero. Empty slots, full slabs and the last slot require
no lookahead. No additional buffer is allocated for the length.

The [regression tests](../../spec/sdk/native_optimization_spec.cr)
check the call count, an untouched trailing byte, invalid and truncated
lengths, one-byte reads and exact cursor positions when either budget
runs out. A failed block retires the reader. Retained input and receive
slabs keep their wire prefixes and bypass this optimization.

### Client CPU on the streaming path

These release measurements compare `a716008` with the same source plus
the updated reader (SHA-256
`07facd750980af2ed7c772e168c1999c23a2335fb72c5626f921d486cb9f3511`).
`native_unbuffered` uses a bounded IO over memory with `peek` disabled.
Each process first obtains its Native input from a fresh query on the
indicated loopback server. Each timed scan decodes 655,360 rows,
materializes the tags and validates every value in order. Times exclude
the query and transfer. The harness alternated build order over eight
pairs of processes per cell. Each process ran two warmups and nine timed
scans. Cells give the median of process medians in milliseconds of user
plus system CPU. The Linux guest shared the host with the macOS runs.
The first sustained Linux workload was running during these comparisons.

| arm64 platform | ClickHouse | Mixed before | Mixed after | Fixed before | Fixed after |
| --- | --- | ---: | ---: | ---: | ---: |
| macOS, Crystal 1.22.3 | 26.9.22.1 | 39.70 | 33.37 | 36.01 | 31.37 |
| macOS, Crystal 1.22.3 | 26.11.1.2919 | 39.95 | 33.78 | 36.27 | 31.78 |
| macOS, Crystal 1.22.3 | 27.1.1.2331 testing | 39.80 | 33.59 | 36.17 | 31.72 |
| Linux, Crystal 1.21.0 | 26.9.59.12 | 35.55 | 30.33 | 32.65 | 29.03 |
| Linux, Crystal 1.21.0 | 26.11.32.9 | 35.53 | 30.22 | 32.62 | 29.06 |
| Linux, Crystal 1.21.0 | 27.1.1.2343 testing | 35.94 | 30.64 | 32.92 | 29.33 |

All 96 paired process medians fell. The mixed profile used about
58.93 GC bytes per row in both builds. The fixed profile used about
53.10 on macOS and 53.18 on Linux in both builds. The same physical
layout and logical charges apply. Use a view to avoid materializing a
String when the caller needs only bytes.

An additional macOS 27.1.1.2331 comparison kept the new dispatch and
streaming loop but read each length separately, using `read_count(budget)`
and `input.read_fully(buffer[offset, size])`. Enabling the combined
read reduced mixed CPU from 38.70 to 33.49 ms and fixed CPU from 36.70
to 31.60 ms across eight pairs each. This isolates the contribution
of the combined read within that implementation.

### Limits of the result

Two additional Linux checks with 27.1.1.2343 used 65,536 mixed rows and
eight pairs of processes with nine timed scans each. For a file control,
write the Native fixture to a temporary file, flush it, set
`file.read_buffering = false` and rewind before timing each scan.
Client CPU fell from 21.00 to 11.35 ms. This measures repeated reads
of the same local file with the OS page cache available. A separate IO
over memory capped every `read` at one byte. In that case the combined
request still needed a separate call for the next length. Only four of
eight pairs improved (15.30 to 14.94 ms).

Controls on both 27.1 builds used 655,360 rows. With a complete peek or
a frozen input, CPU medians changed by less than 2.3% across the fixed
and mixed profiles. The live TCP view path still allocated about 21.25
and 27.78 GC bytes per row respectively. Its timing was less stable.
The first comparison used six pairs of nine scans. A second started
with the other build and used twelve pairs of fifteen scans.

| TCP views | First comparison, ms | Reversed start, ms |
| --- | ---: | ---: |
| macOS mixed | 50.77 → 55.00 | 54.61 → 53.20 |
| macOS fixed | 41.58 → 42.71 | 43.09 → 41.13 |
| Linux mixed | 35.52 → 36.16 | 35.00 → 35.51 |
| Linux fixed | 29.57 → 30.23 | 29.23 → 30.17 |

Linux TCP medians rose by 1.5–3.2% across the two comparisons. In the
longer comparison six of twelve mixed pairs and five of twelve fixed
pairs improved. A separate replay through `ReceiveSlabs.new(data)` over
the in-memory Native fixture with the same view checks (eight pairs of
eleven scans) gave 19.04 → 18.92 ms mixed and 17.12 → 16.43 ms fixed
on Linux. This did not reproduce the increase.

A further Linux control on 27.1.1.2343 restricted the server to guest
CPUs 0–3 and each client to CPU 5. It interleaved pairs of the same
baseline executable (A/A) with baseline and candidate pairs (A/B).
Each of twelve shuffled groups (Python random seed 2712343) contained
both execution orders for each profile and comparison. Each process
ran two warmups and fifteen timed scans. Here the percentage is the
median of the 24 within-pair relative changes for each cell.

| TCP views | A/A change | A/B change | Pairs with lower candidate CPU |
| --- | ---: | ---: | ---: |
| Mixed | +1.01% | −1.06% | 16/24 |
| Fixed | +0.30% | −1.74% | 21/24 |

The Linux TCP change did not keep its sign across scheduling conditions.
Even the identical executables differed measurably on the mixed profile.
The origin of the earlier increase remains unresolved. Treat the CPU
gain as specific to streaming IO without a complete peek.

### Regression checks

The SDK and integration suites passed 215 examples in both debug and
release builds on Linux with Crystal 1.21.0 and macOS with 1.21.0 and
1.22.3. The [four-worker check](05-production-audit.md#reproduce-the-audit)
passed the same 215 examples with seeds 2712331, 642671 and 480209 on
Linux 1.21.0 and macOS 1.22.3. Adding the storage checks to the SDK
and integration suites gave 337 passing examples on both platforms.
These counts overlap.

The [instrumented audit](../../scripts/audit_sdk.py) on those last two
configurations exercised all 261 explicit concrete public SDK methods.
The inventories matched. The API included comments for 129 of 129 types
and 262 of 262 explicit methods, including the abstract declaration.
This measures method entry and comment presence. It cannot establish
line or branch coverage. All six server builds in the streaming table
ran the 11 base guide examples and the 12 examples with crystal-db.
See the [Linux workload](07-platform-qualification.md#linux-rerun-for-the-streaming-reader)
for separate TCP and HTTP checks.

Four separate changes to the decoder each failed a new test. They
removed the wire guard, removed the last-slot guard, replaced the saved
length byte with zero or disabled combined reads. A separate boundary
check used two String slots, `abc` followed by all 65,536 possible pairs
of bytes, with two bytes of wire budget left after `abc`. The reader
accepted 512 inputs (second length zero or one), rejected 128
noncanonical lengths and hit the wire limit for the other 64,896.
The logical cursor and schema publication matched the expected outcome
in every case.

## Native TCP with a reused connection

### Profile and decisions

The control is `69fd718`. On macOS, sample the release client process for
six seconds at 1 ms intervals during repeated `views` queries on
27.1.1.2331. The mixed profile had 541 leaf samples in
`StringLane#unsafe_fetch`, 350 in `Column#[]`, 265 in `StringLane#append`,
206 in `Reader#read_count` and 185 in `Column#unpack`. These stack counts
include scheduling effects. They identify code to isolate and cannot be
converted to percentages of client CPU. In the updated profile the main
SDK leaf was still string lookup. GC marking, socket reads and validation
also remained visible.

On Linux 27.1.1.2354, an exploratory run compared successive prototypes
in eight groups of nine scans, reversing a shuffled order every other
group. With mixed tags, client CPU medians went from 24.15 ms to 19.92 ms
with direct typed numeric access, then to 18.42 ms with buffered string
runs. The corresponding fixed-tag medians were 21.08, 17.33 and 14.83 ms.
The compact index saved memory with little further CPU change. Rolling
short straddling values into a fresh slab saved less than 0.07 B/row
and slowed both profiles in that run. The receiver keeps the dedicated
straddling allocation.

* [Typed access](../../src/crystal-click/internal/mapping.cr) checks nominal
  types at binding, retains the row bounds check and decodes non-nullable
  numbers from their little-endian byte lane. It accepts unaligned starts.
  Dynamic access, nullable flags, Bool and nested mappings retain their
  existing semantics.
* The [decoder](../../src/crystal-click/internal/native/reader.cr) consumes complete
  one-byte-length slots already available in a receive slab. It checks each
  slot against the wire, block and shared allocation allowances and commits
  a run together. A split value, multi-byte prefix or limit boundary goes
  through the scalar decoder. It retains canonical VarUInt validation and
  the order of charges on failure. The next packet remains available.
* The [index](../../src/crystal-click/internal/string_lane.cr) uses a stride for
  equal widths. A varying TCP or TLS lane starts with UInt16 ends when
  possible. Each end is relative to its own backing allocation. The first
  end above 65,535 selects or promotes to Int32. Promotion copies only
  initialized ends and can temporarily hold both tables. An earlier
  uniform prefix has no stored entries to read. The S8 logical budget
  stays conservative.
* The [client](../../src/crystal-click/internal/client.cr) passes the current
  query's observed schema as a hint for ordinary Data packets. At an
  empty buffer before a predicted large physical lane, the first refill
  asks for just the expected column header, including the serialization
  byte at revision 54459. The name and type must have one-byte lengths.
  The decoder still reads and validates the actual header. Totals,
  Extremes and INSERT keep their own packet handling. A blanket 64-byte
  cap after every large lane cost an extra read per block when the next
  column was a String. The [destination test](../../spec/sdk/receive_slabs_spec.cr)
  checks the large-to-large and large-to-small transitions in one block.

### Matched CPU and allocation

The same [release harness](../../benchmarks/sdk_read.cr) ran against
both source trees. Each query checked all 655,360 rows in order on one
reused, uncompressed TCP connection. The server used one query thread
and 8,192-row blocks. The table shows process CPU in milliseconds per
query, using the median of ten process medians per build, with two
warmups and eleven measured queries per process. Each pair used the
same isolated server and alternated build order. Linux arm64 used
Crystal 1.21.0 with guest CPUs 0–3 for the server and 5 for the client.
macOS arm64 used Crystal 1.22.3 with default scheduling. Compare builds
within a row. The scheduling and compiler differences preclude a host
ranking. Both 27.1 builds are testing snapshots. The Linux 27.1 binary
reported revision 54518 and source `eeced53cd905a65c55660dc66819d25b6428d0e1`
with executable SHA-256 `6e3ff5e7aca31eb0b06df336a42f3167caa23bc2dd73385f4249a0e559952b5b`.

| Host | ClickHouse | Tags | CPU ms, control → updated | Change | Lower CPU pairs |
| --- | --- | --- | ---: | ---: | ---: |
| Linux | 26.9.59.12 | mixed | 23.07 → 18.63 | −19.3% | 9/10 |
| Linux | 26.9.59.12 | fixed | 20.15 → 14.81 | −26.5% | 10/10 |
| Linux | 26.11.32.9 | mixed | 22.86 → 18.60 | −18.6% | 10/10 |
| Linux | 26.11.32.9 | fixed | 19.84 → 14.24 | −28.2% | 10/10 |
| Linux | 27.1.1.2354 | mixed | 22.26 → 17.94 | −19.4% | 10/10 |
| Linux | 27.1.1.2354 | fixed | 19.89 → 14.52 | −27.0% | 10/10 |
| macOS | 26.9.22.1 | mixed | 53.03 → 45.13 | −14.9% | 10/10 |
| macOS | 26.9.22.1 | fixed | 37.27 → 31.01 | −16.8% | 9/10 |
| macOS | 26.11.1.2919 | mixed | 54.75 → 39.75 | −27.4% | 10/10 |
| macOS | 26.11.1.2919 | fixed | 41.63 → 33.32 | −20.0% | 9/10 |
| macOS | 27.1.1.2331 | mixed | 54.01 → 42.88 | −20.6% | 8/10 |
| macOS | 27.1.1.2331 | fixed | 43.42 → 31.31 | −27.9% | 10/10 |

On Linux 27.1, mixed user CPU fell from 19.14 to 15.02 ms while
system CPU was 3.01 and 3.04 ms. For fixed tags those figures were
17.49 → 11.94 and 2.54 → 2.50 ms. The component medians are independent.
Elapsed time went from 23.27 to 18.92 ms mixed and 21.03 to 15.54 ms
fixed. On macOS 27.1, mixed user CPU went from 23.99 to 18.64 ms and
system CPU from 30.19 to 24.66 ms. These are process-wide totals,
including GC workers. System CPU cannot be attributed to socket reads
alone. Neither wall time nor CPU predicts remote or TLS throughput.
Across the six builds, GC allocation was about 27.78 → 25.78
B/row mixed and about 21.24 B/row for both fixed builds. Retained
payloads still need storage. The mixed wire data alone takes 23.5 B/row.

### Cost of constructing a String

A separate macOS 27.1.1.2331 check used six alternating pairs per mode
and profile with nine measured queries per process. The following are
medians for the updated client. The `columns` and `views` modes bind
the same two numeric columns. They differ in how they read and compare
the tag. Materializing one short String per row added about 32 GC bytes
per row on this runtime. The same difference appears in records and
dynamic rows. The allocation size depends on the runtime and tag length.

| Mode | Mixed GC B/row | Fixed GC B/row | Mixed CPU ms | Fixed CPU ms |
| --- | ---: | ---: | ---: | ---: |
| `views` | 25.78 | 21.24 | 49.23 | 31.49 |
| `columns` | 57.78 | 53.25 | 99.98 | 70.93 |
| `records` | 57.77 | 53.24 | 106.70 | 81.83 |
| `rows` | 57.77 | 53.24 | 115.14 | 83.25 |

Run all four modes in the same experiment when comparing consumers.
The repeated mixed `views` measurement varied from the main table.
Process scheduling, GC and other host activity can affect CPU medians.

### Receive-buffer copies

The [optional meter](../../benchmarks/sdk_receive_meter.cr) counts bytes
copied by `ReceiveSlabs#read` and pending prefixes copied into dedicated
allocations by `take_region`. It counts transport reads including those
inside `read_fully`. Dedicated bytes are allocation sizes, not extra
copies. The meter excludes kernel and TLS copies, scalar decoding, index
promotion and materializing Crystal strings or collections. Its IO wrapper
is compiled only for diagnostic runs. All timings above used ordinary
builds.

Separate runs gave the following medians over 15 queries per build.

| Host and server | Mixed copied B/row | Fixed copied B/row | Mixed / fixed transport reads per query, both builds |
| --- | ---: | ---: | ---: |
| Linux 27.1.1.2354 | 2.007 → 1.005 | 2.042 → 1.024 | 922 / 722 |
| macOS 27.1.1.2331 | 1.998 → 1.002 | 2.043 → 1.025 | 922 / 722 |

Of the updated mixed cost on macOS, 0.997 B/row came from large prefixes,
0.001 from short ones and 0.004 from ordinary reads. A Data packet can arrive with
part of its first column already buffered. A fragmented header, long name,
a small nullable flag lane or an offsets lane ahead of large flattened
values can also leave a prefix. Contiguous views require joining such a
prefix with its suffix. Socket fragmentation can change these numbers.

### TCP regression checks

The SDK and integration suites passed 220 examples in debug and release
on Linux with Crystal 1.21.0 and macOS with 1.22.3. On each platform the
[four-worker check](05-production-audit.md#reproduce-the-audit) passed
all 220 examples in each of three orders (2712331, 642671 and 480209).
The debug suite also passed on macOS with 1.21.0. The macOS 1.22.3 audit
recorded entry to 261 of 261 explicit concrete methods and comments for 129 of 129 types
and 262 of 262 explicit methods. It does not measure line or branch
coverage. The 12 guide examples with crystal-db ran on all three macOS
server builds.

The [live probe](../../scripts/support/native_client_probe.cr) used both
TCP and TLS on all six builds. It held only read-only slices from a
16,401-row query, including empty, 65,535-byte and 65,536-byte values,
through later blocks, a follow-up query, client close and GC. Both 27.1
snapshots inferred `LowCardinality(String)` for the probe's original
`multiIf` expression. The reader rejected that unsupported type. The
probe casts the expression to `String` to exercise the supported lane.

A separate bounded check put every possible two-byte tail after the
slots `abc`, empty and `z`, with two wire bytes left for the fourth slot.
Both builds accepted 512 inputs, rejected 128 noncanonical lengths and
hit the wire limit on 64,896 inputs. The next byte and schema publication
matched the expected result for each input.

The [Linux smoke workload](../../scripts/soak_sdk.py) ran the three
servers concurrently for 120 seconds on Crystal 1.21.0. Each client
completed 120 HTTP queries, four cancellations and 115 INSERT batches.
Readback on each server confirmed 29,440 distinct IDs in the expected
range with no bad tags. This short run does not repeat the earlier
[30-minute qualification](07-platform-qualification.md#linux-rerun-for-the-streaming-reader).

| Linux server | Native queries | Client peak RSS, MiB | Median RSS drift, MiB |
| --- | ---: | ---: | ---: |
| 26.9.59.12 | 4,688 | 8.52 | +0.02 |
| 26.11.32.9 | 4,682 | 9.39 | +0.93 |
| 27.1.1.2354 | 4,688 | 8.54 | +0.02 |

### Repeat the TCP comparison

Set `CH_C` to the server executable. The following uses default host
scheduling. For the Linux CPU control, restrict the server to guest
CPUs 0–3 and each benchmark child to CPU 5 before starting them.

```sh
work=$(mktemp -d)
git archive 69fd718 | tar -x -C "$work"
cp benchmarks/sdk_read.cr benchmarks/sdk_receive_meter.cr "$work/benchmarks/"
(cd "$work" && crystal build --release benchmarks/sdk_read.cr -o "$work/control")
(cd "$work" && crystal build --release -Dsdk_receive_meter benchmarks/sdk_read.cr -o "$work/meter")
for profile in mixed fixed; do
  python3 -B scripts/benchmark_sdk_read.py --clickhouse "$CH_C" \
    --baseline-probe "$work/control" --mode views --rows 655360 --profile "$profile" \
    --groups 10 --repeats 11 --report "build/sdk-tcp/time-$profile.json"
  python3 -B scripts/benchmark_sdk_read.py --clickhouse "$CH_C" \
    --baseline-probe "$work/meter" --receive-meter --mode views --rows 655360 \
    --profile "$profile" --repeats 15 --report "build/sdk-tcp/copies-$profile.json"
done
```

For the consumer comparison, use `--groups 6 --repeats 9` and repeat
`--mode` for `views`, `columns`, `records` and `rows` in the timing command.
Run `python3 -B scripts/check_native_client.py --clickhouse "$CH_C"`
for the live lifetime, cancellation and TLS checks.

Refresh both measurements after changes to framing, slab size, mapping,
index representation, workload, runtime or deployment. Validate the
reported bounds with the [fragmentation and limit tests](../../spec/sdk/native_optimization_spec.cr)
and [typed mapping checks](../../spec/sdk/mapping_spec.cr).

## Reading through the end of a TCP block

The remaining large prefix often came from the **preceding** block. The
last refill for a String lane could include much of the next packet's
first UInt64 lane. The reader then had to join those bytes to the rest
of the lane in a contiguous allocation. Bounding a header read after the
bytes had already arrived could not recover that copy.

For a packet with a large first value buffer and a final plain String
column, the [reader](../../src/crystal-click/internal/native/reader.cr) can shorten
one empty-buffer refill. After at least 16 KiB of complete string slots,
the estimate is the mean wire width so far times the number of remaining
slots, rounded down, plus 128 bytes for variation and a short next header.
The multiplication uses Int64 and is skipped beyond Int32 input sizes.
Only an estimate below the slab capacity can limit a read. A short read,
a longer value or a different next packet needs no rollback. The normal
decoder still checks every length, allowance and boundary. An inaccurate
estimate can leave a larger prefix or require another read. It cannot
make a borrowed allocation reusable.

The [transport tests](../../spec/sdk/receive_slabs_spec.cr) check the
actual destination address, both packet header layouts, a jump to a
65,536-byte payload, a tail that shrinks to empty, a different successor,
EOF and a one-byte-short limit. Full reads used to leave an 8,156-byte
prefix on the first fixed-tag fixture. The new bound in this fixture is
256 bytes. This is a test on that stream, not a TCP fragmentation limit.

### Sequential string views

Three replacements for the [indexed lookup](../../src/crystal-click/internal/string_lane.cr)
failed to improve both profiles on Linux 27.1.1.2357. In eight groups of
nine queries, the mixed and fixed CPU medians were 17.96 and 14.30 ms
for the control, 18.50 and 14.79 for a binary loop, 18.00 and 14.55
for a linear finish over at most eight segments and 18.12 and 14.87 for
a first-segment shortcut followed by a binary loop. The refill change
alone measured 18.05 → 18.09 and 14.32 → 14.32 ms in a separate paired
run. Copy avoidance alone did not establish a CPU improvement.

For a full column scan, `Column#each_string_view` and `#each_key_view`
visit the segments in slot order. Each run stops at the next segment's
first slot, even when a previous allocation is used again. Indexing and
iteration share the stride, prefix and end-offset logic. There is no
shared cursor or new per-row table. The [Native writer](../../src/crystal-click/internal/native/writer.cr)
uses these scans automatically. The [guide](../sdk-guide.md#keep-a-slice-without-copying-its-payload)
explains physical slots, NULLs, flattened keys and retained slices.

Two six-second macOS profiles at 1 ms intervals used the same release
binary on 27.1.1.2331 with mixed tags. The indexed loop had 553 leaf
samples in `StringLane#unsafe_fetch`. The sequential profile had no stack
entry for that method. Appending slots, socket reads and GC marking were
still visible. Some of the scanning and validation code was inlined.
Use the samples to locate work and the unprofiled runs to compare CPU.

### Comparing indexed and sequential reads

Build both versions with the same [harness](../../benchmarks/sdk_read.cr).
An initial comparison was confounded by LLVM inlining the byte validator
only in the old indexed build. The harness now inlines that validator
explicitly. On Linux arm64 the two indexed validation loops then had the
same code size and neither called an out-of-line byte validator.

The control uses `ab6525e`. Each process reused one uncompressed Native
connection for two warmups and eleven measured queries. Each query
checked IDs, scores and tags for all 655,360 rows in order, with one
server thread and 8,192-row blocks. Mixed tags alternate between four
and nine bytes. Fixed tags use four bytes. The CPU columns give the
median of twelve process medians in milliseconds per query. Each group
ran all three paths. Each of the six orders occurred twice. The last
two columns compare the scan with indexing in the **same** binary.

Linux arm64 used Crystal 1.21.0 with guest CPUs 0–3 for the server and
5 for the client. macOS arm64 used Crystal 1.22.3 with default scheduling.
Compare paths within a row. Both 27.1 servers are testing snapshots.
The new Linux snapshot reported revision 54518 and source
`8ad6748f3a8a55df16dbaa786b476ffd7b4c8210`. Its executable SHA-256 was
`8b64237f2c0b1f1ea6f3ecc7c22d8ecf30b139ffc2a59bad69d3d9eaf5fe1990`.

| Host | ClickHouse | Tags | Control ms | Indexed ms | Scan ms | CPU change | Lower CPU groups |
| --- | --- | --- | ---: | ---: | ---: | ---: | ---: |
| Linux | 26.9.59.12 | mixed | 20.87 | 19.91 | 14.86 | −25.4% | 12/12 |
| Linux | 26.9.59.12 | fixed | 18.09 | 17.11 | 16.05 | −6.2% | 8/12 |
| Linux | 26.11.32.9 | mixed | 19.11 | 20.36 | 14.52 | −28.7% | 12/12 |
| Linux | 26.11.32.9 | fixed | 15.71 | 17.98 | 12.34 | −31.4% | 11/12 |
| Linux | 27.1.1.2357 | mixed | 23.08 | 21.79 | 17.80 | −18.3% | 10/12 |
| Linux | 27.1.1.2357 | fixed | 15.62 | 16.05 | 14.30 | −10.9% | 8/12 |
| macOS | 26.9.22.1 | mixed | 37.31 | 37.37 | 31.18 | −16.6% | 11/12 |
| macOS | 26.9.22.1 | fixed | 25.89 | 27.79 | 21.43 | −22.9% | 9/12 |
| macOS | 26.11.1.2919 | mixed | 41.69 | 40.83 | 32.50 | −20.4% | 10/12 |
| macOS | 26.11.1.2919 | fixed | 26.19 | 28.81 | 19.97 | −30.7% | 11/12 |
| macOS | 27.1.1.2331 | mixed | 36.73 | 41.22 | 30.28 | −26.5% | 11/12 |
| macOS | 27.1.1.2331 | fixed | 31.77 | 31.62 | 25.62 | −19.0% | 12/12 |

The scan used less CPU in 125 of 144 groups compared with current
indexing and 116 of 144 compared with the control. The host also had
unrelated work running. Across the twelve rows the indexed path moved
between −5.6% and +14.4% against the control, with no consistent gain.
The measured benefit requires a sequential consumer. GC allocation
stayed in the same range across all three paths, 25.78 B/row for mixed
tags and about 21.24 B/row for fixed tags.

Three indexed medians were at least 10% higher than the control.
Each was retested in 18 balanced groups with two copies of the same
control executable and one updated executable, 15 measured queries
per process. For each group, divide the absolute gap between controls
and the signed change of the update by the mean of the two controls.
The table reports medians of those percentages. The large increases
did not repeat. The spread rules out a precise estimate of small changes.

| Host | ClickHouse | Tags | Absolute control gap | Indexed change |
| --- | --- | --- | ---: | ---: |
| Linux | 26.11.32.9 | fixed | 7.7% | +0.4% |
| macOS | 26.11.1.2919 | fixed | 12.9% | −7.1% |
| macOS | 27.1.1.2331 | mixed | 6.4% | −0.3% |

To isolate the consumer on 27.1, a separate check retained the 80
decoded batches from one query per profile, closed the client and
collected garbage. It alternated the harness's `batch_views` and
`batch_scan` on those same batches, validating all three columns on
every pass. After four warmup pairs, the scan used less CPU in all
40 pairs per profile on each host. The median paired CPU reductions
for mixed and fixed tags were 33.7% and 34.4% on Linux and 36.8% and
37.1% on macOS. This isolates repeated traversal and validation.
It excludes fetching and decoding the blocks.

### Receive copies at packet boundaries

Separate diagnostic builds ran 15 measured indexed queries per case.
Each entry compares the control with the updated reader. The meter
adds the large and small prefixes copied to contiguous allocations and
ordinary copies inside `ReceiveSlabs` for each query before taking the
median. It excludes kernel and TLS work, index promotion and subsequent
materialization. These figures depend on socket fragmentation.

| Host | ClickHouse | Tags | Copied B/row | Reduction | Transport reads/query |
| --- | --- | --- | ---: | ---: | ---: |
| Linux | 27.1.1.2357 | mixed | 1.007 → 0.034 | 96.6% | 922 → 922 |
| Linux | 27.1.1.2357 | fixed | 1.023 → 0.042 | 95.9% | 722 → 722 |
| macOS | 27.1.1.2331 | mixed | 1.002 → 0.032 | 96.8% | 922 → 922 |
| macOS | 27.1.1.2331 | fixed | 1.025 → 0.039 | 96.2% | 722 → 723 |

On Linux with mixed tags the large-prefix component fell from 1.002 to
0.029 B/row. The remaining copies include the first packet, inaccurate
predictions and small values crossing a slab boundary. Reducing copies
does not remove the allocation that holds the contiguous value lane.

### Repeating the scan comparison

Use the build commands in [the TCP comparison](#repeat-the-tcp-comparison)
with `ab6525e` as the archive revision. Keep the metered command separate.
For each server, run the following timing comparison with the resulting
unmetered control. Each group includes the old indexed path, the current
indexed path and the current sequential path. Six groups cover every
order once. Omit `--baseline-probe` for a two-way comparison inside the
current binary.

```sh
for profile in mixed fixed; do
  python3 -B scripts/benchmark_sdk_read.py --clickhouse "$CH_C" \
    --baseline-probe "$work/control" --compare-scans --rows 655360 \
    --profile "$profile" --groups 12 --repeats 11 \
    --report "build/sdk-lanes/compare-$profile.json"
done
```

### Scan regression checks

The SDK and integration suites passed 225 examples in debug and release
on both platforms and in each of three four-worker orders (2712331,
642671 and 480209). The macOS audit observed entry to 263 of 263 explicit
concrete methods and comments for 129 of 129 types and 264 of 264
explicit methods. The audit does not measure line or branch coverage.
All 12 guide examples ran on each of the three macOS servers.

On all six builds, the [live probe](../../scripts/support/native_client_probe.cr)
compared each sequential slice with its indexed counterpart over TCP and
TLS. It kept selected slices through another query, client close and GC.
On macOS 27.1.1.2331 a separate mixed run with a partial final block
(131,071 rows, six orders, five measurements per process) used 7.95,
7.50 and 6.04 ms of client CPU for the control, current indexed and
sequential paths. Both current paths had a median of 186 transport reads
in separate metered runs.

The [120-second Linux smoke run](../../scripts/soak_sdk.py) completed
4,620, 4,614 and 4,623 Native queries on 26.9.59.12, 26.11.32.9 and
27.1.1.2357 respectively. Each client completed 120 HTTP queries, four
cancellations and 115 INSERT batches. Independent readback found 29,440
distinct IDs from 0 through 29,439 and zero bad tags on each server.
Peak client RSS stayed below 9.5 MiB. The earlier 30-minute
[platform qualification](07-platform-qualification.md#linux-rerun-for-the-streaming-reader)
used an earlier reader. This check covers two minutes on the updated code.

The [slot tests](../../spec/sdk/native_optimization_spec.cr) cover
reentrant iteration, early exit, missing lanes, retained addresses,
negative indexing, exact re-encoding and values under NULL. An additional
seeded check (54459) used 24 randomly fragmented blocks with four readers
per column and 875,108 slot visits. Each reader compared the forward
scan and reverse indexed bytes with the original values. Re-encoding
matched both header layouts. Each exact shared budget reached zero and
each one-byte-short budget failed before schema publication.

Repeat these checks when changing the slab size, block layout, IO
implementation, segment boundaries, compiler, validator or workload.
Refresh the server matrix for a new ClickHouse build.

## Recycling receive storage

The [TCP and TLS reader](../../src/crystal-click/internal/native/receive_slabs.cr)
can immediately refill a consumed 16 KiB slab in place if it served only
scalar reads, copies and unpublished prefixes. Returning a region or
entering a buffered consumer records the published end before control
can escape, including on an exception. A callback may retain any of
the filled bytes even if the cursor stays put. When copying a prefix
to a dedicated allocation, reclaim only the suffix past both the
cursor and that end. The [regression test](../../spec/sdk/receive_slabs_spec.cr)
retains ten bytes, reads a larger lane and refills the same slab.
Tracking only a publication flag let the refill overwrite all ten.
The end of a block, a cancellation, callback return and lease release
are all too early to recycle a published value.

### Why the bytes live inside the object

Crystal’s `Bytes` is a slice. A slice of a slice can be the last live
reference. A finalizer attached to a wrapper around a separate `Bytes`
can therefore run while the payload is still in use. Each cacheable
object instead holds its own inline `StaticArray(UInt8, N)`. The only
storage exposed is a slice into this same GC allocation. The release
client on macOS uses `GC_malloc_atomic` for all three classes, so the
collector does not scan wire data for pointers. No per-view lease,
copy, reference counter or release call is needed.

On the standard Boehm collector, checkout requires interior-pointer
recognition. The [finalizer](https://www.hboehm.info/gc/finalization.html)
offers an unreachable object to a vacant slot using an atomic
compare-and-set. The slot holds a strong reference. The finalizer sets
the slot's ready bit only after storing the reference. A reader must
claim that bit before exchanging the reference with nil. Each hit
registers the one-shot finalizer again and clears the entire buffer,
including its unread tail, before handing it out. The receive cache never forces a collection.
Two collisions drop the offer. A miss allocates normally.
Delayed collection and conservative roots can reduce reuse. Keep
live Crystal slices in traced memory. Raw addresses hidden in integers
or foreign storage do not carry this lifetime guarantee.

The process shares 32 slots for 16 KiB slabs. A further 4 MiB covers
up to 64 lanes of 64 KiB and up to seven of 512 KiB, subject to the
[combined limit](#receive-cache-stability). These hold exactly 8,192 and 65,536
64-bit values. There is no rounding or change to the logical byte
budget. Other dedicated sizes use exact-length allocations. The idle
payload ceiling is 4.5 MiB across all clients. Live views, buffers
awaiting collection and allocator overhead are additional.
The cache is omitted with `-Dcrystal_click_no_receive_cache`, GC-free
or wasm32 builds, and bypassed if interior pointers are disabled.
These paths still reuse unpublished scratch. They do not change the
runtime requirements for using ordinary Crystal slices.

### Matched Native TCP measurements

The arrows compare `4064f57` with the new reader and its default cache.
The [release harness](../../benchmarks/sdk_read.cr) validated both
numeric lanes and every tag in order on one reused
uncompressed TCP connection per process. Each query scanned 655,360 rows
on a single server thread using the indicated maximum block size.
Successive groups alternated which binary ran first, with two warmups
and eleven timed queries per process. The table shows medians across
ten paired groups. CPU is client process time per query. The wins
column counts pairs with lower candidate median CPU. RSS is the median
of process high-water marks, including warmups. Bytes per row come
from GC allocation deltas.

Linux arm64 used Crystal 1.21.0 with guest CPUs 0–3 for the server
and CPU 5 for the client. macOS arm64 used Crystal 1.22.3. The 27.1
binaries were development builds. The Linux 27.1.1.1 binary reported
Git revision `0aafa8b3c37f1b479cacb32539356e4e47f21bb0` and SHA-256
`ec8bc52d6855b5b133d01193d48017ffdbf64f5fc264116e2250604d7c09d8dc`.
An exploratory run with simultaneous host and guest benchmarks showed
higher Linux mixed CPU on 27.1. The table uses separate measurement
windows for the two hosts. CPU includes work on GC threads and can
exceed wall time. Compare each pair within one host and workload.

| Host | ClickHouse | Rows/block | Tags | GC B/row | CPU ms | CPU wins | Peak MiB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Linux | 26.9.59.12 | 8,192 | mixed | 25.78 → 3.41 | 13.92 → 13.43 | 10/10 | 8.30 → 10.50 |
| Linux | 26.9.59.12 | 8,192 | fixed | 21.24 → 2.70 | 11.37 → 10.59 | 10/10 | 8.35 → 12.12 |
| Linux | 26.11.32.9 | 8,192 | mixed | 25.78 → 3.40 | 14.19 → 13.73 | 10/10 | 8.30 → 11.31 |
| Linux | 26.11.32.9 | 8,192 | fixed | 21.24 → 3.67 | 11.69 → 10.66 | 10/10 | 8.34 → 12.17 |
| Linux | 27.1.1.1 | 8,192 | mixed | 25.78 → 3.28 | 14.08 → 13.66 | 7/10 | 8.30 → 10.44 |
| Linux | 27.1.1.1 | 8,192 | fixed | 21.24 → 3.33 | 11.43 → 10.60 | 10/10 | 8.35 → 12.12 |
| macOS | 26.9.22.1 | 8,192 | mixed | 25.78 → 2.74 | 37.22 → 23.57 | 10/10 | 6.41 → 9.39 |
| macOS | 26.9.22.1 | 8,192 | fixed | 21.24 → 4.17 | 28.77 → 15.27 | 10/10 | 6.39 → 11.23 |
| macOS | 26.11.1.2919 | 8,192 | mixed | 25.78 → 2.69 | 38.74 → 23.37 | 10/10 | 6.41 → 8.78 |
| macOS | 26.11.1.2919 | 8,192 | fixed | 21.24 → 3.39 | 23.53 → 15.10 | 10/10 | 6.40 → 11.22 |
| macOS | 27.1.1.2331 | 8,192 | mixed | 25.78 → 2.67 | 33.60 → 21.88 | 10/10 | 6.42 → 8.23 |
| macOS | 27.1.1.2331 | 8,192 | fixed | 21.25 → 4.07 | 25.21 → 15.02 | 10/10 | 6.41 → 11.23 |
| Linux | 26.9.59.12 | 65,536 | mixed | 25.65 → 8.92 | 16.35 → 13.90 | 5/10 | 13.78 → 16.90 |
| Linux | 26.9.59.12 | 65,536 | fixed | 21.10 → 7.37 | 10.54 → 10.07 | 6/10 | 12.75 → 19.00 |
| Linux | 26.11.32.9 | 65,536 | mixed | 25.65 → 8.99 | 12.48 → 13.19 | 1/10 | 13.88 → 16.98 |
| Linux | 26.11.32.9 | 65,536 | fixed | 21.10 → 7.37 | 10.03 → 10.07 | 4/10 | 12.75 → 19.03 |
| Linux | 27.1.1.1 | 65,536 | mixed | 25.65 → 9.04 | 13.08 → 13.69 | 1/10 | 13.80 → 16.89 |
| Linux | 27.1.1.1 | 65,536 | fixed | 21.10 → 7.27 | 10.79 → 10.87 | 5/10 | 12.75 → 19.00 |
| macOS | 26.9.22.1 | 65,536 | mixed | 25.65 → 10.56 | 22.99 → 18.20 | 9/10 | 13.15 → 16.60 |
| macOS | 26.9.22.1 | 65,536 | fixed | 21.10 → 7.52 | 21.93 → 16.54 | 10/10 | 11.45 → 17.74 |
| macOS | 26.11.1.2919 | 65,536 | mixed | 25.65 → 10.57 | 24.09 → 20.84 | 7/10 | 13.13 → 16.61 |
| macOS | 26.11.1.2919 | 65,536 | fixed | 21.10 → 7.52 | 22.69 → 17.52 | 10/10 | 11.44 → 16.93 |
| macOS | 27.1.1.2331 | 65,536 | mixed | 25.65 → 11.36 | 22.89 → 17.58 | 8/10 | 13.13 → 16.62 |
| macOS | 27.1.1.2331 | 65,536 | fixed | 21.10 → 7.52 | 18.43 → 14.36 | 10/10 | 11.44 → 17.89 |

At 8,192 rows all twelve medians improved for both allocations and
CPU. Peak RSS increased in every case. Lower allocation traffic does
not imply less resident memory. With wide blocks the Linux mixed
profile used more CPU in nine of ten pairs on both 26.11 and 27.1.
The 26.9 mixed median favors reuse, but five slow control processes
dominate that difference. These results describe the initial cache in
`650ee73`. See the [follow-up](#wide-string-windows-on-linux) for the
current reader. On Linux 27.1, a repeat with the recycling reader first in
the initial group and 12 groups of 13 measurements took 14.15 → 17.35
ms for wide mixed tags. The size of the regression varied with load.
A separate Linux 27.1 comparison toggled only
`-Dcrystal_click_no_receive_cache` on `650ee73`. Across ten pairs
of eleven measurements, enabling the cache changed mixed CPU from
12.62 to 13.30 ms at 65,536 rows and from 13.99 to 13.67 ms at
8,192 rows. For wide, CPU-bound workloads, compare both builds.

Separate 27.1 checks used six groups of nine measurements. With
8,192-row blocks, mixed indexed `views` fell from 25.78 to 3.84 GC
B/row on Linux and 2.58 on macOS. Fixed `records` fell from 53.24
to 32.26 on both. Materializing each string still costs memory.
At 4,096 rows per block, 32 KiB numeric lanes bypass the cache.
Mixed scans fell from 25.92 to 18.44 B/row and fixed ones from
21.38 to 16.39. CPU effects varied, including 20.57 to 22.13 ms for
macOS fixed tags and 14.23 to 14.45 ms for Linux mixed tags.

### Choosing the limits

In a macOS 27.1 pilot with 8, 16 and 32 slots per size, mixed tags
at 8,192 rows per block used 10.47, 5.56 and 3.26 GC B/row respectively.
Thirty-two slots gave the lowest median CPU of those three on both
profiles. The first prototype cached only 16 and 64 KiB buffers. On
65,536-row blocks it cut allocations but raised CPU on both profiles,
including when we reversed the order. In a four-way comparison on the
same host, mixed scans took 20.37 ms on the control, 22.68 ms on the
first prototype, 19.09 ms with four additional 512 KiB slots and
18.78 ms with eight. Fixed scans took 16.49, 18.02, 14.00 and 13.25 ms.
We chose four wide slots. Eight would double the idle limit for this
size and raised fixed-scan peak RSS from 14.34 to 18.23 MiB.

In the Linux 27.1 wide mixed test, neither extra alignment, eight wide
slots nor omitting the explicit clear on dedicated lanes beat the old
reader. Disassembly showed that on a miss the compiler can zero the
inline array before registering the finalizer, followed by our clear.
Moving the fresh clear into the constructor let LLVM combine the two.
It still took 16.78 ms in the 12-group repeat and was slightly slower
than the new reader in a separate eight-group run. Keep the explicit
clear on every checkout. Growing the small cache to 128 slots in the
constructor experiment cut wide mixed allocations to 2.97 B/row but
raised 8,192-row fixed allocations to 6.67 B/row and peak RSS to
14.50 MiB. None of these tests isolates a single cause of the CPU cost.

### Storage checks and reproduction

In separate [instrumented](../../benchmarks/sdk_receive_meter.cr)
macOS 27.1.1.2331 runs, the meter counted requests and actual storage
constructions over three groups of nine measured queries per profile.
At 8,192 rows per block, mixed tags reused 7,463/8,103 of the 16 KiB
requests and 4,320/4,320 of the 64 KiB requests. Fixed tags reused
4,065/5,406 and 3,640/4,320. At 65,536 rows per block, mixed tags
reused 4,612/8,100 of the 16 KiB requests and 429/540 of the 512 KiB
requests. Fixed tags reused 2,975/5,400 and 368/540. The disabled
control recorded zero hits for every size. Copied prefixes still
depend on transport fragmentation. Do not use metered CPU or infer
zero copying from a cache hit.

The [lifetime probe](../../benchmarks/sdk_receive_lifetime.cr) keeps
only nested slices alive through collections. It disables collection
during each checkout burst so that concurrent replenishment cannot
hide an oversized cache. In three release processes per host the
second burst of 64, 64 and 8 requests hit 32, 32 and 4 slots. Over the next
six bursts per process, 16 KiB hits totaled 572/576 on Linux and
576/576 on macOS. Each platform recorded 576/576 for 64 KiB and
72/72 for 512 KiB. The disabled build recorded zero hits. Removing
finalizer re-registration in a temporary copy failed the repeated-use check.
Replacing inline data with a detached allocation failed the
[competing readers test](../../spec/sdk/receive_slabs_spec.cr). Removing
publication tracking failed four tests and skipping the clear exposed
stale bytes in a partial refill.

The [live client probe](../../scripts/support/native_client_probe.cr)
retains read-only strings and nested sub-slices of both numeric
lane sizes, including the final eight bytes of a 512 KiB allocation. On
all six server builds, it closed the first client and checked these
views through four GC cycles and four 196,608-row queries by another
client, alternating block sizes over both TCP and TLS. The separate
[pressure check](../../scripts/benchmark_sdk_pressure.py) held one
or four leases across collection with one or four queued INSERT groups
and independently verified every committed row on all three macOS servers.

The SDK and integration suites passed 229 examples in release mode
on both platforms and in three four-worker debug orders on Linux
(2712331, 642671, 480209). The macOS debug and cache-disabled runs
passed all 229. The focused GC-free build passed all 13 receiver tests.
The API gate observed entry to 263/263 explicit concrete methods and
documentation of 129/129 types and 264/264 explicit methods. This
does not measure line or branch coverage. All 12 guide examples ran
on each macOS server.

A [180-second Linux smoke run](../../scripts/soak_sdk.py) completed
6,888, 6,877 and 6,889 Native queries against 26.9.59.12, 26.11.32.9
and 27.1.1.1 respectively. Each client also completed 180 HTTP queries,
six cancellations and 172 INSERT batches. Independent readback found
44,032 distinct IDs from 0 to 44,031 and no bad tags on each server.
Sampled client RSS peaked below 9.53 MiB. This short check does not
extend the earlier 30-minute qualification to this reader.

```sh
work=$(mktemp -d)
git archive 4064f57 | tar -x -C "$work"
cp benchmarks/sdk_read.cr "$work/benchmarks/"
(cd "$work" && crystal build --release benchmarks/sdk_read.cr -o "$work/base")
crystal run --release benchmarks/sdk_receive_lifetime.cr
crystal run --release -Dcrystal_click_no_receive_cache benchmarks/sdk_receive_lifetime.cr
crystal build --release -Dsdk_receive_meter -Dcrystal_click_no_receive_cache \
  benchmarks/sdk_read.cr -o "$work/off"
for profile in mixed fixed; do
  for size in 8192 65536; do
    python3 -B scripts/benchmark_sdk_read.py --clickhouse "$CH_C" \
      --baseline-probe "$work/base" --mode scan --profile "$profile" \
      --block-size "$size" --rows 655360 --repeats 11 --groups 10 \
      --report "$work/$profile-$size.json"
    python3 -B scripts/benchmark_sdk_read.py --clickhouse "$CH_C" \
      --receive-meter --baseline-probe "$work/off" --mode scan --profile "$profile" \
      --block-size "$size" --rows 655360 --repeats 9 --groups 3 \
      --report "$work/meter-$profile-$size.json"
  done
done
```

For the CPU control, build `benchmarks/sdk_read.cr` with
`--release -Dcrystal_click_no_receive_cache` and pass that executable as
`--baseline-probe` without `--receive-meter`. Repeat on each server
binary with the same compiler for the pair. Refresh
after changes to GC, runtime, block size, transport, retention, schema
or cache capacity. For memory-constrained deployments compare with the
disabled build under the actual concurrency and view lifetimes.

## Wide string windows on Linux

### Why the block size matters

At `650ee73` the same 655,360-row mixed query made about 300 small
receive requests at either block size. The numeric columns needed 160
direct 64 KiB lanes at 8,192 rows per block and only 20 direct 512 KiB
lanes at 65,536. Counting allocated bytes alone missed the cost of
checking out and clearing storage, registering finalizers and collecting
the resulting heap.

To separate those costs, a diagnostic build switched reuse on and off
at runtime in the **same executable** on Linux 27.1.1.1. It timed
`ReceiveSlabs.storage` with `CLOCK_PROCESS_CPUTIME_ID` and subtracted
overlapping Boehm collection intervals (`GC_EVENT_START` to
`GC_EVENT_END`). The event count matched the change in
`GC.prof_stats.gc_no` for each recorded query. The following figures
are medians of 12 process means, each over 21 measured queries after
two warmups. All columns are milliseconds of client CPU per query.
The timers add overhead. Individual column medians need not sum to
the median total.

| Rows/block | Reuse | 16 KiB storage | Direct lanes | GC | Total |
| --- | --- | --- | --- | --- | --- |
| 8,192 | off | 0.17 | 0.18 | 3.00 | 14.32 |
| 8,192 | on | 0.35 | 0.27 | 2.07 | 14.06 |
| 65,536 | off | 0.21 | 0.12 | 1.38 | 12.74 |
| 65,536 | on | 0.43 | 0.20 | 1.33 | 13.19 |

For wide blocks the 0.05 ms reduction in GC time covered little of the
extra 0.30 ms in storage calls. The remaining difference was outside
those intervals. The size of the gap varied with load, and a short
initial comparison even reversed its sign. With a single GC marker
the wide mixed penalty persisted (12.14 to 12.51 ms in a separate
same-binary run). The SDK leaves GC and scheduling settings alone.

### What changed

In a separate 320-query Linux profile, `perf record -e cpu-clock` put
13.1% of samples in `StringLane#append` and 8.0% in the slab scanner.
Both were hot with reuse disabled too. Two changes address different
costs.

* The [reader](../../src/crystal-click/internal/native/reader.cr) checks the
  backing allocation at the first complete short string in a buffered
  run. No IO, refill or dedicated value can intervene before that loop
  ends. Every slot still passes length, wire and expanded checks and
  updates its stride or end. A split or long slot goes through the
  scalar decoder, then the next run checks storage again.
* When at least 16,384 slots remain, even empty strings require a full
  ordinary slab of length bytes. If the remaining wire budget also
  admits 65,535 bytes, the [receiver](../../src/crystal-click/internal/native/receive_slabs.cr)
  can replace an exhausted published slab with an existing 64 KiB
  buffer class. The window omits the last byte so that even an end
  exactly at the window boundary fits in `UInt16`. Actual reads may
  be shorter. Pending bytes always take precedence, and a normal
  rotation returns to 16 KiB. A dedicated payload can still widen
  the index.

The cache still clears every checkout, re-arms each reused allocation
and holds at most 4.5 MiB of idle payload. A single live tag can now
pin 64 KiB. Copy small long-lived selections with `.dup` when this
matters. Disabling the cache leaves the window sizes unchanged.

### Matched scans after both changes

The Linux arm64 matrix used Ubuntu 24.04.5, Crystal 1.21.0 and the same
three server binaries, affinity, [query and validation](../../benchmarks/sdk_read.cr)
as the preceding comparison. Each group ran five fresh release processes
in rotating and reversed order. The builds were `650ee73` and the
candidate with reuse enabled and disabled, plus the earlier `4064f57`
with the same harness. Each process ran two warmups and eleven measured
queries of 655,360 rows. The table gives medians of ten process medians
and median peak RSS including warmups. Arrows compare `650ee73` to this
reader. Wins count lower **cached** CPU in paired groups. The final column
compares the two builds with `-Dcrystal_click_no_receive_cache`.

| ClickHouse | Rows/block | Tags | CPU ms | Wins | GC B/row | Peak MiB | CPU ms without cache |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 26.9.59.12 | 65,536 | mixed | 12.71 → 11.19 | 10/10 | 9.09 → 6.88 | 16.89 → 21.25 | 12.05 → 11.35 |
| 26.9.59.12 | 65,536 | fixed | 10.05 → 8.91 | 10/10 | 7.23 → 7.30 | 19.05 → 19.00 | 9.87 → 9.48 |
| 26.11.32.9 | 65,536 | mixed | 12.57 → 11.22 | 10/10 | 8.83 → 7.23 | 16.92 → 21.25 | 12.15 → 11.45 |
| 26.11.32.9 | 65,536 | fixed | 10.15 → 8.94 | 10/10 | 7.23 → 6.47 | 19.12 → 19.00 | 9.78 → 9.48 |
| 27.1.1.1 | 65,536 | mixed | 12.71 → 11.30 | 10/10 | 8.96 → 6.87 | 16.92 → 21.25 | 12.24 → 11.60 |
| 27.1.1.1 | 65,536 | fixed | 9.81 → 8.93 | 9/10 | 7.51 → 6.47 | 19.12 → 19.00 | 9.80 → 9.25 |
| 26.9.59.12 | 8,192 | mixed | 13.54 → 12.99 | 10/10 | 3.32 → 3.18 | 10.50 → 9.92 | 13.61 → 13.10 |
| 26.9.59.12 | 8,192 | fixed | 10.25 → 9.73 | 10/10 | 3.45 → 3.28 | 12.20 → 12.12 | 11.15 → 10.68 |
| 26.11.32.9 | 8,192 | mixed | 13.54 → 12.55 | 9/10 | 3.19 → 3.21 | 10.50 → 9.94 | 13.85 → 13.37 |
| 26.11.32.9 | 8,192 | fixed | 10.31 → 9.92 | 10/10 | 3.89 → 3.69 | 12.17 → 12.19 | 11.70 → 10.99 |
| 27.1.1.1 | 8,192 | mixed | 13.56 → 12.58 | 9/10 | 3.20 → 3.12 | 11.31 → 9.93 | 13.81 → 13.18 |
| 27.1.1.1 | 8,192 | fixed | 10.05 → 9.55 | 9/10 | 3.43 → 3.26 | 12.12 → 12.12 | 11.01 → 10.58 |

The new cached reader beat its uncached build in 7–10 of ten groups
per wide profile. Without reuse it allocated 25.56 B/row for mixed tags
and 21.06 for fixed tags. The older `4064f57` used 25.65 and 21.10.
Allocation traffic varied with collection timing, including a small
increase for 26.9 fixed tags relative to `650ee73`. Wide mixed peak
RSS increased on every server. Measure the full process under the
application's retention pattern before choosing a memory limit.

On Linux 27.1.1.1, changing the index loop alone left a wide mixed
penalty for enabling the cache (10.80 to 11.43 ms in an earlier
12-group comparison). A separate prototype kept four 16 KiB windows
in a shared 64 KiB allocation. It still needed the smaller transport
reads and took 11.35 ms versus 11.30 for a single larger window in
the repeat. That small timing difference alone cannot rank the two.
The single window needs no queue of spare slices.

In a separate run of the timing diagnostics on Linux 27.1, ten groups
of 21 wide mixed queries showed the effect of the new layout. Median
CPU in all storage calls outside collections fell from 0.78 to 0.48 ms
per query. Collection CPU fell from 1.45 to 0.99 ms. The new reader
with reuse switched off in the same executable spent 0.33 ms in storage
and 1.82 ms in collection. Finalizer registrations fell from 320 to
140 with reuse on. These intervals explain part of the CPU difference.
Use the uninstrumented results above for end-to-end comparisons.

The [receive meter](../../benchmarks/sdk_receive_meter.cr) counted
60 small windows, 60 large windows and 20 direct numeric lanes per
wide mixed query, down from 300 small windows and 20 direct lanes.
In six groups of 13 queries, mean transport reads fell from 644 to
223 and short prefix copies from 870 to 150 bytes. More of the next
numeric lane could already be buffered. Its copied prefixes grew from
4,876 to 14,071 bytes per query, about 0.13% of the 10 MiB of numeric
payload after the change. A separate four-group run also showed an
increase (3,856 to 15,243 bytes). For fixed tags the six-group run
gave 444 to 163 reads and 14,624 to 13,062 large prefix bytes.
Transport fragmentation affects both counts.

On the same 27.1 development build, allowing the client three vCPUs
(3–5, server 0–2) gave 14.76 → 12.97 ms for wide mixed tags in ten
groups of 21 queries. A separate check at 32,749 rows per block gave
13.80 → 12.45 ms mixed and 10.84 → 9.60 fixed in eight groups of
eleven. At 65,536 rows, six groups of nine gave 19.02 → 16.25 ms
for indexed mixed `views` and 25.97 → 24.11 for fixed `records`.
These are client process times on loopback. They do not predict
server CPU or performance after changing the compiler, collector,
server build, network, schema or distribution of string lengths.

On macOS arm64 with Crystal 1.22.3 and ClickHouse 27.1.1.2331
(development), the cached reader used less CPU in all eight pairs
per profile at 65,536 rows. With eleven queries per process, mixed
CPU fell from 18.08 to 15.51 ms and fixed from 14.57 to 10.57 ms.
Reversing the starting order and measuring 25 queries per process
gave 20.34 to 15.79 ms and 15.29 to 11.95 ms. Fixed tags showed a
memory cost. Peak RSS rose from about 18 to 22 MiB both times.
Their median allocation traffic rose from 7.52 to 9.67 B/row in
the short run and from 7.52 to 7.67 in the repeat. The repeat's
mean across all 200 queries went from 7.92 to 7.75 B/row. Treat
the size and direction of that allocation difference as uncertain.

### Lifetime and framing checks

The [receiver tests](../../spec/sdk/receive_slabs_spec.cr) record the
transport's actual destination at the last compact end. They check
the pointer, the original bytes after GC, exact wire and expanded
limits, each limit one byte short, and a tail of empty values sharing
a window with the next packet. The [mixed lane test](../../spec/sdk/native_optimization_spec.cr)
compares every indexed and sequential view through split prefixes,
the first change of width and a dedicated 65,536-byte payload.
Three deliberate changes failed these tests independently. They
discarded pending bytes, used a 65,536-byte window, or rotated at
the old constant capacity instead of the actual window size.

The [TCP and TLS probe](../../scripts/support/native_client_probe.cr)
kept interior slices of two mixed tags and the last UInt64 from a
65,536-row block after closing the client. Four collections and
four queries through a second client left their bytes and read-only
status intact on all six builds. The cache capacity and reuse checks
also passed in three release processes per platform, with hits only
when reuse was enabled.

All 232 SDK and integration examples passed in release mode on both
platforms, with four workers in three Linux debug runs and with reuse
enabled and disabled on macOS. The GC-free receiver suite passed 15
examples. The API gate observed entry to all 263 explicit concrete
methods and found documentation for 129 types and 264 methods. It
does not measure branch coverage. All 12 guide examples passed on
each macOS server.

The [180-second Linux smoke run](../../scripts/soak_sdk.py) completed
6,948, 6,926 and 6,951 Native queries on 26.9, 26.11 and 27.1
respectively, plus 180 HTTP queries and six cancellations per client.
Readback verified 44,288, 44,032 and 44,288 distinct inserted rows
with no bad tags. This mixed workload checks integration. Use the
wide scan above to estimate memory for large string blocks.

## Reading short strings in a wide block

The follow-up baseline is `2268a41`, which already includes wide
receive windows. On Linux arm64 against ClickHouse 27.1.1.2387,
`perf record -e cpu-clock -F 3200` attributed 16.4% of mixed and
14.7% of fixed client samples to `Reader#read_slab_strings`. The
kernel copy to user space accounted for 15.4% and 18.4%. Inlined
traversal and row validation shared a symbol, so its cost cannot
be attributed to the SDK alone. Reusing the previous end while
still consulting the index for every slot gave no clear improvement
in an initial four-pair trial.

The [decoder](../../src/crystal-click/internal/string_lane.cr) now bounds an
equal-width run by the rows left, the available wire bytes and the
remaining expanded allocation allowance. It checks each length byte
before advancing by a stride. An empty slot consumes one byte on the
wire and no expanded payload allowance. The first width change creates
the index. Later short slots in the same receive window can write
compact ends directly. A split payload, long length or limit still
goes through the scalar reader, including its original error order.

For sequential access, each segment starts at its recorded payload.
Its prefix may be in another allocation. Subsequent short lengths are
available directly in the validated wire bytes. Multi-byte lengths
use the stored width or end after skipping the prefix. Stop at the
next segment even if an earlier allocation recurs. Packed mutable IO
and indexed access still use the original slot lookup. This changes
neither the slab sizes nor when an allocation can be recycled.

### Matched Linux measurements

The [scan harness](../../benchmarks/sdk_read.cr) counts actual full
blocks and the final partial block, ignoring empty schema packets.
It rejects data after a partial block. The [runner](../../scripts/benchmark_sdk_read.py)
requires the observed counts to match the quotient and remainder of
the row count divided by the requested block size. This is a control
for this single-threaded `numbers` query. Applications must still
allow ClickHouse to return smaller blocks.

Ubuntu 24.04.5 arm64 ran in a six-vCPU VM with Crystal 1.21.0 in
release mode. The client ran on CPU 5 and the loopback server on
CPUs 0–3. The host was shared and busy. Compare builds **within**
each row only. The 27.1 server was a development build at ClickHouse
commit `6bc6b16080f0`. The other two were `e7f915036750` (26.9) and
`c8f5e28b9f2d` (26.11).

Across 12 groups we rotated and reversed the launch order of three
fresh processes using the same harness. They ran two warmups and
eleven measured queries each. All 2,376 samples returned ten full
blocks of 65,536 rows.
The client checked both UInt64s, the tag and the order of every row.
Arrows compare the cached baseline to the cached candidate. CPU and
elapsed milliseconds are medians of process medians. Wins count paired
reductions in CPU. GC bytes per row are **means across all measured
queries**, including cache misses. Off uses the candidate built with
`-Dcrystal_click_no_receive_cache`. RSS is the median process peak
including warmups.

| ClickHouse | Tags | CPU ms | Wins | Elapsed ms | GC B/row | Off B/row | Peak MiB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 26.9.59.12 | mixed | 13.09 → 11.98 | 12/12 | 16.00 → 15.11 | 6.38 → 6.62 | 25.56 | 21.25 → 21.25 |
| 26.11.32.9 | mixed | 18.59 → 17.48 | 8/12 | 22.82 → 20.93 | 6.71 → 7.16 | 25.56 | 21.19 → 21.20 |
| 27.1.1.2387 | mixed | 20.91 → 18.99 | 11/12 | 26.19 → 25.73 | 5.27 → 6.20 | 25.56 | 21.25 → 21.25 |
| 26.9.59.12 | fixed | 11.67 → 11.18 | 6/12 | 15.71 → 14.33 | 6.97 → 7.14 | 21.06 | 19.00 → 19.00 |
| 26.11.32.9 | fixed | 17.82 → 18.09 | 5/12 | 24.49 → 23.38 | 7.45 → 7.37 | 21.06 | 19.05 → 19.00 |
| 27.1.1.2387 | fixed | 10.35 → 10.13 | 9/12 | 17.17 → 19.01 | 7.27 → 7.06 | 21.06 | 19.00 → 19.00 |

Mixed CPU fell 6.0–9.2% in this matrix. Fixed CPU varied from
−4.2% to +1.5%. A separate 12-group run on 26.11 with 13 measured
queries per process gave 15.52 → 15.42 ms for fixed tags, with six
wins. A third variant with a dedicated stride loop took 15.70 ms and
was discarded. There is no reliable fixed-width speedup here. On
27.1 fixed tags, lower median CPU also came with higher elapsed time.

We repeated the comparison with only the two cached builds, running
six pairs of processes per case. Each process ran two warmups and 55
measured queries. All 3,960 measured queries returned the same ten
full blocks.

| ClickHouse | Tags | CPU ms | Wins | Elapsed ms | GC B/row |
| --- | --- | --- | --- | --- | --- |
| 26.9.59.12 | mixed | 12.76 → 11.63 | 6/6 | 16.02 → 15.44 | 5.56 → 6.13 |
| 26.11.32.9 | mixed | 12.85 → 12.09 | 5/6 | 16.69 → 16.00 | 6.23 → 6.39 |
| 27.1.1.2387 | mixed | 19.92 → 18.24 | 5/6 | 23.78 → 23.46 | 5.95 → 6.68 |
| 26.9.59.12 | fixed | 10.81 → 10.23 | 5/6 | 15.43 → 15.01 | 6.30 → 6.59 |
| 26.11.32.9 | fixed | 10.21 → 9.80 | 5/6 | 13.83 → 13.13 | 6.57 → 6.28 |
| 27.1.1.2387 | fixed | 12.82 → 13.99 | 2/6 | 15.44 → 17.21 | 6.46 → 6.56 |

For mixed tags, median CPU fell 5.9–8.9% in this repeat, with 47
wins in 54 pairs across both runs. The 27.1 fixed case reversed
direction. Its median CPU rose 9.1% while mean CPU across all queries
fell from 14.47 to 13.13 ms. Elapsed time increased in both runs
for that case. A third run confined to 27.1 fixed tags (24 pairs,
31 measured queries per process) gave 16.54 → 15.86 ms CPU, 15 wins,
24.02 → 21.15 ms elapsed and 6.56 → 6.70 B/row. The change in sign
leaves a possible regression under load unresolved.

In the three-way comparison the candidate allocated 65–76% fewer
bytes than the uncached control. The mixed profile allocated more
than the **cached** baseline in both runs. Cache reuse is sensitive
to GC timing. The uncached control also had a lower peak RSS
(12.38–13.75 MiB). Keep these trade-offs in mind when holding views
or running several clients.

To separate cache misses from index allocations, a second pair of
release builds used [receive counters](../../benchmarks/sdk_receive_meter.cr)
on 27.1. Each variant ran 33 measured queries per profile across three
processes. The table subtracts the payload capacity of fresh 16, 64
and 512 KiB allocations from the GC delta. The remainder includes
headers, segment metadata, index storage and any other allocations.
All figures are bytes per row. The last column counts copies inside
`ReceiveSlabs`, including prefixes of split values. It excludes the
kernel's socket copy. Do not compare metered CPU with the main run.

| Tags | GC total | Fresh buffer capacity | Remainder | Receive copies |
| --- | --- | --- | --- | --- |
| mixed | 6.1564 → 6.2275 | 4.0848 → 4.1561 | 2.0715 → 2.0714 | 0.04434 → 0.04044 |
| fixed | 7.4220 → 7.2766 | 7.3553 → 7.2098 | 0.0667 → 0.0668 | 0.02884 → 0.02746 |

Both mixed builds requested 1,980 ordinary slabs, 1,980 string windows
and 660 wide numeric buffers. Fresh payload capacity accounts for the
observed GC difference to within 0.001 B/row in this run. The mixed
index still needs two bytes per slot. No timing run collected these
counters, so the fraction attributable to misses there is unknown.

The 8,192-row control checked 80 blocks in all 792 samples. Across
six groups per case, mixed CPU changed by +5.2%, −1.7% and −13.3%
on 26.9, 26.11 and 27.1 respectively. Do not generalize the wide
result to smaller blocks. On 27.1 all 40 partial-tail samples had
20 blocks of 32,749 rows and a final 380 rows. Indexed TCP reads on
the same server took 26.72 → 25.41 ms (mixed) and 21.84 → 20.00 ms
(fixed) across six groups.

### Limits and escaped slices

The [reader tests](../../spec/sdk/native_optimization_spec.cr) split
a two-byte length at a slab boundary, compare sequential and indexed
addresses and vary the shared allowance by a single byte at the end
of a 65,536-slot run. Removing the run's allowance bound in an isolated
copy caused the latter test to report 344,133 remaining bytes instead
of 13. The real [TCP and TLS probe](../../scripts/support/native_client_probe.cr)
compared every tag, kept only interior slices from rows 10,001 and
40,000 (zero-based) and forced collection halfway through traversal.
The slices matched indexed addresses, remained read-only and survived
client close, four more collections and four queries through another
client on each Linux server.

On Linux, 234 SDK and integration examples passed in debug mode.
The release suite passed 233 before the split-prefix example was
added. All 32 decoder and receiver examples including that case then
passed in release mode and in a separate cache-disabled debug build.
All 15 receiver examples passed without GC. The macOS API audit
observed entry to 263/263 explicit concrete methods and documentation
for 129/129 types and 264/264 methods. These counts do not establish
line or branch coverage.

The [90-second smoke run](../../scripts/soak_sdk.py) completed 3,389,
3,385 and 3,395 Native queries on 26.9, 26.11 and 27.1 respectively,
plus 90 HTTP queries and three cancellations per client. Readback
verified 22,016 distinct inserted rows with no bad tags on each
server. This short mixed workload does not qualify sustained load.

## Receive cache stability

The old reader advanced independent read and write cursors on every
attempt. A checkout from an empty cache followed by one return and one
checkout missed the only available object. A rejected return could
similarly hide a vacancy. In a single-client diagnostic on 27.1.1.2387,
32 of 331 misses for 512 KiB buffers on mixed tags had another slot
available. All 943 misses on fixed tags found an empty cache. Each
profile made 1,840 wide requests. Looking in more slots alone could
not cover those empty bursts.

### Handoff and capacity

The [cache](../../src/crystal-click/internal/native/receive_slabs.cr) finds a
ready slot or a vacancy with a bit scan. A clear bit can also mean
that a reader or finalizer is between its two atomic operations. A
failed claim leaves the reference alone. A stale observation can claim
a newer ready object of the same size. Order carries no meaning.
A finalizer that collides with a paused handoff tries one more vacancy.
It never waits for a reader, scans all slots or allocates.

The lane pool starts with 64 units of 64 KiB. Each offer reserves one
or eight units by compare-and-set, refunding a failed publication.
An exclusive checkout refunds units only after taking the reference.
At most seven 512 KiB buffers fit alongside eight 64 KiB buffers.
Three direct 64 KiB requests can return the pool to four wide buffers
and room for 32 small ones. Each request can discard one surplus idle
reference, without rearming it. A run of 32 direct 64 KiB requests
without another wide request allows up to 64 small buffers when
space permits. String windows use the same small storage class in
both workloads. They neither advance the count nor trigger eviction.

A direct 512 KiB request restricts subsequent small returns to the
first 32 slots and resets the count. If a wide miss finds fewer than
eight free units, it can evict up to eight surplus small buffers.
Both policies are hints. Concurrent clients can change the preferred size without
changing the hard byte bound. The mask drains high slots first so
borrowed slots can be retired. Live views and allocations awaiting
finalization remain outside the bound.

The [handoff tests](../../spec/sdk/receive_cache_spec.cr) fill through
bit 63, force misses and rejected offers, change lane sizes and compare
the exact multiset of accepted and consumed references across four
threads. A second concurrent test drains both size classes and checks
that remaining credits plus payload equal 64 units. The separate
[lifetime probe](../../benchmarks/sdk_receive_lifetime.cr) checks the
same ceiling from actual checkouts with GC disabled during each burst.

Lending after just one direct small request failed that probe in 6 of
24 fresh macOS processes. One observed sequence had 48 small and two
wide hits. After taking 32 small buffers and requesting four wide ones,
returning small buffers first kept the cache stuck at two wide hits
per burst. The deterministic test forces this order. Waiting for a full
small working set leaves room for all four returns. With that policy,
40 fresh release processes on each of macOS and Linux passed the
original repeated-reuse test for every class. The test also retains
interior views through a collection and checks every retained byte.
It cannot predict when a particular object will finalize.

### Measuring collector CPU

On Linux with Boehm GC, the single-client
[receive meter](../../benchmarks/sdk_gc_meter.cr) counts collections
and samples the process CPU clock at collection start and end. Each
query checks the event count against the change in `GC.prof_stats.gc_no`.
The hook refuses to replace an existing handler. It runs only in the
diagnostic executable. The library never installs a hook or requests
a collection.

The JSON fields `receive.gc_cycles` and `receive.gc_cpu_ns` belong to
one query. The summary averages them over all measured queries,
including those with no collection. This is process CPU during those
intervals. It includes any other active threads and excludes work
outside the intervals, such as registering finalizers on cache hits.
Use an uninstrumented build to compare total client CPU and allocations.
Other builds omit both fields. Missing fields do not mean zero cost.

### Measured reuse and CPU on Linux

Arrows compare `7553dd7` to this reader on Ubuntu 24.04.5 arm64,
Crystal 1.21.0. The three real loopback servers used guest CPUs 0–3
and the client used CPU 5. The 27.1.1.2387 server was a development
build at `6bc6b16080f0`. Each release process ran two warmups on the
same TCP connection. The [scan](../../benchmarks/sdk_read.cr) checks
each value, row order and the actual block sizes for 655,360 rows.
Groups alternate process order. The tables use all measured queries
for mean allocated bytes and nearest-rank p95, the median of process
medians for CPU and wall time and the median process peak for RSS.
Wins count lower candidate CPU medians in matched groups.

**65,536 rows per block.** Twelve groups ran 13 queries per process.
The third arm disabled the cache. The sequence reversed each group
with the candidate always in the middle. The disabled reader allocated
25.56 B/row for mixed and 21.06 for fixed tags. It used 11.42–11.83 ms
and 9.59–9.74 ms of CPU respectively. Its peak RSS was lower at
12.61–13.75 MiB.

| Server | Tags | Mean B/row | p95 B/row | CPU ms | Wins | Wall ms | Peak MiB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 26.9.59.12 | mixed | 6.19 → 5.36 | 9.02 → 8.47 | 11.02 → 10.64 | 10/12 | 13.57 → 12.84 | 21.12 → 21.62 |
| 26.11.32.9 | mixed | 6.39 → 4.62 | 11.07 → 8.47 | 11.20 → 10.98 | 8/12 | 13.63 → 13.49 | 21.25 → 21.62 |
| 27.1.1.2387 | mixed | 6.25 → 3.95 | 10.78 → 8.27 | 11.19 → 11.08 | 8/12 | 14.12 → 14.65 | 21.25 → 19.37 |
| 26.9.59.12 | fixed | 7.36 → 5.68 | 10.27 → 7.37 | 9.23 → 9.23 | 4/12 | 12.12 → 12.43 | 21.39 → 17.97 |
| 26.11.32.9 | fixed | 7.46 → 5.57 | 10.17 → 7.46 | 9.18 → 9.09 | 8/12 | 11.73 → 11.60 | 21.36 → 17.89 |
| 27.1.1.2387 | fixed | 7.59 → 5.63 | 10.17 → 7.77 | 9.17 → 9.28 | 6/12 | 12.52 → 12.84 | 23.62 → 18.16 |

**Longer two-way check.** Six groups ran 39 queries per process.
A second run used 12 groups of 39 and reversed the initial order.
The following columns show the first run and the repeat separately.

| Server | Tags | Mean B/row | CPU ms | Wins | Repeat B/row | Repeat CPU ms | Wins |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 26.9.59.12 | mixed | 6.00 → 5.28 | 11.50 → 14.00 | 2/6 | 6.22 → 4.63 | 10.87 → 10.73 | 6/12 |
| 26.11.32.9 | mixed | 5.98 → 3.87 | 10.95 → 11.13 | 4/6 | 6.16 → 4.67 | 10.88 → 10.84 | 6/12 |
| 27.1.1.2387 | mixed | 6.01 → 3.54 | 10.91 → 10.81 | 2/6 | 6.22 → 3.37 | 11.05 → 10.95 | 7/12 |
| 26.9.59.12 | fixed | 6.58 → 5.43 | 9.18 → 9.28 | 3/6 | 6.87 → 5.35 | 9.16 → 9.27 | 5/12 |
| 26.11.32.9 | fixed | 6.74 → 5.63 | 9.12 → 9.03 | 2/6 | 6.89 → 5.56 | 9.04 → 8.95 | 6/12 |
| 27.1.1.2387 | fixed | 6.85 → 5.50 | 8.91 → 9.12 | 1/6 | 6.77 → 5.48 | 9.28 → 9.21 | 5/12 |

Mixed 26.9 had three candidate process medians above 16 ms and one
baseline median above 16 ms in the first long run. The difference
did not recur in the reverse run. Its cause remains unresolved.
Pooling all three series without dropping any observations gives
5,148 queries per reader. Mean allocation fell from 6.54 to 4.91 B/row
(25.0%). Mean CPU was 10.397 → 10.442 ms and median CPU was
10.387 → 10.339 ms. Mean wall time was 12.61 → 12.78 ms.
Within 27.1 alone, mean allocation was 6.555 → 4.517 B/row and mean CPU
10.45 → 10.34 ms. These data support lower allocation at this block
size. They do not establish a general reduction in total CPU or latency.

**8,192 rows per block.** Eight groups ran 17 queries per process.
Across 816 queries per reader, mean allocation was 3.62 → 3.11 B/row
and mean CPU was 11.33 → 11.12 ms. Fixed tags used more peak memory.
On 27.1 the mixed p95 increased despite fewer bytes on average.

| Server | Tags | Mean B/row | p95 B/row | CPU ms | Wins | Wall ms | Peak MiB |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 26.9.59.12 | mixed | 3.51 → 2.57 | 5.18 → 3.62 | 12.40 → 12.08 | 6/8 | 14.66 → 14.42 | 11.31 → 8.38 |
| 26.11.32.9 | mixed | 3.85 → 3.16 | 7.93 → 5.36 | 12.28 → 11.84 | 7/8 | 14.39 → 14.39 | 12.12 → 9.31 |
| 27.1.1.2387 | mixed | 3.85 → 3.12 | 7.03 → 7.42 | 12.20 → 12.16 | 5/8 | 14.22 → 14.19 | 12.12 → 8.44 |
| 26.9.59.12 | fixed | 3.39 → 3.08 | 5.56 → 4.60 | 9.89 → 9.55 | 7/8 | 12.27 → 11.15 | 12.12 → 15.94 |
| 26.11.32.9 | fixed | 3.66 → 3.45 | 5.70 → 4.87 | 9.92 → 9.69 | 5/8 | 11.85 → 11.85 | 12.12 → 17.50 |
| 27.1.1.2387 | fixed | 3.45 → 3.28 | 5.48 → 4.71 | 9.94 → 9.66 | 7/8 | 12.53 → 12.41 | 12.12 → 17.50 |

**Separate instrumented check at 65,536.** Each cell covers six
groups of 23 queries per reader. Each profile made 2,760 wide
requests per reader and server. The 64 KiB class served 8,280
string windows for mixed tags and 5,520 for fixed tags. Fewer
small hits can coexist with fewer allocated bytes when more
512 KiB requests hit. GC columns are means per query.

| Server | Tags | 64 KiB hits | 512 KiB hits | Collections | GC CPU ms |
| --- | --- | --- | --- | --- | --- |
| 26.9.59.12 | mixed | 8,033 → 7,850 | 2,086 → 2,530 | 6.428 → 5.420 | 1.233 → 1.088 |
| 26.11.32.9 | mixed | 8,039 → 7,525 | 2,180 → 2,312 | 6.000 → 5.022 | 1.065 → 0.888 |
| 27.1.1.2387 | mixed | 8,015 → 7,946 | 1,996 → 2,426 | 6.239 → 5.094 | 1.188 → 0.940 |
| 26.9.59.12 | fixed | 5,487 → 4,983 | 1,543 → 1,906 | 3.594 → 3.565 | 0.671 → 0.629 |
| 26.11.32.9 | fixed | 5,491 → 4,578 | 1,609 → 1,922 | 3.804 → 3.377 | 0.712 → 0.685 |
| 27.1.1.2387 | fixed | 5,497 → 4,902 | 1,618 → 1,895 | 3.790 → 3.565 | 0.699 → 0.655 |

Over these 828 queries per reader, mean CPU during collection fell
from 0.928 to 0.814 ms (12.3%). On 27.1 with 8,192 rows per block,
six groups of 17 measured 2.141 → 1.518 ms for mixed and
0.990 → 0.693 ms for fixed tags. Here the metered builds allocated
more on average (3.30 → 3.95 B/row) while the uninstrumented builds
allocated less. GC scheduling, instrumentation and conservative
roots can change when buffers return. Use the meter for attribution.

**Partial tail on 27.1.** A block size of 32,749 produced 20 full
blocks and a final 380 rows. These numeric lanes bypass the two exact
size classes. In four groups of seven queries, mixed CPU increased
11.42 → 12.08 ms and fixed CPU was 9.58 → 9.54 ms. With reversed
initial order and 12 groups of 21 queries, CPU rose 11.40 → 11.62 ms
and 9.43 → 9.62 ms respectively. Mean allocation was close at
18.23 → 18.12 and 16.08 → 16.09 B/row in the repeat.

**Changing sizes on one connection.** A temporary copy of the same
probe on 27.1 prebuilt both SQL strings and alternated 65,536 and 8,192
rows per block before starting each query timer. Each process ran a
warmup at each size followed by 15 pairs, with all data and block
checks enabled. In six groups, mean mixed allocation on the 8,192-row
queries rose from 6.88 to 9.50 B/row. With reversed initial order and
12 groups it rose from 8.84 to 9.50 B/row. Corresponding CPU medians
fell from 11.97 to 11.53 ms and from 11.91 to 11.58 ms. In the repeat
the other three cases used fewer bytes on average and less median CPU.
A separate metered run at the affected size saw 116.89 → 123.09 fresh
16 KiB slabs per query and 9.29 → 7.12 collections. It did not reproduce
the full allocation increase. The fixed-size results should not be
extrapolated to a client that changes sizes on every query.

### Slice and operational checks

The [live check](../../scripts/support/native_client_probe.cr) passed
over TCP and TLS on all three Linux servers and macOS 27.1.1.2331.
It kept interior views across client shutdown, four collections and
four competing queries of 196,608 rows. The Linux suite passed 242
examples, plus 40 focused release examples, 33 with the cache disabled
and 16 without GC. The seven cache tests passed 40 release runs per
platform. The macOS audit entered 263/263 tracked public methods and
found documentation for 129/129 types and 264/264 methods. This measures
API usage and documentation, leaving line and branch coverage unknown.

The [pressure test](../../scripts/benchmark_sdk_pressure.py) checked
one and four readers with queued insert batches on each server.
A separate [90-second smoke run](../../scripts/soak_sdk.py) completed
3,467, 3,461 and 3,469 Native queries on 26.9, 26.11 and 27.1. Each
client completed 90 HTTP queries and three cancellations. Each server
returned 22,272 distinct inserted rows with no bad tags. This short
run checks correctness under load. It does not establish sustained RSS.

## Reproduce

Point `CH_C` at the selected ClickHouse executable. Use a clean checkout
of the version being measured and the same compiler for both builds.

For the receive cache comparison, use `7553dd7` in the archive command
below, with 12 groups of 13 queries or six groups of 39 at 65,536 rows
per block. Use eight groups of 17 at 8,192. For the separate metered
comparison use six groups of 23 at 65,536. For the longer repeat use
12 groups of 39 queries with `--reverse`. The runner compares two
binaries at a time. Run the cache-disabled control separately.
To exercise repeated finalization without a server, run
`crystal run --release benchmarks/sdk_receive_lifetime.cr` and repeat
with `-Dcrystal_click_no_receive_cache`.

For a paired check of short string scans, run the following from the
current checkout. Use `650ee73` instead of `2268a41` to include the
earlier receive-window change. Copy the current harness into each
checkout so that both executables report actual block counts. These
commands use the host's default scheduling.

```sh
work=$(mktemp -d)
git archive 2268a41 | tar -x -C "$work"
cp benchmarks/sdk_read.cr "$work/benchmarks/"
(cd "$work" && crystal build --release benchmarks/sdk_read.cr -o "$work/before")
python3 -B scripts/benchmark_sdk_read.py --clickhouse "$CH_C" \
  --baseline-probe "$work/before" --mode scan --rows 655360 \
  --block-size 65536 --profile mixed --groups 12 --repeats 11 \
  --report "$work/wide.json"
```

Repeat with `--profile fixed` and with `--block-size 8192`, using
distinct report names. Use `--block-size 32749` for a partial tail.
For the longer paired run use `--groups 6 --repeats 55` at 65,536 rows
per block for both profiles.
To compare reuse, build the current probe with
`-Dcrystal_click_no_receive_cache` and use it as `--baseline-probe`.
To count transport reads, copies and reuse and to measure Linux GC CPU,
copy `benchmarks/sdk_receive_meter.cr` and `benchmarks/sdk_gc_meter.cr`
alongside `sdk_read.cr` in the baseline checkout. Add
`-Dsdk_receive_meter` to its build and `--receive-meter` to the runner.
Keep the instrumented results separate from timings.

To repeat the streaming comparison, compare this checkout with `a716008`
and select `native_unbuffered`. To repeat the earlier comparison, run
from `a716008`, substitute `dece283` below and include the other modes.

```sh
work=$(mktemp -d)
git archive a716008 | tar -x -C "$work"
cp benchmarks/sdk_read.cr "$work/benchmarks/"
(cd "$work" && crystal build --release benchmarks/sdk_read.cr -o "$work/previous")
for profile in fixed mixed; do
  python3 -B scripts/benchmark_sdk_read.py --clickhouse "$CH_C" \
    --baseline-probe "$work/previous" --rows 655360 --profile "$profile" \
    --mode native_unbuffered --repeats 9 --groups 8 \
    --report "build/sdk-native-cost/cpu-$profile.json"
done
```

For the earlier six-path comparison also pass `--mode views --mode buffered`,
`--mode native_views --mode native` and `--mode native_stream`.
For allocation runs replace `--repeats 9 --groups 8` with `--repeats 25`,
add `--mode columns` for the fixed TCP String control and run each profile
twice, adding `--reverse` on the second pass. Use distinct report names.
Each report includes all samples, the server version, compiler, platform,
profile, variant, group, process CPU medians and peak process RSS.

Run `crystal spec spec/sdk spec/integration --order 54459` and repeat with
`--release --order 86019`. See the [platform commands](07-platform-qualification.md#reproduce)
for the audit, guide examples, retention and soak checks. Repeat these
checks after changes to IO buffering, GC, layout, ownership or limits.
Refresh performance results for each new host, compiler, server or schema.
