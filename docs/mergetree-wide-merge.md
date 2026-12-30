# Streaming Wide merges in CrystalClick

Use an embedded table outside ClickHouse server data directories. For a sorted
`UInt64` key and a binary `String` value, `insert_stream` accepts incremental
rows and `merge_parts` replaces 2–16 adjacent active parts with one part.
The original `merge_adjacent` remains available within the W5 two-part
limits. The streaming API does not support JSON, arbitrary ClickHouse parts,
mutation semantics or a background scheduler.

```crystal
require "crystal-click/storage"

table = CrystalClick::EmbeddedMergeTreeTable.create(ARGV[0], "pk", "v")
names = Array.new(4) do |part|
  table.insert_stream(rows_per_mark: 256) do |sink|
    1000.times do |i|
      key = (4 * i + part).to_u64
      sink.append(key, "row-#{key}".to_slice)
    end
  end
end
puts table.merge_parts(names, rows_per_mark: 256) # all_1_4_1
reopened = CrystalClick::EmbeddedMergeTreeTable.open(ARGV[0])
reopened.scan_typed(["pk", "v"], batch_rows: 128) do |batch|
  keys = batch.values_for("pk", UInt64)
  values = batch.strings_for("v")
  keys.each_with_index { |key, i| raise "wrong row" unless values[i] == "row-#{key}" }
end
reopened.reclaim_obsolete! # optional, after releasing all reader leases
```

Pass the names in ascending block order. Inside one output, ties keep
source block order, then original row order. Other active parts remain in
block order. The table does not globally sort an arbitrary selection.
`sink.append` copies the value before returning. Do not retain the sink
or a scan batch after its block.

## Memory and correctness

- A [cursor](../src/crystal-click/internal/wide_merge_cursor.cr) walks
  the raw primary index and three raw adaptive mark streams with one-mark
  lookahead. The SDK profile has a separate String length stream and one
  LZ4 frame for each nonempty lane of a granule. Empty String granules can
  share a physical offset. Each granule has at most 65,536 rows and 16 MiB
  of String bytes. A larger individual value fails. The
  [sink](../src/crystal-click/internal/wide_merge_sink.cr) flushes early
  when the next row would cross the byte cap. Byte counts, row totals and
  offsets use 64-bit arithmetic. A part can have at most `Int32::MAX` data
  marks. Filesystem and table inventory limits still apply.
- For the `UInt64, String` pair, array inserts pack String lengths and
  payloads using the same bounded LZ4 policy as streaming inserts and
  merges. Key frames stay literal. The [encoder](../src/crystal-click/internal/part_writer_infrastructure/stream_encoding.cr)
  probes binary payloads of 4 KiB through 4 MiB for a regular stride.
  A sample only selects a distance. Each match needs a growing word,
  unchanged high bytes and an exact match of the next eight bytes.
  A mismatch or counter reset discards that attempt and runs the general
  encoder, which can fall back to literals. There is no required String
  layout or new on-disk tag. The resulting frame fits the literal bound
  but can be larger than a frame found by the general match search.
- Each cursor owns one compressed scratch buffer. Key and length frames
  decode into separate buffers. For the last lane, a checked LZ4 frame
  containing only a canonical final literal sequence can supply the
  payload directly. Other frames decode into a separate payload buffer.
  The cursor verifies the expected size and both stream hashes on either
  path. A borrowed payload expires on advance. Each sink reuses one
  encoded frame and one match table across its lanes. The sorted
  [merge](../src/crystal-click/internal/embedded_stream_merge.cr) can
  write a prefix of whole granules directly for four inputs. A granule
  must fit the remaining row and byte limits. Its last key must precede all
  other heads or win a tie by source ordinal. The cursor checks every
  adjacent key before the sink copies the key, length and payload lanes.
  The sink checks the boundary with the preceding output as well.
- On both passes the [cursor](../src/crystal-click/internal/wide_merge_cursor.cr)
  tests whether all decoded String lengths match by comparing the lane
  with itself shifted by one word. If they match, it bounds the common
  length by the 16 MiB limit divided by the row count before multiplying.
  Other marks use checked addition.
  In a disjoint padded buffer, the [LZ4 decoder](../src/crystal-click/internal/lz4.cr)
  can expand two one-literal, 15-byte matches together when both tokens
  and offsets agree and the source lies in initialized history. It handles
  distance 16 separately and uses the ordinary loop for other distances
  below 32. Long overlapping matches expand by doubling the initialized
  prefix. Both passes still decode and check their own frames.
- At the first overlap or split, a two-level tournament merges the four
  current input windows. Earlier sources win ties within and between
  pairs. Only the winning pair needs an update. Each pass borrows fresh
  windows over the remaining keys, String lengths and payloads. The winner
  checks the next key for order and advances its local offsets. The first
  input or output boundary ends the batch. All cursors account for the
  exact rows and bytes consumed. The next batch borrows fresh windows.
  Normal cursor transitions check order across marks, the primary index,
  stream hashes and EOF. On the first exhausted source the tournament
  gives way to a heap of source ordinals, which also handles other fan-ins.
- During four-way emission the batch writes into unused space in the
  current output mark. It checks each key and commits row and byte counts
  together. If a String needs more space, the sink commits the prefix
  before the ordinary append grows the buffer or starts a new mark at
  the 16 MiB limit. A new batch borrows fresh slices after any resize or
  flush. The on-disk format and the output mark policy are unchanged.
- The [streaming sink](../src/crystal-click/internal/wide_merge_sink.cr)
  derives the three physical stream names once. It needs a readable,
  writable and searchable staging directory. On Linux x86-64 and ARM64
  and macOS ARM64 it opens that directory once and checks its identity.
  An empty directory rules out all 14 initial name collisions. A nonempty
  one still gets each no-follow lookup before any output is created.
  All seven streams and seven metadata files use exclusive, no-follow
  creation relative to the opened directory, including `checksums.txt`.
  A late collision fails the write without truncating the colliding file.
  The sink closes the directory and streams on both success and failure.
  A caller using the sink directly still owns partial files after an error.
- Before publication a second pass reopens every input and the closed
  stage. It compares a prefix of whole input granules when each fits in
  the remaining staged mark and its last key wins against every other
  head, including the source ordinal on ties. It checks every adjacent
  key for order and compares the decoded keys, String lengths and payload
  bytes exactly. Lengths matter even when the concatenated bytes agree.
  Both cursors advance through the ordinary mark and EOF checks. At the
  first overlap or split boundary, the stable merge resumes from the
  current heads. With four live inputs a separate comparison batch checks
  each key, length and payload directly against the staged lanes before
  advancing the staged cursor. Its boundaries follow the reopened stage,
  even when the inputs have different mark grids. The heap checks rows
  individually. Both passes share winner selection. Neither retains a
  result-sized buffer or reuses a digest from the other pass. Both check
  order, frame boundaries and checksums, raw and physical stream hashes,
  index keys, mark grids, cardinality and final sentinels. The second pass
  still reads all input and output data.
- Before staging and again before publication, the catalog validates all
  active parts. Selected sources use the streaming cursor's layout checks
  for the exact file set, schema, checksums, mark grid and primary index.
  A 32-character column name can alias a hashed stream name. Those schemas
  and paths beyond the general reader's length limit go through the
  original catalog validator. Unselected parts keep their usual checks.
  A merge computes the expected stream names, file and checksum inventories,
  columns and substream declarations once. With four ordinary inputs this
  schema serves 17 independent inspections. Each catalog pass inspects four
  inputs, each merge pass opens four fresh cursors, and verification opens
  the stage. No file observations or validation results cross inspections.
- On Linux x86-64 and ARM64 and on macOS ARM64, each inspection borrows
  the enumerated directory descriptor for child type and size checks and
  small metadata opens. It rejects a fifteenth child, checks the opened
  directory against its original identity, then checks the pathname again
  before returning. Other targets retain path-based child operations.
  The directory handle is closed even on rejection. This scoped check does
  not provide a filesystem snapshot. Data lanes and large mark and index
  files still use ordinary streaming opens and require immutable parts.
- On Unix, each cursor holds at most four checked descriptors for mark
  files and the primary index during construction. The limit is 4 KiB
  per file. The initial read uses a no-follow open, verifies the regular
  file's identity and size and reads one byte past the expected length
  to detect growth. After opening the data lanes, the cursor checks each
  path again without following symlinks and rereads the same descriptor
  from offset zero at the point of use. The bytes must match exactly.
  The cursor consumes the second copy with the usual hash and sentinel
  checks. Construction releases the descriptors on success and failure.
  Larger files stay streaming. Standalone catalog inspections keep no
  descriptors. Parts must still be immutable while in use.
  For a one-granule part, each nonempty data lane has one bounded frame
  read and needs no additional IO buffer. All data lanes open before any
  frame is read. The first index key is fetched after decoding the first
  granule's data lanes.
- On Linux with glibc on x86-64 and ARM64, cursors request up to 8 MiB
  of read-ahead past the current String frame in 256 KiB chunks. This
  applies to physical String streams of at least 32 MiB. A refused hint
  disables advice for that cursor. No byte is accepted from a hint.
  Each frame still requires a bounded read and all stream checks. Other
  platforms use the same read path without the hints.
- Working buffers scale with fan-in and granule size. The runtime,
  filesystem cache, independent readers and other merges need their own
  capacity. The library does not enforce a process-wide RAM quota. Reserve
  disk space for all inputs and the staged result together. Covered sources
  persist until explicit reclamation. The 8 GB result below is a measured
  single-merge workload under an external hard limit.
- The shared `writer.lock` pins files for scans and streaming merges.
  A short lock on the immutable manifest protects inventory, stage
  reservation and the marker transition. A successful rename consumes
  the stage. Only an interrupted merge reacquires the lock for stage
  cleanup. The streaming table checks that the stage name still refers to
  the original directory before publication or error cleanup. A detected
  replacement is left alone. The identity test and rename are separate
  system calls. An overlapping winner invalidates the loser's active
  interval. A failed rename cannot replace an existing
  directory. A process killed before marker creation can leave an invisible
  stage or a reserved orphan. After marker creation readers see the new
  generation. A pinned reader can finish on the older files. A snapshot of
  paths alone does not pin them. Use `with_part_paths` while directly
  reading those files. Inserts and reclamation require the exclusive
  writer lock and can wait for long scans or merges.
- This assumes cooperating processes, immutable committed files and local
  advisory locks. It provides process-crash recovery, with no promise of
  power-loss durability, protection from arbitrary external filesystem
  edits or exactly-once retries. Consume `scan_typed` to completion for
  whole-stream checks. Previously emitted batches cannot be retracted if a
  later block fails. A large embedded part uses sequential typed scans and
  can feed another streaming merge. Direct `WidePart`, general
  `WidePartTable`, primary-key candidate scans and the W5 pair merge
  keep their existing limits. Small parts alongside large ones keep their
  existing reader, including legacy values over 16 MiB.

## Reproducing the packed file sizes

Run the [small probe](../benchmarks/mergetree_merge.cr) from the repository
root. It uses 16-byte binary values containing the source and row ordinals.
The final two arguments select zero readers and one run.

```sh
work=$(mktemp -d)
CRYSTAL_PATH="$PWD/src:$(crystal env CRYSTAL_PATH)" crystal build --release \
  benchmarks/mergetree_merge.cr -o "$work/merge"
"$work/merge" "$work/fresh" interleaved 4 32768 0 1
```

For this fixture, total input file sizes fell from 4,217,088 bytes at
`1486ccc` to 1,588,780. The merged part fell from 1,950,573 to 1,586,461
bytes. Its literal key stream alone occupies 1,053,104 bytes. These counts
depend on the payload and granularity. They measure files, not device I/O.
Rerun the probe when changing the codec, packing policy or fixture. The
historical comparisons below use the versions named in each study.

## Repeated key scans during four-way merges

The current [probe](../benchmarks/mergetree_merge.cr) compares all bytes
of each contiguous UInt64 result inside the scan timer, matching the
[native probe](../benchmarks/clickhouse_read_rows/wide_merge.cpp).
A separate control used the previous element-wise equality check. Both
checks cover every key. Do not combine their rates in a speedup estimate.

On EPYC the element-wise control reproduced a drop from 744 to 648 million
keys/s between `d225e92` and `8102b97` with one reader during a merge.
With the byte check the same control gave 878 and 872. With the
[updated frame cache](mergetree-wide-reuse.md#what-can-be-reused) the
two controls gave 834 and 1,260 respectively. The size of the earlier
regression depends on the validation loop and build. These measurements
do not identify an instruction-level cause.

The following medians use a common byte check in all SDK builds. Each
case covered all 24 orders of the three SDKs and ClickHouse 27.1
(`5990dba`), after a discarded warmup per engine. Each input had 32,768
interleaved keys and 16-byte String values. A reader repeatedly scans the
first input's keys. Rates sum complete verified scans inside the merge
interval, in millions of keys per second. Merge times are milliseconds
without readers. Each SDK cell shows `8102b97` followed by the updated
reader. The native probe retains its C++ reader across scans.

| Host | SDK 1 reader | CH 1 | SDK 4 readers | CH 4 | SDK merge | CH merge |
|:---|---:|---:|---:|---:|---:|---:|
| EPYC 9R14 | 874 → 1,256 | 132 | 3,580 → 5,036 | 525 | 12.304 → 12.309 | 14.067 |
| M2 Max | 982 → 1,409 | 229 | 3,030 → 3,662 | 877 | 11.946 → 12.117 | 9.040 |
| Graviton5 | 1,068 → 1,351 | 207 | 1,792 → 2,342 | 348 | 9.063 → 8.870 | 10.484 |

On these inputs the updated SDK kept the earlier merge gain over
`d225e92` (13.617, 13.031 and 10.210 ms respectively). There was no
uniform gain over `8102b97`. With four readers, paired median merge
throughput changed by +0.2% on EPYC, −3.1% on M2 Max and −1.5% on
Graviton5. The shared two-vCPU Graviton5 hit its 320 MiB cgroup limit
without an OOM kill. Different key distributions, cold scans, larger
working sets, storage and compiler changes require fresh measurements.

## One merger with concurrent readers

The small matrix below covers the initial streaming implementation at
`a959bc5`. The separate capacity test used three earlier build states,
as described under [Capacity test](#capacity-test). Both studies predate
the later changes to buffer reuse and heap repair.

CrystalClick improved over its previous pair merge in all nine cases.
ClickHouse 27.1 completed merges faster in all 45 matched cases.
In the 27 cases with readers the SDK's aggregate rate on the retained key
column was 3.10–5.67× the native rate. This is a hot, repeated key scan.
It does not predict cold reads, String throughput or query speed.

[All medians](../benchmarks/mergetree_types/wide-merge.csv) ·
[Per-run timings](../benchmarks/mergetree_types/wide-merge.json.gz) ·
[Graviton5 repeat](../benchmarks/mergetree_types/wide-merge-graviton-repeat.json.gz)

### How sensitive is the reader advantage?

The SDK already checked 3.24–5.70× as many keys per second before the
merge. In **22 of 27** primary cases ClickHouse retained a larger
fraction of its own control rate. For each measured process, divide the
aggregate busy rate by the sum of its workers' pre-merge rates, then
take the median of six fractions. Dividing the two medians instead gives
the same count but changes individual cases. On the separate Graviton5
repeat those two methods give 6/9 and 5/9. This metric includes start
synchronization, competition for CPU and incomplete scans at both ends.

After the control, the SDK keeps scanning while C++ workers wait at a
barrier. The median fraction of the merge outside a worker's first
complete scan start and last complete scan end was 0.15% for the SDK
and 1.33% for C++. An outlying C++ worker missed 92.97% of its window.
Recomputing aggregate rates from each worker's own first-to-last span
gives 3.07–5.61× in favor of the SDK. Even crediting C++ with two extra
hypothetical scans per worker yields 2.98–5.47×. The latter is a stress
test of the boundary rule. Neither adjustment isolates the cost of
contention. Both series, considered separately, agree on the directions
of the original absolute reader and merge latency comparisons.

### Two parts, 65,536 rows, no readers

Times are median milliseconds. Speedup is the previous SDK time divided
by the new SDK time.

| Host | Keys | Previous SDK | Streaming SDK | Speedup | ClickHouse |
|:---|:---|---:|---:|---:|---:|
| EPYC 9R14 | disjoint | 21.18 | 14.19 | 1.49× | 5.16 |
| EPYC 9R14 | partial | 20.66 | 14.61 | 1.41× | 6.64 |
| EPYC 9R14 | interleaved | 21.23 | 14.74 | 1.44× | 8.19 |
| M2 Max | disjoint | 20.03 | 16.28 | 1.23× | 4.21 |
| M2 Max | partial | 19.36 | 15.79 | 1.23× | 4.78 |
| M2 Max | interleaved | 19.01 | 16.42 | 1.16× | 5.75 |
| Graviton5 | disjoint | 13.53 | 9.88 | 1.37× | 3.66 |
| Graviton5 | partial | 13.67 | 9.70 | 1.41× | 4.61 |
| Graviton5 | interleaved | 13.93 | 10.42 | 1.34× | 6.00 |

### Four interleaved parts, 131,072 rows

The last two columns are aggregate **millions of keys checked per second**
during the merge. The denominator is the complete merge interval.

| Host | Readers | SDK ms | CH ms | SDK Mkeys/s | CH Mkeys/s |
|:---|---:|---:|---:|---:|---:|
| EPYC 9R14 | 0 | 32.34 | 14.51 | — | — |
| EPYC 9R14 | 1 | 32.06 | 14.82 | 739 | 131 |
| EPYC 9R14 | 2 | 32.26 | 14.82 | 1475 | 263 |
| EPYC 9R14 | 4 | 32.91 | 14.88 | 2922 | 523 |
| M2 Max | 0 | 33.99 | 9.87 | — | — |
| M2 Max | 1 | 37.26 | 11.03 | 838 | 223 |
| M2 Max | 2 | 36.70 | 10.88 | 1611 | 431 |
| M2 Max | 4 | 38.67 | 10.76 | 2641 | 852 |
| Graviton5 | 0 | 24.17 | 10.89 | — | — |
| Graviton5 | 1 | 24.10 | 10.69 | 929 | 206 |
| Graviton5 | 2 | 53.79 | 21.11 | 1431 | 308 |
| Graviton5 | 4 | 80.67 | 42.25 | 1595 | 360 |

### Workload and interpretation

- The [SDK probe](../benchmarks/mergetree_merge.cr) compares the previous
  `merge_adjacent` at `6ac074fd8bc2624f8175adff1643b946e16a7b3b` with
  `merge_parts`. The [native probe](../benchmarks/clickhouse_read_rows/wide_merge.cpp)
  uses `StorageMergeTree::optimize(final=true)` at ClickHouse 27.1 revision
  `5990dbacadd0f1d4cfbc52e5301140dd274fb90a`. It checks that all input
  parts are active before the merge and a single Wide result is active after.
  Each engine times the request through publication. The SDK's staged
  replay is included. Fixture setup, reopening, exact comparison of every
  result against the sorted key and payload oracle, and cleanup are outside.
- Each part has 32,768 rows in four granules. For zero-based part `p`,
  row `i`, size `n` and fan-in `k`, the three distributions use
  `p*n+i`, `p*(n/2)+i` or `k*i+p`. The 16-byte String contains little-endian
  UInt64 values for the source ordinal and row. Duplicate keys exercise
  stable ordering. The logical inputs match. Each engine writes its own
  physical parts. Four interleaved inputs occupied 4,217,088 bytes in the
  SDK and 1,062,721 in ClickHouse. The outputs used 1,950,573 and 759,153
  bytes respectively. The SDK sums part files and ClickHouse reports
  `getBytesOnDisk()`. Neither count measures device traffic.
- Independent workers pin the oldest source part, keep their open reader
  and reuse output buffers. Each scan checks all keys against a contiguous
  oracle. The SDK uses `open_reusable_numeric`. C++ uses retained
  `IMergeTreeReader::readRows` with checksums and synchronous marks.
  Each worker warms up, then records a control rate for at least 20 ms
  before the merge. The busy rate counts only complete, verified scans
  whose endpoints fall inside the merge. All 756 measured worker runs
  contributed at least one such scan. This does not establish simultaneous
  CPU residency. The CSV also reports the sum of idle worker rates.
- The [driver](../scripts/benchmark_wide_merge.py) runs two series in
  opposite order. Each case in each series uses one discarded process
  followed by three measured fresh processes. Medians use the six
  retained observations, 594 timed merges in total. Process RSS includes
  setup and verification. The archive includes the discarded runs.
- Hosts were an AMD EPYC 9R14 on Linux x86-64, an Apple M2 Max on macOS
  ARM64 and a shared two-vCPU Graviton5 t9g.medium on Linux ARM64.
  EPYC timings used CPUs 8–16 while the capacity test used 24–27 on a
  separate disk. The shared host's 512 MiB benchmark cgroup had swap
  disabled and peaked at 201,875,456 bytes. Host swap counters changed
  outside that cgroup. A second complete Graviton5 series peaked at
  183,169,024 bytes with no swap-out change on the host. With four
  readers and interleaved keys it measured 78.64 / 32.97 ms and
  1,610 / 342 Mkeys/s (SDK / ClickHouse). Keep both series separate.
  Five runnable workers compete for two vCPUs. These are host observations,
  with no extrapolation to a dedicated Graviton or ClickHouse Cloud.

## Capacity test

The capacity workload uses four interleaved parts on EPYC, each with
4,590,000 rows. The primary key is `4*i+p`. Each 8,192-byte value starts
with that key in little-endian order. The remaining bytes come from a
deterministic 32 MiB pool. Each granule contains 256 rows. This low
compressibility deliberately makes the physical test large. Every frame
uses LZ4, including literal sequences. Framing and literal expansion can
make these files slightly larger than the uncompressed data. The threshold
counts the lengths of the compressed `.bin` files alone. Marks, indexes,
metadata, holes and hypothetical compression ratios contribute nothing.

The budget is 8,000,000,000 bytes, including charged file cache, with
swap disabled. Each phase gets a fresh Linux cgroup v2 on CPUs 24–27.
The encrypted gp3 disk was provisioned for 5,000 IOPS and 1,000 MiB/s.
It grew from 400 GiB to 465 GiB between the SDK and native runs.
Both engines used the same ext4 filesystem. This measures one merger without concurrent readers at capacity. The
three-host reader matrix above is a separate small workload.

The [SDK capacity probe](../benchmarks/mergetree_merge_large.cr) writes,
merges, then reopens in separate processes. The final scan checks global
offsets, key order and every payload byte. The
[ClickHouse check](../scripts/check_wide_merge_clickhouse.py) attaches the
SDK output in a fresh disposable store. It then runs a separate native
merge over hard links to the four original input files. Background merges
are stopped before attachment. The native timer brackets
`SYSTEM START MERGES` and `OPTIMIZE TABLE ... FINAL` with two server
timestamps in one process. It excludes process startup, attachment,
separate validation and cleanup. The SDK uses a monotonic timer around
`merge_parts`, including source replay and verification before publication.
Neither timing includes the extra filesystem sync between phases.

For both outputs, ClickHouse reads the two columns in a single thread.
The [independent RowBinary checker](../benchmarks/mergetree_merge_oracle.cr)
requires the exact key, encoded String length, prefix and 8,184 remaining
bytes per row, then EOF. It does not call the SDK reader. The checker also
requires a successful `CHECK TABLE` and exactly one active Wide result.

### Observations on the large fixture

[Phase records, build hashes and decoder pilot](../benchmarks/mergetree_types/wide-merge-large.json)

Four fully allocated LZ4 inputs of 37,823,877,096 bytes each totaled
**151,295,508,384 bytes** for 18,360,000 rows. Both engines merged
the same four streams on the same EPYC. Each timed phase ran once.

| Operation | Elapsed seconds | Output stream bytes |
|:---|---:|---:|
| SDK generate and publish four parts | 667.924 | 151,295,508,384 |
| SDK merge with staged replay | 1,466.480 | 151,295,508,301 |
| SDK reopen and check every row | 485.765 | — |
| ClickHouse 27.1.1.2425 native FINAL | 1,386.626 | 150,410,295,511 |

The SDK merge took 79.85 seconds longer. This difference describes two
sequential executions. The runs used different disk capacities and
validation policies, with no randomized repeats. Neither the generation
nor the full verification timing is a matching native read or write
benchmark. See [complete writes](mergetree-wide-pack.md) and
[retained reads](mergetree-wide-hot.md) for the paired small workloads.

The SDK merge reached 67,992 KiB (66.4 MiB) maximum process RSS. Its
cgroup reached 8,000,000,000 bytes including charged cache. Both engines
passed the external limit with zero swap usage and zero OOM events.
Process RSS in the native record covers the largest process across the
whole invocation, including verification. It is not a simultaneous
total or an isolated native merge measurement. The independent readbacks
both verified all 18,360,000 complete rows and EOF, and both
`CHECK TABLE` calls returned 1.

The initial native command could exit successfully with four active
parts still present. The active-part check rejected that attempt.
With `optimize_throw_if_noop=1`, ClickHouse reported code 388 with
246.83 GiB free and unreserved versus 281.82 GiB required. The measured
native result is from the larger volume, after checking the transition
from four active Wide parts to one. No declined attempt contributes a
timing.

### Reusing private decoder buffers

An exploratory counterbalanced sequence (ABBA followed by BAAB) compared
allocating versus reusing the decoder buffers within a cursor on
smaller cached fixtures. EPYC, with 1,318,479,608 input bytes, improved
from 3,175.44 to 2,138.35 ms by median (1.48×). M2 Max, with
296,658,128 bytes, went from 647.45 to 704.07 ms. The four reuse times
on M2 Max ranged from 469.68 to 1,065.86 ms. These observations motivate
buffer reuse. They do not establish a portable speedup or measure its
effect at 150 GB.

The large test spanned three SDK source states. Preparation used the
pre-reuse build, the merge used the reusable decoder and the final
readback used a later scan-dispatch adjustment for tables containing
both small and large parts. The evidence records each build separately.
A new run with the current tree uses the same build for all three
phases.

### Follow-up with Linux read-ahead

A separate run on 2026-12-28 UTC used the same four original inputs
(151,295,508,384 compressed bytes) on the same 465 GiB disk for both
engines. The SDK source digest from `benchmark_wide_merge.tree_digest`
starts with `a7ae2f004c31427d`. ClickHouse 27.1.1.2425 ran first after
instance start. Before the SDK run, none of the 36,937,384 pages in the
12 input data files were resident in the host file cache. Both runs used
CPUs 24–27, an 8,000,000,000-byte cgroup and no swap, with zero OOM events.

| Operation | Elapsed seconds | Output stream bytes |
|:---|---:|---:|
| ClickHouse native FINAL | 1,346.852 | 150,410,295,511 |
| SDK merge including staged replay | 597.496 | 151,295,508,301 |
| SDK reopen and check every row | 141.593 | — |

Both outputs passed the independent ClickHouse RowBinary readback of
18,360,000 rows and EOF, plus `CHECK TABLE`. This is one fixed-order
comparison with no concurrent readers. The native time divided by the SDK
time was 2.25. The earlier capacity measurement used different SDK code.
It cannot isolate the effect of read-ahead.

A separate 1,318,479,608-byte control used the same source with only the
advice call disabled. In off/on/on/off order the four merges took 5.254,
2.001, 2.007 and 5.233 seconds, respectively. All 14 files of each output
matched byte for byte. This smaller input fits in the memory budget.
On the short three-host workload above, the new SDK still took longer
than the native merger in all 45 primary cases by median.

## Reproduce

Use Crystal 1.22.3 in release mode. From the repository root, validate
the stored measurements and run the relevant specs. The source check
intentionally fails after changes to the measured code. The archive tests
can still replay historical results.

```sh
python3 -B scripts/benchmark_wide_merge.py --check-source
python3 -B scripts/test_wide_merge.py
crystal spec -Dcrystal_click_test_failpoints spec/embedded*_spec.cr \
  spec/wide_merge*spec.cr spec/part_checksums_spec.cr \
  spec/wide_lz4_numeric_packing_spec.cr spec/wide_part_writer_spec.cr
```

To collect a new small matrix, use a fresh checkout per host. Set
`CH_SRC` to a clean checkout of the pinned ClickHouse source and
`CH_BUILD` to its unprofiled Release Ninja build with
`clickhouse-read-rows` already built. Set `host` to `linux-x86_64`,
`linux-arm64` or `macos-arm64`. The Linux ARM64 run used cross-compiled
objects linked on the target host. Execute the driver on the target
architecture, keeping the native binary's adjacent `build.json`.

```sh
set -eu
out="$PWD/build/merges"
mkdir -p "$out/legacy" "$out/work"
git archive 6ac074fd8bc2624f8175adff1643b946e16a7b3b src | tar -xf - -C "$out/legacy"
stdlib=$(crystal env CRYSTAL_PATH)
cp benchmarks/mergetree_merge.cr "$out/legacy/probe.cr"
(cd "$out/legacy" && CRYSTAL_PATH="$PWD/src:$stdlib" \
  crystal build --release -Dlegacy_merge probe.cr -o ../old)
export CRYSTAL_PATH="$PWD/src:$stdlib"
crystal build --release benchmarks/mergetree_merge.cr -o "$out/sdk"
python3 -B scripts/wide_merge_build.py --clickhouse "$CH_SRC" \
  --build-dir "$CH_BUILD" --output "$out/native"
python3 -B scripts/benchmark_wide_merge.py --legacy "$out/old" \
  --sdk "$out/sdk" --cpp "$out/native/clickhouse-wide-merge" \
  --work "$out/work" --output "$out/$host.json"
```

Collect all three JSON files into one directory. Use
`python3 -B scripts/benchmark_wide_merge.py --import-dir "$results"`
to replace the main archive and CSV after reviewing the new series.
The Graviton repeat is a separate run. Keep it with its matching primary.

For the capacity workload, use an empty disposable directory `$scratch`
on a local filesystem supporting hard links, an official 27.1 binary
`$ch`, a delegated systemd user scope with memory accounting and GNU
time. Pick four allowed CPUs in `$cpus`. Running these commands without
removing either output needs room for the original inputs and SDK
output **plus** the native reservation of about twice the input size.
Start with at least 650 GB free and check the actual unreserved space
before the native merge. To smoke-test the same steps, use `n=40000`
and `minimum=1300000000` instead. Use synthetic data only. The temporary
ClickHouse stores hard-link the fixture and are for this test alone.

```sh
set -eu
export CRYSTAL_PATH="$PWD/src:$(crystal env CRYSTAL_PATH)"
mkdir -p build/merges
crystal build --release benchmarks/mergetree_merge_large.cr -o build/merges/large
crystal build --release benchmarks/mergetree_merge_oracle.cr -o build/merges/oracle
n=4590000
minimum=150000000000
budget() {
  bash scripts/check_wide_merge_budget.sh taskset -c "$cpus" "$@"
  sync -f "$scratch"
}
for phase in prepare merge verify
do
  budget build/merges/large "$scratch/table" "$phase" "$n" "$minimum"
done
for mode in large native
do
  budget python3 -B scripts/check_wide_merge_clickhouse.py "$mode" "$ch" \
    "$scratch/table" "$scratch/check-$mode" "$n" --oracle build/merges/oracle
done
```

The measured run kept the four original input inodes in a separate
fixture after the SDK and ClickHouse readbacks agreed. Only the verified
synthetic SDK output and disposable store were removed before the native
merge. That allowed the native run to fit on the expanded 465 GiB volume.
Recheck physical sizes, cgroup enforcement,
ordered readbacks and overlap on changes to the input distribution,
reader lifetime, codecs, verification policy, build, machine or storage.

### Reusing an admitted catalog generation

A table handle may reuse ordinary UInt64 and sized String part admissions
across path inventories, canonical scans and ordinary pair inserts.
Every lookup must first validate the table layout, manifest, marker set
and physical namespace under the existing locks. The active generation
is identified by the part name, directory identity, complete file roster,
regular-file identities, sizes, modification times and exact bytes of
metadata, indexes and marks. Equal timestamps alone cannot authorize a
hit. Each scan still opens live data streams and applies the same bounds
and checksum policy.

Up to eight ordinary admissions per handle retain at most 256 KiB of
raw metadata each, plus the parsed reader objects. Process memory also
includes scan-local buffers. Opening the handle fills this cache.
Publication requires a matching snapshot before and after ordinary
admission. The cache mutex protects just the reader-set reference.

Only completed inventories can publish an immutable reader set. A miss,
replacement or oversized snapshot must take the ordinary validation
path. A failed inventory publishes no partial admissions. No data
mapping, decoded frame, cursor, mutable output or catalog lock may
survive as part of the cached generation.

An ordinary insert under the writer lock rechecks earlier admissions
inside the shared catalog lock. On a fresh handle, the first four inserts
fully admit zero, one, one and one prior parts respectively when all fit
the cache. Staging never seeds the cache. The next inventory must admit
each newly published part. Orphans still reserve their block numbers.
JSON inserts, merge input admission, large stream validation and
reclamation retain their existing paths. Multi-part scans must preserve
aggregate checks. This is a local optimization under the existing
immutable-file and cooperating-process contract. It adds no marker,
disk format or persistent cache.

Retain active readers before filling empty slots. Directory iteration
order can no longer displace a valid admission with an overflow part.
Each overflow part still requires full validation on every inventory.
For ordinary inserts with at least two retained parts and one uncached
part, one helper can recheck retained readers while the caller validates
uncached parts. On Linux the helper stays off with fewer than two
available CPUs and waits for eight retained readers with exactly two.
A busy helper or unsupported runtime selects the serial path. Both paths
check the same live files. Only the caller can admit
a miss or replace the reader set. See the
[repeat checks](sdd/09-mergetree-performance.md#rechecking-active-wide-parts)
for failure handling and measurements.

During typed table admission the dispatcher parses the exact selected
declaration once before choosing an owner. Only plain String and the ten
fixed-width numeric types handled by the ordinary reader can skip the
specialized type probes. The probe still checks file kind, metadata size,
grammar, duplicate names and ambiguous dotted JSON paths. The physical
reader still opens and validates the selected streams. No dispatch hint
survives the admission. Recursive QBit products require the literal
`QBit(` in their canonical declaration. Its presence alone admits nothing.

### Staged String verification

The scalar writer reuses an owned key buffer, passing only the populated
prefix to the codec and raw hasher. The file write and both hash updates
finish before that buffer can be reused. The T64 trial writes its nested
header and matrices into one allocation. Bare T64 uses the same matrices.

For short LZ4 words the 4 MiB block limit leaves ten high bits free in a
32-bit position. The encoder uses those bits to reject unequal hash tags.
Each live entry replaces the same bucket as before, even on a miss. Only
the empty sentinel is special. A matching tag still requires the distance
test and comparison of all five bytes before extending the match.

Before exclusive publication the UInt64 and split String writer reopens
the staged files and decodes paired marks. It checks both row counts,
then compares the entire native UInt64 slice with the corresponding input
slice. The reader handles alignment and little-endian decoding. A pending
frame can be reused only if its full encoded snapshot matches the live
bytes. The validator walks the packed mark's exclusive byte ends and the
original input slice together. Each end must be within the payload and
the difference from its predecessor must equal that row's byte length.
Each nonempty span is compared byte for byte without constructing a view.
The last end must consume the whole payload. Empty strings, embedded
zero bytes and non-UTF-8 payloads all retain their exact boundaries. The
final short mark, stream bounds, mark row counts, checksum policy and
primary index are checked before publication.
Single-stream and nullable strings retain their existing readback paths.
No view enters the generation cache.

### Owning decoded output in the paired scan

For the exact UInt64 and split String scan the ownership test is a full
frame, an exact selected extent and no outstanding lookahead for those
bytes. A mutable key window must never refer to the next mark, an mmap
or a reusable decoder buffer. Keep the existing frame, mark, checksum,
length and live-file checks before publishing a batch. Measure copied
and adopted bytes separately on complete frames. Attack the boundary
with shared frames, escaped and mutated windows and late corruption.
A lower allocation count alone does not demonstrate copy elimination.

### Packed binary equality and the full read clock

Use `left.string_view_for("v").bytes_equal?(right.string_view_for("v"))`
for ordered, binary equality of two typed batch windows. The result is one
Boolean for the whole window. It is independent of the marks' starting
positions. Retaining a view keeps its decoded storage alive. No writable
slice or materialized String is exposed by this comparison.

Row count and total extent must agree. For each pair of exclusive ends
`a[i]` and `b[i]`, equality of relative positions is equivalent to
`a[i] - b[i] == start_a - start_b`. All ends and starts are validated
nonnegative Int32 values, so each difference fits. LLVM can vectorize
the reduction of the XOR differences. The loop uses only the validated
slices, with no required padding. A single comparison of the two exact
ReadOnlyString spans then checks the bytes. This distinguishes empty
rows and shifted boundaries even when the concatenated bytes agree.
The scalar semantics apply on every target.

The [differential specs](../spec/wide_string_batch_spec.cr) cover binary
values, shifted origins, malformed windows and retained views. The
[guard-page specs](../spec/wide_string_batch_guard_spec.cr) put both ends
arrays and both payloads immediately before inaccessible pages on macOS
and Linux. Run both specs in release mode after compiler or target changes
and inspect the emitted `same_ends?` loop before making a SIMD claim.

The full read clock includes obtaining and retaining both output columns.
Stop it before the first reference comparison. Independently check each
ordered UInt64 and every String against the original fixture after the
clock on both engines. Reject the observation on any error. Report packed
comparison as a separate experiment, with the same input and independent
row check. Measurements that include the oracle use a different boundary.

### Split String length decoding

After decompression, the split String reader has an exact byte slice of
little-endian UInt64 lengths. On little-endian x86-64 and AArch64,
`PackedStringMark` builds exclusive byte ends in groups of eight. SSE2
and NEON each load 64 bytes and write 32 bytes per group. The loads may
be unaligned. No padding or speculative payload access is required.

Two four-lane prefix sums share a carry from the preceding group. Their
Int32 ends stay private until a reduction over the **original UInt64
words** proves that every vectorized length is below 32,768. At most
65,536 rows qualify, so even the largest admitted sum is 2,147,418,112
and every prefix fits in Int32. The last vector end then bounds all
earlier ends. Both the 256 MiB data limit and the 64 MiB String range
limit still apply. If the reduction or a limit check fails, discard the
scratch values and replay the original scalar checks from row zero.
This preserves the first error and also admits valid larger strings.

The scalar loop handles any remaining rows and all other targets.
The aggregate caller budget applies to the entire mark before fetching
the payload, including rows outside a requested window. The supplied
payload must still match the exact sum. The file format, checksum mode,
ownership and lifetime of returned views do not change.

The [measurements](../benchmarks/WIDE_MERGE_DATASETS.md#simd-string-lengths-and-offsets)
separate building offsets in memory from reading the complete merged part.

### Extending matches in WidePart LZ4 frames

After checking distance and the five- or eight-byte prefix, the writer
compares up to four more eight-byte words before trying a 256-byte
slice. A nonzero little-endian XOR gives the first mismatch in bytes
from its trailing zero count. The long path skips only fully equal
slices. At the first unequal slice it resumes at the same offset with
word comparisons, followed by the byte tail.

The latest possible end is five bytes before the input ends. Each load
must fit in the remaining range at the current position. The reference
precedes that position, so its range also fits, including overlapping
matches. Both sides read immutable input. The tag, distance, prefix and
word bounds checks still apply. The change preserves sequence boundaries,
frame checksums and the staged readback and publication requirements.
See the [write profiles](../benchmarks/WIDE_MERGE_DATASETS.md#widepart-write-profiles-and-lz4-match-extension)
for the workloads and their limits.
