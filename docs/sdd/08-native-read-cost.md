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
  one Int32 end per slot. Ends are relative to each segment, so a whole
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

## Matched results

These runs used Crystal 1.22.3 in release mode on macOS arm64 and a
loopback ClickHouse 27.1.1.2331 testing server. Both builds used the
[same validation loop](../../benchmarks/sdk_read.cr). The baseline is
`dece283`. TCP modes run the query on a reused connection. Decoder modes
use Native bytes obtained by transfer from the same server before timing.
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
and 38.7–40.2 ms. There is no reliable speedup in that case. Fixed TCP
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
[long Linux run](07-platform-qualification.md#sustained-workload)
belongs to the earlier implementation.

In three fresh processes per mode the [retention probe](../../benchmarks/sdk_retention.cr)
kept about 32.25 MiB of additional used GC heap alive with 64 small
views into separate 512 KiB inputs. After the views went out of scope,
the difference was 0–4 KiB. Detached tags showed no measured increase
after collection. These measurements describe reachable heap at specific
collection points. RSS can remain higher.

## Reproduce

Point `CH_C` at the selected ClickHouse executable. From the updated
checkout, build an identical benchmark against the earlier SDK. Use the
same compiler and a clean source tree for both variants.

```sh
work=$(mktemp -d)
git archive dece283 | tar -x -C "$work"
cp benchmarks/sdk_read.cr "$work/benchmarks/"
(cd "$work" && crystal build --release benchmarks/sdk_read.cr -o "$work/previous")
for profile in fixed mixed; do
  python3 -B scripts/benchmark_sdk_read.py --clickhouse "$CH_C" \
    --baseline-probe "$work/previous" --rows 655360 --profile "$profile" \
    --mode views --mode buffered --mode native_views --mode native \
    --mode native_stream --mode native_unbuffered --repeats 9 --groups 8 \
    --report "build/sdk-native-cost/cpu-$profile.json"
done
```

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
