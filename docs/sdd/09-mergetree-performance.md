# S9 – MergeTree performance and benchmark suite

**Scope.** Compare offline reads of the same Wide and Compact parts in
CrystalClick and ClickHouse. The [type matrix](../mergetree-types.md) records
the observed ratios and links to the raw runs. The [nested column
study](../mergetree-benchmark.md) remains a separate workload with its own
reader lifetime, shapes and allocation experiments.

## What the comparison decides

The unit is a selected physical column, one reader, one complete ordered
scan and one buffered RowBinary result. Use the combined scan time for
ranking. Read and write splits, Crystal allocations, GC activity and reader
setup help locate costs. A candidate optimization must preserve types,
nulls, order, aggregate state bytes, checksums and the lifetime of every
exposed slice. Timing a cheaper operation cannot qualify a replacement.

The [registry](../../scripts/mergetree_types_cases.py) supplies a deterministic
witness for each supported storage family and named aggregate identity,
including recursive compositions. The set is finite. A type declaration
does not exhaust its parameter space, serializers, nested placements,
codecs or server releases. A new storage family needs a witness and a test
or an explicit admission gap before extending the coverage claim.

## Evidence required for a result

1. Generate an isolated part per witness and layout. Check the table, exact
   row and mark counts, two-column schema and the server's ordered RowBinary.
   Pin data generation independently of the server implementation under test.
2. Build the Crystal probe in release mode and the C++ harness against each
   pinned ClickHouse tree. Validate architecture and the server's embedded
   source identity. Run the two implementations on the same host and bytes.
3. Run fresh processes in alternating order. Open a new selected reader
   per scan. Keep initialization and oracle checks separate. Verify every
   repetition, including warmups. Reject damaged data and a one-byte change
   to the oracle. Preserve every measured interval.
4. Publish a comparison only for matched inputs. The [report
   validator](../../scripts/report_mergetree_types.py) requires four complete
   campaigns with the same witnesses, part and oracle digests, measured
   source fingerprint and loop shape. It checks the table arithmetic.
   Executing the probes establishes reader behavior.

A separate Wide numeric control repeats ten primitive types per campaign
using the checked typed range API. It requires the same native binary,
part bytes, oracle, machine and sampling rules. It cannot replace a slower
primary observation. The raw archive records its additional source digest,
and the CSV identifies its rows as `wide_numeric`.

A failure keeps its key and layout in the run log. Unknown reader errors,
missing cells, an altered declaration, a different source pin, an unexpected
success on a negative control or an incomplete process pair fail the run.
Partial runs may diagnose a failure but cannot replace a published matrix.

## Interpretation and follow-up

Treat 27.1 as the tested development snapshot. Compare architectures and
allocators separately. The matrix uses one LZ4 geometry and warm caches.
It cannot establish SQL, network, disk-bound, parallel or cold-start latency.
An efficient Compact columnar path does not predict generic materialization
costs on Wide. Benchmark-only adapters compose existing SDK primitives and
do not expand the public high-level API.

Re-run all affected campaigns when changing the benchmark, physical parts,
SDK, compiler, allocator, host, source pin or interval boundaries. For an
optimization, keep the old run as a control and alternate old/new builds
on the same parts. Vary mark scheduling, output type, block size or codec
one at a time before attributing a difference to the server or client.

## Wide numeric reads and RowBinary attribution

Keep the generic BinaryValue result and the typed range result separate.
Compare each against its own pre-change release binary. A faster typed
range cannot justify a generic decoder change. A borrowed frame must never
escape into an owned result. Check altered checksums, a wrong wire byte,
nonzero ranges, bit patterns, budgets and mutation after return.

Repeat the original four 2,048-row marks and separately try one 65,536-row
mark. For each shape rotate old and new processes, check the same ordered
bytes on every scan and retain p50, p95, allocation and GC observations.
Disclose regressions as well as wins. Changes in both total rows and mark
geometry make the second workload a transfer check.

The matrix per-value loop is a control. Time each pinned server's actual
RowBinary formatter on the same materialized columns and compare a
single-column numeric bulk copy in all six writer orders. A real server
must also read copies of the same parts and return the ordered bytes.
Null controls and loopback timings include other query work. They cannot
establish formatter cost or the benefit of a hypothetical server change.

## Scoped reuse of a checked Wide numeric reader

Admit one immutable offline directory, one direct primitive numeric
column, one owning fiber and one block on Unix. Validate schema, roster
and marks once, bind a read-only mapping to the resolved file, then
recheck admission before yielding. Never cache by path or upgrade a
previously unchecked reader. Verify frames on every read.

Reject observed changes to the directory, admission files, marks or data
before writing the destination. Invalidate the handle on source failure
and before cleanup on any exit. Independent arrays remain valid. Discard
the caller's buffer contents after errors. The guard cannot synchronize
writers, make concurrent truncation safe or verify whole-part checksums.

Exercise same-shaped replacement, restored mtime, competing names, corrupt
frames, invalid ranges, foreign fibers and escaped handles in
`spec/wide_reusable_numeric_spec.cr`. Compare fresh open plus read with
guarded reuse on identical caller-owned storage. Charge retained setup
separately. Keep this direct API experiment separate from the combined
RowBinary scan ranking and check the complete server oracle each time.

For the [UInt64 crossover](../mergetree-wide-reuse.md#complete-batches),
time both APIs from entry through cleanup in the same warm process.
Retain and verify every output after timing. Report setup from a new
process separately, since it changes the estimated crossover.

## Repeated Wide reads against ClickHouse

For the [27.1 comparison](../mergetree-wide-warm.md), keep an attached
part and reuse unique, preallocated output. Require one initial MarkCache
miss and a hit without mark-file loads on every subsequent fresh reader.
Separate repeated seeks on the same reader. Record mark events, file reads
and decoded blocks for both. Compare the complete typed bytes after each
timed read and isolate the effect of running RowBinary writers between
scans. Keep preparation separate and also sum it with read per observation.
Repeat on identical copies of each generator's parts on both native hosts.

For [repeated reads with both readers retained](../mergetree-wide-hot.md),
compare the prior SDK, the current SDK and the same 27.1 reader on each
host. Rotate all six launch orders. Reject reopened readers, extra mark
lookups or C++ file-descriptor reads after warmup. Keep the two generator
versions separate. Record admission and cumulative costs on a separate
probe, including the third read. Check decoded reuse against a valid
replacement frame and a corrupt checksum independently of the filesystem
guard. A cached entry must own both representations, remain within the
reader's byte and entry limits and never escape to the caller.

## One writer and independent Wide readers

Measure one to many readers of a single immutable published generation.
Each reader owns a native thread, a retained checked reader and a private
output. The ClickHouse threads share the attached part and MarkCache.
Keep a writer-free baseline and overlap a single real part writer with
reads of an earlier generation. Publish only into new paths. Reject any
changed input, incorrect ordered output, lost worker, missing overlap,
or failure to consume a completed publication. Never mutate a mapped part.

Use a common elapsed window for aggregate throughput, including the same
byte verification on both sides. Track the read call and tail separately.
Pair both implementations on identical parts and concurrency, alternate
order and compare against each implementation's own one-reader result.
Identify oversubscription and writer progress explicitly. This experiment
does not measure a parallel scan split across workers, SQL queries, merges
or an atomic switch of all readers to the latest version.

## Packing Wide numeric parts

The writer may replace literal-only payloads with standard LZ4 matches
inside a granule. Keep the existing frame and granule limits, checksums,
adaptive marks, staged readback and immutable publication. Reject a larger
encoding, out-of-range matches, malformed tails or changes to ordered
values. Keep the literal path for unsuitable input. Check both repetitive
and high-entropy data, several marks and a short final mark. The changes
do not extend the set of admitted types or require a native codec.

Measure full part writes from prebuilt columns, separate from paced
publication. Compare the previous SDK, current SDK and native ClickHouse
27.1 on the same keys and values. Account for differences in validation
and finalization. Read each layout with both retained readers under
the same publishing load. Keep throughput, tail latency and actual
stream sizes separate. A smaller file alone cannot qualify a speedup.

## Bounded multi-part merge

The target is a stable k-way merge of adjacent immutable Wide parts with a
UInt64 key and a binary String value. Stream both columns and the output
through bounded granules. Retain input block order at equal keys. Keep the
existing general reader limits and the JSON contract. Refuse unsupported
shapes, bad order, broken frames or marks, stale source names and conflicts
before visibility. A failed merge must leave all original parts readable.
Readers must observe one complete generation. Explicit reclamation must
never unlink a live source during an embedded scan or an in-flight merge.

Compare the previous two-part embedded merge, the streaming path and an
actual ClickHouse 27.1 merge of the same rows. Separate preparation, timed
merge through publication, verification and reclamation. Test disjoint,
partially overlapping and interleaved ranges. Validate order, duplicate
stability and binary payloads. Require timestamps showing real reader
overlap, with idle-reader controls. Record logical and physical byte counts,
peak memory and host limits separately. The capacity gate requires at least
150,000,000,000 bytes of actual compressed input data streams, excluding
marks, indexes and metadata. Enforce `memory.max=8000000000` with
`memory.swap.max=0`, record cgroup events and RSS, reopen and compare every
key and payload. Small timings or extrapolations cannot qualify it.
See the [merge guide](../mergetree-wide-merge.md) for the measured scope.

## Four inserts into an ordinary embedded table

The target is a sorted UInt64 and split String pair. Allow an insert to
reuse the same bounded, completed ordinary admission as a canonical scan.
Resolve the live layout, marker intervals, physical population, orphan
allocation and limits under the existing locks every time. Recheck the
directory, complete roster, file identities, sizes, timestamps and exact
non-data bytes. A miss must validate the part normally. A failed inventory
must not publish partial admissions. Never infer a catalog admission from
the writer's staged verification alone. Keep JSON, large streams, merge
inputs and reclamation on their existing paths.

During staged readback, compare every key and String byte against the
input before publication. A read-only view may replace an allocated
String only within the decoded mark's lifetime. Reject shifted boundaries,
embedded-zero mismatches and malformed metadata. Preserve the final
mark, index and checksum checks and the exclusive publication sequence.

Count ordinary admissions across four inserts and compare against the
unmodified writer. Test changes with restored timestamps, replacements,
marker damage, reader-to-writer reuse, cold and oversized parts, failed
admissions and a second writer. Measure all four inserts on fresh tables
with the same frozen projections and a native ClickHouse 27.1 control.
Require identical SDK part trees and ordered readback outside the clock.

### Physical streams and paired staged readback

For the scalar UInt64/String writer, keep an owned snapshot per key mark
until encoding, file I/O and both hashes have consumed it. Bound scratch by
the largest mark and never include stale tail bytes. Preserve the exact
frame, mark and checksum bytes. Keep the raw and encoded inputs disjoint.
Use a short hash tag only to reject misses. Exercise colliding five-byte
words at the upper block limit. A matching bucket and tag must still pass
the exact distance and byte checks before a match can be emitted.

Reopen the staged data. Compare every decoded key, String boundary and
payload byte with the caller's input, including the short last mark. Reuse
the existing checked paired scan without retaining a borrowed view beyond
its callback. Fail before exclusive publication on damage to any lane or
a valid replacement frame with different values. Keep nullable and legacy
readers, type checks, row limits, mark schedules and primary index checks.

Compare against 0e62d03 and native ClickHouse 27.1 on the four frozen
projections. Require matching complete SDK trees, exact ordered readback
and a paired, balanced insertion timer on all three hosts.

### Matching repeated bytes in the Wide writer

Profile four inserts into a fresh table at f5cffaa and in native
ClickHouse 27.1. Use separate uninstrumented binaries for speed claims.
Account for nested frame checksums, codec calls and finalizer work only
inside their enclosing timers. Check the effect of profiling against the
ordinary writer on every target.

Investigate short matches before paying for a long slice comparison.
Both verified prefix widths (five and eight bytes) must extend to the
same first mismatch as a scalar scan, even with overlap, unaligned input
and a mismatch in the last word. Reserve the final five literals. Keep
the check for long periodic matches, checked indexing and all existing
admission, readback and publication checks. Reject changes to encoded
bytes, complete part trees or ordered readback. Revert the local matcher
if the gain disappears in paired end-to-end measurements.

### Catalog admission and staged value comparison on insert

Use `f156ac5` as the control. Preserve the admission of each new live
part, exact metadata comparisons on reuse, all namespace and file type
checks and rollback of partial admissions. A shortcut for a simple type
must not admit an unsupported declaration or hide malformed metadata.
Read the staged files independently. Verify every key, byte boundary
and payload against the original input, including empty strings, NULs,
invalid UTF-8 and a short final mark. Equal concatenated payloads with
different row boundaries must fail before publication.

Keep the controls and checks inside each writer's existing clock. Accept
a faster path only with matched physical output, ordered readback and
native paired timings on the four frozen projections. If the change
weakens admission or revalidation, retain the previous path.

### Decompression during staged readback

Use `dcfaf32` as the control. Time actual frame decoding separately for
keys, lengths and payloads. Account for lookahead reuse separately from
decoding. Compare insert time with uninstrumented writers on the same
four inputs. A faster decoder alone does not establish faster inserts.

Preserve independent decoding of the staged streams, all byte and row
checks, frame and workspace limits, exact lookahead comparison and
pre-publication cleanup. Require identical bytes for valid input and the
same rejection of malformed frames, padding, extrema and overlapping
storage. Reject any change that leaks a borrowed buffer into the next
mark. Check against an independent decoder and the official ClickHouse
readback controls before retaining a measured improvement.

### String payload LZ4 encoding

Compare with `f241c86`. Retain the exact frame bytes, match choices,
checksum, workspace and frame limits. A tag hit alone is insufficient.
Verify the full prefix within the 65,535-byte history window. A miss must
leave the same table updates as ordered scalar probes, including repeated
buckets and the final legal probe. Do not widen the readable input or
writable output. Reject a shortcut on any alias, boundary, round-trip
or physical output discrepancy.

Measure String frame construction separately from nested checksums and
staged decoding. Use the frozen four-projection suite and native ClickHouse
27.1 with two balanced uninstrumented series on each host. A replay win
alone cannot establish faster insertion.

### Ordered LZ4 search and match extension

Compare with `a225137`. Hashes may be calculated ahead of time, but a
later probe must observe the preceding update and must never replace
an entry after an earlier hit. Retain full prefix, history, overlap
and backward-extension checks. Compare only readable bytes, stop at
the first difference and leave at least five final literals. Exercise
misaligned sources with the last readable byte against a guard page.
Reject any frame difference, including changes to the last match or its
offset. In particular, a zero tag at position zero must not turn the
empty slot into distance one. Widen both packed words before unsigned
subtraction. Recheck the distance proof if the 22-bit position field,
the block cap or the order of table updates changes. Measure search
and extension separately on replay, then check the selected change in
both full insert series on each host.

### Concurrent Wide UInt64/String insert

Keep the ordered encoder in `dbcd143` as the byte oracle. Only split
independent physical streams after input, name and size admission. Use
at most one additional active compressor per process. A busy slot,
small input or a runtime without isolated contexts must still use the
serial writer. Each lane owns its workspaces, hashers, marks and files.
Keep both inputs borrowed until the synchronous call returns. Wait for
both lanes even on failure, before cleanup, checksums, staged readback
or exclusive publication. Never retry a partially written stage.

Require an overlap witness inside the two encoders, byte identity under
forced contention, and failed key and String writes with no publication,
no stranded slot and a successful retry. Check exact part trees on all
four frozen projections, then compare two balanced full-insert series
against the baseline and native ClickHouse 27.1 on each host. Charge
startup and synchronization to the writer. Report elapsed time with
the extra CPU made explicit.

Keep the isolated worker alive across writes. A new execution context
per part leaked event descriptors on macOS. Check the descriptor count
after warmup, worker reuse, and both single and simultaneous lane errors.
Keep the non-yielding worker drain, but do not rely on a writer never
yielding anywhere else. A waiting sibling can block the only scheduler
that can finish publication. Acquire both the table and manifest locks
with Crystal's shared or exclusive file methods. Preserve their modes,
order, scope and error handling. Under Crystal 1.22.3 the default
scheduler can hand a contended call to a blocking syscall thread.
The compatibility modes may poll at 100 ms intervals. No fairness or
maximum wait is promised.

Exercise both locks in a child with a deadline and force a yield after
queuing a second insertion on the same default scheduler thread. Check
both commits and the entire row count. Test an independent process
trying to insert during a tight burst. A fiber-friendly polling loop can
still miss the short gaps between consecutive lock holders.

Keep large literal-only payloads off the worker to bound its scratch space.
Use the largest raw String mark during admission, with a 4 MiB ceiling
matching the LZ4 search limit. A large total across ordinary marks is
still eligible. Test both sides of this distinction and replay the
large-insert and streaming-merge cases in one process under 320 MiB.

Check idle-worker retention in fresh debug and release processes. Use
a serial control, a parallel run and a deliberately rooted input.
Observe actual dispatch and weak references after collection. A dropped
Array object alone is insufficient if a pointer to its backing buffer
still keeps every sampled String alive. Keep this diagnostic separate
from the timed workload and the correctness tests.

## LZ4 backward match extension

Use the dense parallel writer at `23f8174` as the control. Keep the
probe order, match boundaries, five final literals, literal fallback,
scratch alias checks and emitted bytes. Keep reader and publication
checks outside the change.

Both `same5?` and `same8?` read the two match starts with `word_at`,
which checks each offset against `0..raw.size - 8`. The backward loop
only decrements these offsets. Before reading either preceding byte
it must establish `position > anchor >= 0` and `reference > 0`.
This holds for overlapping matches as well. Revisit both loads if a
new candidate path can bypass the prefix proof or move a start forward.

Require identical frames, checksums, part trees and ordered RowBinary.
Test unaligned inputs, both ends of a guarded block, exact sequence
lengths on both sides of an extension threshold and workspace reuse.
The guard at the beginning of history must detect a missing reference
check. Compare String encoding and complete inserts separately. The
[three-host runs](../../benchmarks/WIDE_MERGE_DATASETS.md#widepart-lz4-backward-match-extension)
support the Linux encoder change. They leave the existing sequence
writer in place and do not establish a full insert improvement.

## Overlap String encoding with ordinary insert admission

The four-insert pilot at `6d94d1e` found simultaneous opportunities in
catalog admission and caller wait for the String worker. Move only bounded
in-memory work into that interval. Keep the full inventory under the same
locks, before stage creation. No path may reach the worker until admission,
destination checks and exclusive stage creation have succeeded. A pending
writer may own one copy of the first encoded length frame because the next
encode reuses its workspace. Do not retain or copy the whole column.

The caller must cancel and drain every accepted job on admission failure.
Catalog errors win over speculative errors. A released job uses normal
key, String, metadata error order and joins before stage cleanup, checksums,
independent readback, rename or commit. A busy lease and serial builds run
the same inventory once. Never publish an inventory cache from the worker.
Require a rendezvous during full admission, absence of a stage at that
point, a failing catalog with worker faults, a working retry, exact file
trees and ordered readback. Check the wall clock separately from nested
lane durations, including time the worker may spend waiting for a path.

The encoder lease ends at drain, before checksums and readback.
Verification can subsequently claim a separate lease.
If busy at the early decision point, the insert stays serial even if
the slot becomes free during inventory. A rejected admission can waste
bounded CPU work and one deferred length frame. The worker can open the
payload file before the length file after handoff. Both close before
readback. The [native runs](../../benchmarks/WIDE_MERGE_DATASETS.md#overlapping-widepart-string-encoding-and-catalog-checks)
measure both the shorter wait and the additional inventory time.

### Bounded catalog metadata reads during parallel inserts

Keep the locked inventory, marker resolution, exact pre-admission image,
full validator, post-admission recheck and live reads on cache hits.
On Linux and macOS, open each metadata leaf without following symlinks
and compare its descriptor to the earlier path observation. Require a
regular file, the same identity, byte length and modification time.
Read into a private byte slice with one extra byte for EOF detection.
Retry interrupted reads, allow short progress and reject missing or
trailing data. Retain the existing aggregate 256 KiB metadata budget
per part and the eight-part cache limit. A failed snapshot prevents
reuse or admission into the cache. It never authorizes a part.

The isolated String worker owns its scratch until the job completes.
Grow payload and frame storage independently from 64 KiB, up to 256 KiB
of payload and its worst-case frame. Larger requests remain temporary.
With lengths and LZ4 positions the retained capacity is about 0.63 MiB
per process, excluding allocator overhead and the worker itself. It is
not a bound on transient memory or RSS. Clear every borrowed prefix
before replacing retained backing or handing back the job, even after
failure. Reject frame aliasing before growth. Keep the first pending
length frame independently owned and leave staged readback in place.

Compare separate release and instrumented builds. Count GC intersections
and process faults during inventory and whole inserts. On Linux also
measure worker and caller faults in their own windows. Neither concurrent
intervals nor process and thread counts are additive. Include the cost
of startup and growth. Check the
[matched runs](../../benchmarks/WIDE_MERGE_DATASETS.md#catalog-validation-during-parallel-compression)
for changes to total insert time, including any increase at drain.
Rollback can restore the former metadata reader and per-job allocations
independently of the lock fix. No persisted bytes or format change.

### Rechecking active Wide parts

Keep the resident set stable across directory enumeration changes. Resolve
active markers and physical paths under the existing locks before splitting
the list. Give active, previously admitted readers the first eight slots.
No stored result authorizes a hit on its own. Read the complete live roster
and compare exact metadata bytes even if the size and timestamp match.
A miss goes through ordinary admission, including the snapshots on both
sides of validation. Fully validate every uncached part beyond the cap.
Keep the existing 256 KiB metadata limit per reader.

For an ordinary insert with at least two retained readers and some fresh
work, try to claim a single process-wide slot without queuing. A one-shot
isolated context reads the old immutable set, checks the retained parts
and returns a bit per part in the same order. Hold its start gate until
the runtime registers the context. The caller reserves the retained slots,
validates fresh and overflow parts, then drains the helper even on failure.
Only the caller handles misses and assembles the next set. Publish it only
after the remaining namespace and limit checks succeed. A helper exception
aborts admission. An unavailable slot, runtime without isolated contexts
or failed context startup uses the serial checks. No change to the writer
lock, marker protocol, staged comparisons, merge sources or reclamation.

On Linux, check the effective CPU count at dispatch. Stay serial below
two CPUs. With two CPUs, wait for eight retained readers since the String
encoder may already use the other CPU. With more CPUs, or on macOS, the
two-reader threshold applies. This is a scheduling heuristic. Neither
CPU affinity nor reader count guarantees idle cores or a faster insert.

Test the full-admission multiset at 16 inserts. With small stable parts
all 120 prior-part visits remain, including 36 full validations and 84
exact live rechecks. Corrupt the first and last retained entries and an
overflow entry at equal size and restored timestamp. Check failed helper
and caller work, a second table contending for the slot, unmodified cache
and namespace on failure, and successful retries. Rerun the
[fixed-input comparison](../../benchmarks/WIDE_MERGE_DATASETS.md#rechecking-active-wide-parts)
after changes to reader eligibility, metadata reads, locks, runtime or
worker scheduling. To roll back, restore the serial admission loop and
its former selection order. No on-disk migration is involved.

### Worker waits on Apple silicon

Crystal 1.22.3 on macOS ARM64 with Homebrew libgc 8.2.12 lost live
references during a thread condition wait. This affected the destination
and checksum records even before parallel verification shipped. Use the
same atomic pthread wait without entering GC.syscall on this target.
Keep all three waits in their predicate loops under the original mutex.
Collection remains enabled. Other targets use the runtime condition.
No inference about Intel macOS or other libgc builds follows from this
workaround.

Run `crystal spec --release spec/wide_worker_wait_spec.cr` on Apple
silicon. In a control with the standard wait, two of sixteen live
references disappeared during a forced collection. Register allocation
matters. A debug-only pass is insufficient. Recheck the release control,
two-writer publication, error cleanup and retention after compiler,
collector or worker changes. Remove the special case only when the
standard wait passes the previously failing controls on affected builds.

### Parallel verification of staged WidePart streams

For sorted UInt64 and String pairs, finish the encoder, write checksums
and verify all listed lengths before splitting the physical readback.
Compute the complete mark grid from the validated input row count and
mark size. The isolated worker reopens the keys and compares decoded
slices with the original input. The caller independently reopens the
sized String column, checks lengths and compares every byte. Each lane
must agree with the input grid and cover every row. Neither lane can
supply the other's reference boundaries. Keep the independent primary
index check and exclusive publication after both lanes succeed.

Reuse the existing isolated worker via a new nonblocking lease. Preserve
the encoder's size limits and the embedded path's admission decision.
Prefer serial verification if another pair writer is already active.
This is a scheduling hint. A later arrival can still encounter a busy
slot. The serial reader also handles unavailable workers, small jobs and
serial builds. Once a job is accepted, drain it even on caller failure.
Propagate key failure first on dual failure. Never retry a failed check
through the serial reader. Release the lease before returning or raising.
Fault tests must include valid, equal-sized replacements, late marks,
two simultaneous faults, cleanup on failure and a successful retry.

On Apple silicon both encoder and verifier waits use the
[worker condition](#worker-waits-on-apple-silicon). The GC fault also
occurred without parallel verification. Keep the wait correction when
reverting the scheduling change.

The [matched runs](../../benchmarks/WIDE_MERGE_DATASETS.md#parallel-verification-of-staged-widepart-streams)
separate elapsed time from overlapping lane durations, CPU cost and
single-core or competing-writer behavior. Disabling parallel admission
returns to the paired reader without changing the persisted format.
Repeat the fault tests, GC stress and paired comparison after changes
to scheduling, GC, admission, stream formats or validation.

### Oversized WidePart String buffers

A leased String worker retains at most 256 KiB of raw payload and the
corresponding literal frame capacity, plus the existing sizes and
position tables. A larger request uses a separate zero-initialized
`Bytes.new` allocation. Keep only its entire original slice in the
owning buffer. Do not register finalizers, expose this storage in a
result, or use it for an asynchronous file write or hash update.

A borrow lasts until the next borrow from that buffer or the end of
the job. Growth must check the source for overlap before detaching
the frame. Detach the old slice before wiping it and passing its base
pointer to `GC.free`. A replacement can fail after the release. Neither
a retry nor the worker's `ensure` may retain or release a stale slice.
Finish the file write, physical hash and raw hash before the next mark
can replace either allocation. Keep the wipe observable under release
optimization because the decoder may receive the same memory during
staged verification. Decoder initialization and all validation, lease,
cancellation and publication rules remain unchanged.

The serial path, the 4 MiB per-mark worker cutoff and the persistent
format are unchanged. [Matched results](../../benchmarks/WIDE_MERGE_DATASETS.md#oversized-widepart-string-buffers)
cover elapsed time, collection pressure and resident memory. For rollback,
return ordinary oversized allocations to automatic collection. Recheck
the two-mark failure and serial byte comparison in
`spec/wide_parallel_compression_spec.cr` if ownership or the last
consumer changes.

### Compact String frame attempt

A leased String worker may try half the literal frame bound for a
512 KiB to 4 MiB mark when the workspace lacks full capacity. Require
the existing short-word match sample and another match in a 64 KiB
window starting halfway through the input. Clear the position table
after sampling. Neither sample proves a match in the output. Check
the source against all existing scratch before reuse or growth. Keep
the exact sequence bounds, wild-copy bounds and final literal checks
relative to the actual destination. No partial trial may reach a hash,
file write or decoder.

If a match sequence or the final literals exceed capacity, start the
same encoder once with the compact attempt disabled. This resets the
table and grows the workspace under the usual wipe and detach rules.
The abandoned frame can never be read again. Only the full-sized path
can fall back to literals. Release or allocation failures propagate
through the existing worker cleanup. Do not convert errors into retries.
Keep numeric streams, T64 planes, regular-record packing, the serial
encoder, staged readback and publication unchanged.

The midpoint sample reduces false positives but cannot rule out a
costly second scan. Test both kinds of overflow, overlap rejection,
cleanup after a failed growth and exact equality with the full encoder
in `spec/wide_parallel_compression_spec.cr`. To roll back, decline
compact frames in the worker. Re-run the [matched comparison](../../benchmarks/WIDE_MERGE_DATASETS.md#large-string-frames-on-epyc)
after changing the compiler, allocator, match loop, mark distribution,
workspace ownership, or catalog and worker scheduling.

### Single-write metadata files

The plain and checksummed text helpers in `WidePartWriter` already
own the entire serialized string. Pass its byte view to `File.write`.
In Crystal 1.22.3 this bypasses the temporary buffered output stream
for small files. Each call still opens, writes and closes the file.
Stream synchronization here means bypassing user-space buffering.
It adds no disk flush or new durability guarantee. Hash the same byte
view after the checked write succeeds. Do not append a terminator,
change the encoding, retain the slice or modify the caller's string.

The ordinary pair uses the two helpers for six files per part. Other
profiles sharing them get the same behavior. Checksums, multi-write
streams, cached reader admission, worker ownership, staged readback,
cleanup and exclusive publication retain their existing contracts.
A failure during the write can now surface before close. Propagate it
through the same cleanup and worker drain. Revert the two calls to
string arguments to roll back. Recheck the [M2 Max comparison](../../benchmarks/WIDE_MERGE_DATASETS.md#eight-georoc-parts-on-m2-max)
after changing the Crystal runtime, collector, writer, workload or host.

The committed metadata test guards byte compatibility and hashes.
Passing strings again would still satisfy that test. To check the
allocation change, observe the output buffer after each write as in
the separate `buffers.cr` probe in the measurement archive.

### Staged String decode storage

The parallel pair writer verifies the closed String stream against
the original input before publishing. Its internal
`WidePart#verify_staged_string_marks` compares synchronously. It
cannot yield a mark to its caller. Both this path and public iteration
use the same private scan, frame bounds, checksum and decoder. The
writer checks the mark vector and sized layout first. The scan still
compares the index, per-mark row count, every value and both totals.
The caller drains the workers before proceeding as before.

Only a single-mark comparison can create a `StagedStringBuffer`.
It records at most one fresh allocation in the data stream, the first
bounded LZ4 destination whose capacity including padding exceeds
256 KiB. The owner keeps the entire allocation base. A subrange,
mapping, decoder workspace, input string or caller buffer cannot be
registered. Length decoding and other codecs keep their own storage.
No user callback, retained view, cache or asynchronous consumer can
observe this temporary. After the scan returns, both mappings have
closed and the final totals must match. Only then clear ownership,
zero the whole capacity with volatile memset and call `GC.free` once.
No stale slice may be read after this point. An exception leaves
storage to the collector, including on decode, comparison or close
failure. The release deliberately stays outside cleanup handlers.

Public views and multi-mark scans with lookahead always use ordinary
GC ownership. Revisit this proof before adding callbacks, caching
decoded frames, pooling, storing pointers in exceptions or changing
the allocator. To roll back, pass no owner to the staged scan. No
file migration or recovery action is needed. Re-run the [lifetime
experiment](../../benchmarks/WIDE_MERGE_DATASETS.md#staged-string-buffer-lifetime)
and the retained-view and damaged-frame tests after any such change.

## Single-mark merge capacity

`merge_sorted` may reserve the output String lane once on a fresh
`MergeSink`. All input cursors have opened and decoded their first
marks. No cursor has advanced and no batch has borrowed a writable
tail. The staged comparison has a separate output type and never
takes this path.

Each cursor must have `mark_rows == rows`. Its decoded value slice
has exactly the byte length checked against that mark's String sizes.
The stable merge copies each row once without filtering, converting or
deduplicating it. Permutations, duplicate keys and empty strings preserve
the total. Reject a running byte count above 16 MiB. The prior total and
the next decoded mark are each at most 16 MiB. At most 16 sources of
65,536 rows give 1,048,576 rows, so both additions fit Int32 even on
the rejecting step. Reserve the complete lane only when the final counts
fit one mark. Larger row counts may qualify for the two-frame path below.
The ordinary allocator retains its 64 KiB minimum and needs no
allocation for an empty lane.

This is a capacity hint only. It grants no permission to consume a
row, skip an ordering check, trust metadata, release a buffer, or
publish a stage. Invalid input may cause a bounded allocation earlier
than before. The existing append limits, final cursor checks, complete
staged comparison, locked inventory recheck, publication and cleanup
still apply. No buffer escapes or crosses a merge.

Run `crystal spec spec/wide_merge_reservation_spec.cr` and the merge,
catalog, retained-view and failure-injection suites. Revisit the proof
if cursors gain spare capacity in their exposed slices, conversions
change output lengths, batches can outlive a call, or any bounds change.
Repeat the [paired study](../../benchmarks/WIDE_MERGE_DATASETS.md#single-mark-string-reservation-on-epyc)
including full process time and scan after a merge. Removing the
reservation call also disables tail pairing. Neither path changes the
part format.

## Ordered String frames at the end of a merge

Only the embedded merge sink has the complete decoded totals above.
With at most 16 MiB across all rows, byte capacity cannot force an
earlier mark boundary. After a full mark, a positive remainder of at
most one mark of rows therefore identifies the last pair. Subtract
previously emitted raw bytes and the current payload from the total.
Both payloads must be between 512 KiB and 4 MiB inclusive, and the
current backing buffer must be at most 4 MiB. Linux additionally needs
at least two CPUs in the caller's affinity mask. An unknown count
disables pairing. This check does not account for CPU quotas.

Keep the penultimate payload in its original buffer and allocate the
exact remainder for the final mark. Batches cannot span the swap.
Check the final row and byte totals before submitting a job. A missing
tail, either encoder failure or either write failure aborts the stage.
A busy or unavailable String worker accepts no job, so the caller can
emit both frames serially. Otherwise the worker gets a fresh LZ4
workspace and the caller encodes the last mark in the sink's workspace.
The caller always drains the earlier job before releasing the shared
lease, including on error. Never retry an accepted job. An earlier
frame error takes precedence over a later one.

Only the caller writes data and marks, advances offsets, and updates
the compressed and raw stream hashes in row order. Each encoder uses
the existing frame checksum. An empty mark still points to the current
end and emits no frame. Staged readback, source validation, exclusive
publication and failure cleanup apply to both paths.

A merge may hold an extra raw buffer and an extra encoded frame plus
the match table. The shared slot limits active worker jobs, not the
number of callers holding buffers. Inserts and merges can divert one
another to the serial path. Conservative collection can delay reclamation.
Recheck on changes to borrowing, row filtering, granule limits, scratch
ownership, scheduling, GC or error propagation. Run
`crystal spec spec/wide_merge_string_pair_spec.cr` normally, with
`-Dwithout_mt` and on Linux with one allowed CPU. Repeat the
[three-host study](../../benchmarks/WIDE_MERGE_DATASETS.md#ordered-string-frames-in-wide-merges)
before carrying timings across compiler, binary, data or host changes.
Omitting the assignment to `@merge_totals` restores serial frame emission.

### Merge worker frame capacity and the next scan

A merge and the first subsequent scan can run on the same GC heap.
Keep collection policy, scan ownership and reader validation independent
of the encoder. On Linux, the earlier frame of an already admitted
String pair can try the [compact encoder](#compact-string-frame-attempt)
in its own fresh workspace. Require at least 512 KiB of already emitted
raw String values and at most half that many framed bytes, including
headers. The pending pair contributes to neither count. A two-mark
output therefore uses full capacity. Other targets retain the full bound.

Sum the physical lengths of the required String value streams from
the layouts already in hand. Decline the smaller buffer when this sum
exceeds the emitted value bytes plus half the remaining decoded value
bytes. Compute the remainder only after checking the exact totals. Row
interleaving can inflate the prefix beyond the entire source sum, so
never subtract the emitted size from that sum. In that case this
test cannot veto the smaller buffer. The prefix and match samples
still apply. The estimate reads no additional files.

The [first-scan study](../../benchmarks/WIDE_MERGE_DATASETS.md#first-read-after-a-wide-merge)
includes the macOS counterexample and two distributions where a
poorly compressed middle mark still caused a retry (42/52/25 and
42/49/42 percent random bytes in successive marks). On Graviton
the retries raised median merge time by 1.54 and 1.39 ms respectively.

The hint travels with the worker's owned job. It grants no permission
to skip the normal match samples, overlap guards, available-space
checks or validation. The sink holds the raw mark through drain. Only
the completed frame crosses back to the caller, which still hashes and
writes in order. A capacity miss can require one extra pass and a
temporarily live half-sized allocation in addition to the full bound.
Do not translate IO, validation or allocation failures into a retry.
A change in the data distribution between marks can make the hint
expensive. Never use a source checksum or a compression estimate to
size an unchecked destination.

To roll back the capacity change, pass `compact: false` when dispatching
the pair. Exercise `spec/wide_merge_string_pair_spec.cr` with the normal
and serial builds, including Linux with one allowed CPU. Recheck first
and later scans, merge plus scan and process CPU on changes to mark
sizes, GC, scheduling, compiler, linking or worker ownership.
