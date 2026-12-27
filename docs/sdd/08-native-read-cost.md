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

* [StringLane](../../src/crystal_click/string_lane.cr) retains one
  segment per consecutive interval in a backing allocation. Equal byte
  lengths use a stride. At the first different length the lane allocates
  an end per slot, originally Int32 and now also UInt16 on TCP.
  Ends are relative to each segment, so a whole
  stream need not fit in an Int32. The uniform prefix remains implicit.
  A segment starts at a payload even if its length prefix was in a
  different slab. Later payloads skip the already validated wire prefix.
  Private packed segments contain no prefixes. Lookup never mutates a
  shared cursor. Interior segments use binary search.
* The [receiver](../../src/crystal_click/native/receive_slabs.cr) reads
  a lane larger than the slab into its own allocation. It copies the
  pending prefix once and can fill that unpublished suffix again. Earlier
  borrowed bytes remain immutable. Short straddling slots consume their
  pending prefix normally to avoid repeated tiny transport reads.
* [Column](../../src/crystal_click/batch.cr) resolves physical and
  logical counts at construction. It uses the charged wire length for
  a complete string lane. A partial row callback still accounts for
  exactly the completed prefix, including lengths and nested offsets.
* The [reader](../../src/crystal_click/native/reader.cr) checks that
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
[reader](../../src/crystal_click/native/reader.cr) made 8,207 calls.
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

* [Typed access](../../src/crystal_click/mapping.cr) checks nominal
  types at binding, retains the row bounds check and decodes non-nullable
  numbers from their little-endian byte lane. It accepts unaligned starts.
  Dynamic access, nullable flags, Bool and nested mappings retain their
  existing semantics.
* The [decoder](../../src/crystal_click/native/reader.cr) consumes complete
  one-byte-length slots already available in a receive slab. It checks each
  slot against the wire, block and shared allocation allowances and commits
  a run together. A split value, multi-byte prefix or limit boundary goes
  through the scalar decoder. It retains canonical VarUInt validation and
  the order of charges on failure. The next packet remains available.
* The [index](../../src/crystal_click/string_lane.cr) uses a stride for
  equal widths. A varying TCP or TLS lane starts with UInt16 ends when
  possible. Each end is relative to its own backing allocation. The first
  end above 65,535 selects or promotes to Int32. Promotion copies only
  initialized ends and can temporarily hold both tables. An earlier
  uniform prefix has no stored entries to read. The S8 logical budget
  stays conservative.
* The [client](../../src/crystal_click/client.cr) passes the current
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

## Reproduce

Point `CH_C` at the selected ClickHouse executable. Use a clean checkout
of the version being measured and the same compiler for both builds.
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
