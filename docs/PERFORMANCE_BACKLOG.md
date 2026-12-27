# Performance Backlog

The [parallel scan comparison](PARALLEL_TYPED_SCAN_FRONTIER.md) covers a
separate LZ4 workload on current Wide and Compact readers.

## Priorities from the S9 type matrix

The [matched runs](mergetree-types.md) use 8,192 rows, four positive marks,
LZ4 and buffered RowBinary. The figures below are Linux x86-64 medians
against the 27.1 testing build. They describe the selected paths.

1. **Wide primitive numbers.** On `UInt64` the generic path took 1,207 µs
   versus 107 µs through the checked numeric range API and 62 µs in the
   corresponding C++ control. The [paired follow-up](mergetree-wide-rowbinary.md)
   measures both optimized paths, allocations and p95. The [direct
   destination study](mergetree-wide-direct.md) separates typed output
   ownership from scan cost and tracks GC over a full iteration. Next,
   isolate the cost of the remaining generic scalar objects and output conversions.
   Keep the typed API explicit and preserve detached public bytes.
2. **Compact tail latency.** The ten primitive numeric columns all won
   at the combined median. Only two won at both p50 and p95. Separate
   scans with and without GC and repeat across more fresh processes.
   A faster median can coexist with a greater tail cost.
3. **Aggregate states and recursive values.** For Compact
   `AggregateFunction(min, Int32)`, CrystalClick took 10.63 ms versus
   0.10 ms for ClickHouse. Crystal allocated about 2,401 bytes per row
   and spent a median 5.97 ms in the writer. For `Ring`, the Crystal read
   alone took 17.29 ms. Test direct state serialization separately from
   recursive columnar decoding. Check the state bytes and empty arrays.
4. **Server controls.** The [formatter comparison](mergetree-wide-rowbinary.md)
   isolates bulk output for one numeric column. Vary marks per `readRows`
   call at constant total rows, then compare stock and modified formatters
   in matching server builds before predicting a query-level speedup.
   The [ClickHouse Server notes](CLICKHOUSE_SERVER_PERFORMANCE.md) include
   the source locations, measurements, byte oracle and patch criteria.

## Compact event scan work

The `ea27ceb` Compact MRK4 reader selects `id, events` with
`events Array(Tuple(a UInt64, b String))` and 8,192 rows. With 32 positive
marks the serial Crystal scan and buffered RowBinary took 3.513 / 3.898 ms
p50/p95. The direct flat reader took 2.933 / 3.167 ms. ClickHouse 26.12.1.1441
took 1.291 / 1.592 ms with one reader and 0.999 / 1.289 ms with four, including
its SQL pipeline. The earlier four-mark fixture demonstrated a 15.2%
allocation reduction from coalesced windows. The newer [dense replay and
guards](COMPACT_JSON_SCAN_BENCHMARK.md#dense-compact-mrk4-event-replay-on-clickhouse-261211441)
uses distinct native part bytes and includes a fresh four-mark control.

The serial route now [shares a read-only mapping](COMPACT_JSON_SCAN_BENCHMARK.md#reusing-the-mapping-after-opening-the-current-descriptor)
after each real descriptor open. In the paired 32-mark comparison, p50/p95
went from 3.660 / 4.032 ms to 2.658 / 2.925 ms. Native one-reader buffered
SQL took 1.346 / 1.545 ms. The key still builds a fresh frame index and the
event lane still checks all live frame headers for each selected mark.

The [exact-match key index trial](COMPACT_JSON_SCAN_BENCHMARK.md#exact-match-frame-index-reuse-trial-for-the-event-key)
saved 6.2% of Boehm bytes at 32 marks. Pooled p50 moved from 2.871 to
2.844 ms, with pooled p95 rising from 3.198 to 3.609 ms. Keep the existing
fresh index while measuring the remaining event materialization and delivery.

The [public event view replay](COMPACT_JSON_SCAN_BENCHMARK.md#public-compact-event-view-scan)
on the same 32 marks reduced one-reader Crystal scan and RowBinary p50/p95
from 3.386 / 4.004 to 2.287 / 2.675 ms. Boehm bytes declined by 49.3%.
ClickHouse 26.12.1.1462 buffered SQL took 1.456 / 1.758 ms with one reader
and 1.128 / 1.445 ms with four. The
[stage profile](COMPACT_JSON_SCAN_BENCHMARK.md#separating-ownership-and-transport-in-the-compact-event-scan)
put the key read and event window at about 1.69 ms with 32 marks versus
0.41 ms with four. Both fixtures already decode whole disjoint LZ4 frames
directly into their detached results.

The [inline event pair batch](COMPACT_JSON_SCAN_BENCHMARK.md#inline-batch-for-the-compact-event-pair)
cut median Boehm allocation by 9.1% with 32 marks and held the same output
and corruption behavior. Pooled p50/p95 moved from 2.533 / 2.709 ms to
2.304 / 2.628 ms. In the control with zero timed collections on either
Crystal arm, p50 was about 2.18 ms on both. A second hot no-follow path
lookup cost about 1.3 µs in a paired Release microprobe. Eliminating it on
both reads for each of 32 marks would account for about 0.08 ms at that
rate.

The [scalar transport replay](COMPACT_JSON_SCAN_BENCHMARK.md#scalar-transport-for-checked-compact-marks)
removes singleton arrays from both reads and saves 7.7–9.7 KiB per dense
scan across the three cohorts. The matched 26.12.1.1495 replication took
2.396 / 2.595 ms for a serial 32-mark Crystal scan including RowBinary,
1.464 / 2.169 ms for one-reader native SQL and 1.257 / 1.714 ms for
four-reader native SQL. A separate instrumented scan made 64 live descriptor
opens, checks and closes, which took about 0.83 ms at the median under load.
The full event geometry sweep took 12.5 µs. Preserve live geometry checks
and prioritize repeated descriptor cycles over lane construction.

The [owned event snapshot](COMPACT_JSON_SCAN_BENCHMARK.md#owned-snapshot-for-compact-event-views)
removes descriptor opens from scans inside an explicit session. It covers
one Compact MRK4 part whose selected ranges consist of complete LZ4 or
ZSTD frames. A fresh scan still pays for admission and capture.

The [26.12.1.1524 replay](COMPACT_JSON_SCAN_BENCHMARK.md#compact-event-baseline-on-clickhouse-261211524)
measures 2.466 / 3.441 ms p50/p95 for a serial live scan at 32 marks and
1.114 / 1.331 ms for a repeat snapshot scan. Native SQL takes 1.327 / 1.614
ms with one reader and 1.011 / 1.282 ms with four. An unprivileged file
permission probe shows why the live route needs both descriptor opens. A
retained descriptor remains readable when a fresh open would fail.

The [static role roster trial](COMPACT_JSON_SCAN_BENCHMARK.md#static-role-roster-trial)
saves around 26 KiB of Boehm allocation at 32 marks. The paired live scan
keeps the same median and p95 rises from 2.437 to 2.464 ms. The warm
snapshot median moves from 1.046 to 1.037 ms. Keep the generated roster.

The [LZ4 transfer check](COMPACT_JSON_SCAN_BENCHMARK.md#lz4-repeat-fill-transfer-check)
keeps the 32-mark live p50 around 2.1 ms, versus 1.060 ms for native SQL
with one reader and 0.806 ms with four. The warm snapshot p50 is 1.047 ms.

The [checked word-load replay](COMPACT_JSON_SCAN_BENCHMARK.md#checked-word-loads-for-compact-event-lanes)
on 26.12.1.1532 cuts four-mark live p50 by 13.5% and warm snapshot p50 by
16.2%. The 32-mark warm snapshot takes 1.108 / 1.222 ms p50/p95, versus
0.987 / 1.202 ms with one native reader and 0.848 / 1.102 ms with four.
Dense live p50 remains 2.087 ms. The byte load produces a measured CPU
gain with essentially flat Boehm bytes. Refresh the comparison after
changing output serialization, per-frame integrity checks, or reader limits.

The [decoded frame reuse replay](COMPACT_JSON_SCAN_BENCHMARK.md#decoded-frame-reuse-within-a-compact-event-snapshot)
cuts 32-mark snapshot p50/p95 to 0.689 / 0.795 ms and Boehm bytes by
55.6%. The 64-mark holdout takes 0.933 / 1.158 ms. Native ordered SQL
on that holdout takes 1.148 / 1.211 ms with one reader and
0.842 / 0.942 ms with four. Repeated dense snapshots still normalize
and validate each mark. The live scan still opens real descriptors and the
four-mark snapshot lacks complete single event frames. The
[64-mark phase profile](COMPACT_JSON_SCAN_BENCHMARK.md#phase-profile-of-the-64-mark-event-snapshot)
puts about half of scan time in normalization. It recorded 64 event cache
hits, 128 checksums, and 64 key decodes each scan.

The [direct authenticated lane replay](COMPACT_JSON_SCAN_BENCHMARK.md#direct-authenticated-lanes-for-compact-event-views)
removes that generic normalization work for the exact four-lane view.
At 64 marks, warm snapshot p50/p95 moves from 1.010 / 1.268 to
0.438 / 0.691 ms, with 85.9% fewer allocated bytes. Live p50/p95 moves
from 3.683 / 4.059 to 3.273 / 3.597 ms. ClickHouse 26.12.1.1535
buffered SQL with the decoded cache off takes 1.117 / 1.307 ms with
one reader and 0.813 / 0.978 ms with four. Against four warmed native
readers, the repeated 64-mark snapshot still takes 43.5% less time at
p50 and 21.6% less at p95. The live gap remains the priority. Preserve
the per-range open and its errors, as well as the checksum, geometry,
and first-error prefix.

The [fresh scalar replay](COMPACT_JSON_SCAN_BENCHMARK.md#fresh-compact-scalar-reads-with-one-full-frame-descriptor)
keeps only the selected frame descriptor for a whole LZ4 or ZSTD range
after checking every header. At 64 marks, live p50/p95 falls from
3.159 / 3.438 to 2.831 / 3.099 ms, with 29.0% fewer Boehm bytes. In that
campaign ClickHouse 26.12.1.1535 buffered SQL takes 1.079 / 1.157 ms at
one reader and 0.785 / 0.845 ms at four. The four-mark Crystal control
has a flat median and its p95 varies by seed. Per-range opens and the
full header walk remain in the live path.

| Candidate | Probe |
| --- | --- |
| Measure parallel event delivery on a many-mark fixture. The public Crystal route is serial on all three controls. | Record actual reader counts, worker-local allocation and p95 at one and four readers. Require ordered delivery, bounded scratch, and the same corruption and output checks. Measure a matching ClickHouse `readRows` shape if available. |
| Reduce overhead around the fresh live descriptor opens. | Isolate the open and `fstat` wrapper from path lookup in a paired probe. Retain the kernel permission check and reject symbolic links, non-regular files, and changed lengths. A held descriptor is insufficient. |

An arm64 Darwin Release microprobe on warm, 4 KiB regular files compared
two path lookups and Crystal's File wrapper, one lookup and the same
wrapper, and one lookup with `open`/`fstat`/`close` directly. All arms
opened a fresh descriptor, checked its type and length, and charged the
same file and record budget. Over 40 randomized blocks of 256 opens per
arm, p50/p95 of the block means were 12.699/17.775, 10.928/17.764, and
9.475/14.952 µs per open respectively. Relative to one lookup with the
wrapper, the direct arm's median paired change was −9.0% and its p95
paired change was +0.8%. These measurements cover descriptor operations,
before mapping or decode. The File wrapper and direct arm denied access
to the mode-000 file under the calling user. The direct arm also rejected
a same-size symlink substituted after preflight and did not block on a
substituted FIFO. Path races and descriptor ownership need integration
coverage before considering a change to the live reader.

The bulk normalizer's `sum_u64_values` already lowers to one ARM64 load.
Packing adjacent frame size loads saved about 16 µs in one instrumented
32-mark pass. Reopen that micro-optimization if paired full-path runs can
isolate its effect from host noise. A decoder slab has no partial frames
to absorb on these fixtures.

The earlier [grouped-traversal experiment](COMPACT_JSON_SCAN_BENCHMARK.md#grouped-traversal-accounting-for-id-events)
did not improve typed p95 across seeds. Reopen that route only when a new
profile identifies a separable cost. Refresh the baseline when the part,
worker model, result ownership, or integrity checks change.

## Dense Compact nullable arrays

The [256-mark control](PARALLEL_TYPED_SCAN_FRONTIER.md#dense-nullable-pair-control-against-clickhouse-261211495)
holds array lengths and NULL locations fixed across two compression profiles.
One little-endian output write per `UInt64` removes about 2.3–2.5 ms of
median callback work from the earlier byte-loop runner. The live serial
scan now [charges its retained file once](PARALLEL_TYPED_SCAN_FRONTIER.md#file-byte-accounting-for-the-live-nullable-pair)
per mapping, so the higher-entropy part fits the default file-byte budget.
The live path still checks the source and scans all admitted frame headers
on each lane access, including after callbacks. Preserve the first-error
prefix for same-stamp header and selected-payload changes in future trials.
The [live profile and LZ4 controls](PARALLEL_TYPED_SCAN_FRONTIER.md#live-phases-and-lz4-controls-on-the-higher-entropy-part)
put LZ4, source checks, and geometry at about 0.98, 0.83, and 0.54 ms.
An exact eight-byte Crystal pair specialization regressed on the same 512
frames. The instrumented snapshot pilot measured about 7 µs in four-worker
delivery outside the callback. Single-geometry-pass proposals must preserve
same-stamp header checks at both live lane boundaries.

The [collector control](PARALLEL_TYPED_SCAN_FRONTIER.md#short-token-reentry-and-collector-control)
uses the same four-worker snapshot binary with a 128 MiB initial Boehm
heap. It changes p50/p95 from 1.873/2.113 to 1.518/1.596 ms and records zero
timed collections across 500 scans. Per-scan allocation stays at about
1.68 MB. Keep the stock heap for production performance comparisons.

The [bounded nullable lane cache](PARALLEL_TYPED_SCAN_FRONTIER.md#reusing-authenticated-nullable-lanes)
keeps one detached immutable payload per eligible mark inside the existing
snapshot session. It removes half the warm decodes for the 256- and 32-mark
fixtures and preserves touched-frame checksum checks, scan-local budget
charges, and the healthy prefix before a malformed or resealed frame. Cold
capture and scan show no repeatable speedup.

The [packed RowBinary sink](PARALLEL_TYPED_SCAN_FRONTIER.md#writing-nullable-array-rowbinary-from-the-typed-lanes)
removes per-value writes from the ordered callback. On the 256-mark warm
snapshot, p50 falls to 0.697 ms with one worker and 0.526 ms with four.
Native 26.12.1.1524 SQL with a warm decoded cache takes 1.992 and 1.134 ms
on the same part. Live p50 remains 3.431 and 1.708 ms, compared with 2.481
and 1.190 ms for native SQL with the decoded cache off. The first scan
still pays for capture and each cold decode.

The [packed-sink live profile](PARALLEL_TYPED_SCAN_FRONTIER.md#live-nullable-scan-stages-after-packed-rowbinary)
measures 0.844 ms of source lookups, 0.486 ms of geometry checks, and
0.854 ms of LZ4 at one worker. At four workers, 261 source lookups on
the caller take 0.767 ms and the one geometry pass takes 0.022 ms.
Preserve the live validation boundaries and same-stamp corruption
controls when optimizing these stages. A matching nested `readRows`
replay remains open.

The [eight-byte repeat fill](PARALLEL_TYPED_SCAN_FRONTIER.md#eight-byte-lz4-matches-at-distance-one)
removes the copy loop for common distance-one LZ4 matches. The dense live
p50 falls from 3.302 to 3.072 ms at one worker and 1.612 to 1.566 ms at
four. ClickHouse SQL with frame checks and the decoded cache off takes
2.471 and 1.187 ms in the paired replay. The 32-mark live control also
improves. Warm snapshots already cache the array lanes containing these
matches, and their p50 increases by 2–8 microseconds. Source guard cost
and repeated geometry work remain the next live-scan targets.

The [two-literal, six-byte LZ4 match replay](PARALLEL_TYPED_SCAN_FRONTIER.md#exact-lz4-token-for-two-literals-and-a-six-byte-match)
cuts raw decoder p50 by 35.6% on the dense part. Live p50/p95 falls from
2.973 / 3.222 to 2.715 / 2.912 ms with one worker and from 1.591 / 1.934
to 1.525 / 1.886 ms with four. Checked ClickHouse 26.12.1.1548 SQL takes
2.368 / 2.633 and 1.148 / 1.321 ms on the same part. The 32-mark
serial scan beats checked SQL after table open. Its four-worker p50
varies by seed. Keep per-boundary source checks and use the full live
replay to measure any complementary savings in geometry or delivery.

## Deferred Wide Delta+ZSTD campaign

Scope: one generated 10,000,000-row Wide `UInt64` Delta+ZSTD part, measured at
baseline revision `8e59ec6` before the table-reader change. These observations
do not describe arbitrary parts, other hosts, or a general ClickHouse workload.
The [checked two-column replay](#checked-wide-deltazstd-stage-profile) below
uses a smaller native part and enables frame checksums.

## Pinned baseline measurement

The controlled harness used Clang, the scalar Delta backend,
`natural_unknown` cache labeling, seven repetitions, and 4,096-value scratch.
It accepted 28 observations with exact Crystal and ClickHouse positional
sequence checks, matching aggregate results, byte-identical physical streams,
and an unchanged fixture. The final-source medians and observed ranges were:

| Route | Median | Observed range |
| --- | ---: | ---: |
| Owning Array | 131.328 ms | 124.308–140.064 ms |
| Borrowed scan | 98.008 ms | 95.532–108.867 ms |
| Crystal `aggregate_uint64` route (`pipeline`) | 97.503 ms | 95.187–101.833 ms |
| ClickHouse SQL query | 82 ms | 80–85 ms |

The ClickHouse number is **not timer-equivalent** to the Crystal numbers. The
Crystal timer surrounds its decode-and-reduce route after setup; ClickHouse
reports query elapsed time for a fresh process against an already attached
part. The cache label is not a cold-cache guarantee. Keep these as scoped
observations, not a direct speed ratio or a claim about the source of any gap.
The [borrowed-scan frontier](BORROWED_UINT64_SCAN_FRONTIER.md#scoped-chunk-fill-evidence)
also records the final-source chunk-fill comparison for that baseline. Earlier
benchmark tables describe still earlier source snapshots. Refresh this campaign
before attributing a performance effect to the new table reader.

## What the source establishes

- The current Delta+ZSTD path reuses an operation-local decode workspace,
  decompresses ZSTD into it, reconstructs Delta in place, yields validated
  decoded byte spans, bulk-copies those spans into caller-owned UInt64 scratch
  on little-endian hosts, and reduces typed values. See
  [compressed_block.cr](../src/crystal-click/internal/compressed_block.cr#L203),
  [wide_part.cr](../src/crystal-click/internal/wide_part.cr#L83), and
  [uint64_execution_pipeline.cr](../src/crystal-click/internal/uint64_execution_pipeline.cr#L21).
- The default scalar Delta decoder already reads and writes UInt64 words with
  little-endian helpers. Replacing byte assembly alone is therefore not an
  established opportunity. The full path still writes reconstructed Delta
  values before the scan copies them to scratch and the aggregate consumes
  them; whether fusing these steps helps is unmeasured.
- `ZSTD.decode_into` checks that the payload is exactly one ZSTD frame with
  `ZSTD_findFrameCompressedSize` before decompression
  ([zstd.cr](../src/crystal-click/internal/zstd.cr#L23)). The historical 10M Crystal
  run skipped the 16-byte ClickHouse compressed-block checksum and used a
  size-only part metadata check ([compressed_block.cr](../src/crystal-click/internal/compressed_block.cr#L80),
  [part_checksums.cr](../src/crystal-click/internal/part_checksums.cr#L50)). The pinned
  ClickHouse source enables compressed-block checksum verification by default
  ([CompressedReadBufferBase.h](https://github.com/ClickHouse/ClickHouse/blob/066ea77cf4221959f9f8dc615f6ce776521b52ff/src/Compression/CompressedReadBufferBase.h#L25-L33),
  [CompressedReadBufferBase.cpp](https://github.com/ClickHouse/ClickHouse/blob/066ea77cf4221959f9f8dc615f6ce776521b52ff/src/Compression/CompressedReadBufferBase.cpp#L255-L256)).
  This policy difference is real; its cost has not been isolated in the final
  source run.
- Frame-output reuse is already implemented per scan. The workspace grows to a
  validated high-water size and is reused for later frames
  ([decode workspace frontier](DECODE_WORKSPACE_FRONTIER.md)). Further pooling
  or buffer retention has no measured benefit yet.
- Slabs, `struct`, and `StaticArray` can change allocation and layout, but the
  measured borrowed/pipeline routes already use reusable typed scratch for
  output. No current-source test attributes the remaining time to GC or proves
  that a different array representation would help. Keep representation changes
  as profiled experiments rather than an assumed route to ClickHouse parity.
- The earlier inline-assembly NEON experiment was slower than typed scalar on
  its measured host ([Delta NEON experiment](DELTA_NEON_EXPERIMENT.md)). This is
  a negative result for that kernel, not a current-source measurement or a
  verdict on a different LLVM-generated vector kernel.

These facts identify work in the path, not measured bottleneck shares. The
current harness does not report separate ZSTD, Delta, copy, and aggregate
timings. No GC or RSS conclusion is carried into this backlog.

## Prioritized falsifiers

| Priority | Candidate and evidence status | Probe that can reject it | Continue only if |
| --- | --- | --- | --- |
| P0 | **Checksum and timer comparability** — known measurement limitation; cost unmeasured. | Define a matched compressed-block verification policy for both paths, or keep the ClickHouse comparison explicitly non-equivalent. Separately time Crystal's frame-size validation as an opt-in measurement mode while retaining production validation. Re-run the same 10M fixture and harness checks. | The comparison uses the same integrity work and timer boundary, or is reported only as two distinct route observations. No speed-gap claim is admitted while policies differ. |
| P1 | **Typed/fused Delta decode → aggregate** — source-visible intermediate output and copy; speedup is a hypothesis. | Compare a type-safe unaligned UInt64 kernel and a fused prefix-sum/reducer against current scalar source. Preserve little-endian semantics, wraparound, tails, nonzero mark offsets, exact positional sequence, aggregates, and fixture digests. Use paired full-path runs; a decoder-only microbenchmark is supporting evidence only. | The full 10M path improves repeatably under the same harness and the current decoder remains the fallback. Typed loads alone do not qualify without a measured full-path win. |
| P2 | **Small C/FFI control, one call per frame** — language-boundary effect unmeasured. | First compare the Crystal reducer with a tiny native scalar reducer over the same decoded frame, calling across FFI once per compressed frame/chunk and never per row. Then test a fused frame kernel only if that control isolates useful headroom. Keep exact-value and mark-boundary checks. | The full route wins after FFI overhead and still passes the same parity and fixture-integrity gates. Do not wrap the full ClickHouse reader or promote C as a backend from a microbenchmark. |
| P3 | **NEON / LLVM vectorization** — the existing inline-assembly NEON kernel lost to typed scalar on its measured host; a different current-source kernel is unproven. | On little-endian AArch64, compare scalar with an LLVM-generated or revised vector prefix-sum kernel. Inspect generated assembly to confirm the intended vector operations, then run the controlled full path with identical integrity checks. | Assembly confirms the candidate and paired end-to-end runs improve. Stop if only a synthetic kernel improves, generated code is scalar, or the full path regresses. The existing experiment is a kernel-specific negative result, not evidence of a universal SIMD win. |
| P4 | **Additional buffer reuse** — frame-output workspace and caller scratch already exist; remaining benefit is unknown. | First measure allocations and time by stage. Change reuse only where the profile identifies repeated allocation or copying; compare exact output and borrowed-buffer lifetime/overwrite behavior. | A scoped full-path benefit is repeatable and the change preserves operation-local ownership, bounds, and cleanup. Do not add global pooling or longer-lived aliases without a separate contract. |

P0 is a measurement gate, not an acceleration candidate. P1–P4 are proposed
experiments only; this backlog does not authorize implementing them.

### Wide Delta+ZSTD decoder context reuse

ClickHouse pools a decompression context. Crystal's `ZSTD.decode_into`
validates that the compressed payload contains exactly one ZSTD frame, then
calls `ZSTD_decompress` for each frame. The stage probe compared that call
with `ZSTD_decompressDCtx` using one context across the selected frame set.
[ClickHouse decoder at `64df569`](https://github.com/ClickHouse/ClickHouse/blob/64df5691d12c8031af9ef7f2b210eed6aab7791e/src/Compression/CompressionCodecZSTD.cpp#L180-L202)

ClickHouse 26.12.1.932 produced both Wide parts with `value UInt64
CODEC(Delta(8), ZSTD(1))`. Preflight validated every outer frame checksum,
used `WidePart.open` with `verify_data_checksums: true` to match the native
ordered RowBinary, and compared both candidate nested outputs byte for byte.
The timed W1 probe used Crystal Release and libzstd 1.6.0 with the same
prewarmed destination buffers in both arms. It included the single-frame
and decoded-length checks. Outer checksums, Delta reconstruction, and
full output comparisons ran outside the timing interval. Each arm ran
16 samples with balanced order and about 64 MiB decoded per sample.
The table uses nearest-rank percentiles.

| Part rows | Data marks | Nested frames × decoded size | Stateless p50 / p95 per pass (ms) | Reused context p50 / p95 per pass (ms) | Median paired time saved |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 131,072 | 512 | 128 × 8,203 B | 0.617 / 0.653 | 0.607 / 0.633 | 0.011 ms |
| 4,194,304 | 512 | 512 × 65,547 B | 11.819 / 12.046 | 11.602 / 11.959 | 0.097 ms |

Each context reported 95,984 native bytes before and after decoding. The
median paired reductions were 1.68% and 0.85% of this decoder stage. Context
reuse remains deferred. A larger end-to-end opportunity would need to show
up in the checked scan stages, including reconstruction and copying. The
probe establishes only the Crystal decoder-stage effect at one worker.

| Evidence | SHA-256 |
| --- | --- |
| Release probe | `f5c24d02baebdd7ff697fb7f46bceaf95d587a74a77a3decefd6ed6e407f1630` |
| 131,072-row RowBinary | `37d87dc41bf52ee140206652a903c8cbddc2ece7cb7ad6233b682d77835e4e46` |
| 4,194,304-row RowBinary | `6ef3d669772f125a8bd8ec0608eecc234f97d9a4171572b3368789508ff321eb` |
| 131,072-row timing samples | `6b87e08d3f0eae7479d90e9a5798c8f503720cc9e329ca33e5b905f47dc8f12d` |
| 4,194,304-row timing samples | `deb6843c67229912b16b46fb4790d47ea803c52ed9fc7aa7114c83b767f13cfe` |

### Checked Wide Delta+ZSTD stage profile

The checked direct runner at `227a77e` reads one native Wide part written by
ClickHouse 26.12.1.932. Insert `pk=value=0..524287` into `MergeTree ORDER BY pk`
with `pk UInt64 CODEC(LZ4)`, `value UInt64 CODEC(Delta(8), ZSTD(1))`,
`index_granularity=8192`, both `min_*_for_wide_part` settings at zero,
`min_compress_block_size=0`, `max_compress_block_size=131072`,
`compress_marks=0`, and `compress_primary_key=0`. The fixture has 64 positive
marks and one terminal record. Each mark starts at a frame boundary in both
columns. The 64 LZ4 frames occupy 2,099,704 bytes and the 64 `MULTIPLE`
frames occupy 203,086 bytes. Each frame decodes to 65,536 bytes. Ordered
`pk, value` RowBinary is 8,388,608 bytes.

The Crystal 1.22.3 Release runner uses `-Dpreview_mt -Dexecution_context`,
Boehm, and libzstd 1.6.0 on an Apple M2 Max. It retains the metadata,
two mappings, and one decode workspace per worker across scans. Timers
cover the scan and worker join. Exact comparison of both result columns
with the RowBinary-derived oracle follows each sample. All 128 compressed
checksums are verified in each timed scan. This setup exercises the checked
`benchmarks/read_rows_scan.cr` path.

The separately instrumented binary ran 20 warmups and 40 measurements per
worker count. At four workers, each sample uses the stage durations of the
last worker to finish. Stage p50 is the median and p95 is nearest rank.
Stages are measured within the running worker and have their own percentiles.

| Stage | One worker p50 / p95 (ms) | Four workers p50 / p95 (ms) |
| --- | ---: | ---: |
| Full timed scan | 6.820 / 7.036 | 1.804 / 1.824 |
| Nested ZSTD with frame-size validation | 3.612 / 3.660 | 0.947 / 0.964 |
| LZ4 decompression | 1.904 / 1.942 | 0.493 / 0.497 |
| Frame checksums | 0.355 / 0.374 | 0.092 / 0.113 |
| Typed scratch copy | 0.479 / 0.523 | 0.134 / 0.150 |
| Final result copy | 0.154 / 0.184 | 0.040 / 0.043 |
| Delta reconstruction | 0.287 / 0.297 | 0.074 / 0.076 |

ZSTD covers about 53% of median scan time at both worker counts. Delta
reconstruction covers about 4%. The timed W4 worker start from the caller
was 0.008/0.010 ms. This fixture is useful for identifying the nested
codec cost even when the output is warm and workers are retained.

#### Checked result-copy probe

A benchmark-only variant passed exact contiguous destination slices to
the checked Wide mark-range reader. It removed the final result copy and
reduced its callbacks from one per mark to one per contiguous run. It kept
the same source streams, assignment, scratch workspace, frame checksums,
and result comparison. The public typed reader already exposes its
per-column scratch directly to the batch callback.

Twenty-four scored repetitions used all six arm orders equally. The native
comparison used ClickHouse `ReadPoolInOrder` with `checksum_on_read=1`,
read-result and decompression caches disabled, and buffered ordered
RowBinary. The native timer is server query elapsed through `SELECT` and
serialization. The Crystal timer covers the checked reader through the
worker join and materializes two UInt64 result columns. The query logs
and fixture checks establish matching input and output for these distinct
timer boundaries.

| Workers | Checked Crystal p50 / p95 (ms) | Scratch direct-destination p50 / p95 (ms) | ClickHouse 26.12.1.932 query p50 / p95 (ms) |
| ---: | ---: | ---: | ---: |
| 1 | 6.786 / 7.113 | 6.168 / 6.431 | 14.494 / 16.165 |
| 4 | 1.865 / 1.903 | 1.670 / 1.726 | 15.110 / 16.131 |

The direct-destination variant won all 24 pairs at each worker count.
Median time fell 9.1% at one worker and 10.4% at four. It stays a scratch
diagnostic because the extra copy belongs to this benchmark. An independent
replay checked the exact sparse mark sequence with both Crystal arms and
both worker counts. Damaging a selected late frame and changing one oracle
byte failed before an accepted scan result. The native logs confirm one
part, 64 selected marks, 524,288 rows, and the requested positive reader
count on all 48 scored queries. Both native audit responses matched every
RowBinary byte. `CHECK TABLE` passed and all 13 part files stayed unchanged.
Use a matching native `readRows` run before claiming a storage-layer
difference.

#### Nested ZSTD context probe

A Release C harness linked to the same libzstd 1.6.0 decoded the 64 nested
frames with `ZSTD_decompress` and with one `ZSTD_decompressDCtx` context per
worker. Nested ZSTD payloads total 200,718 bytes and each frame expands to
65,547 bytes including the Delta header. Both arms kept the single-frame
and decoded-length checks. They verified the decoded Delta bytes and
reconstructed RowBinary values in preflight. The scored interval uses the
longest worker time and excludes thread startup and context setup. Thirty-one
alternating pairs ran eight complete fixture passes per sample. Percentiles
are per fixture pass.

| Workers | One-shot p50 / p95 (ms) | Reused context p50 / p95 (ms) | Median paired change |
| ---: | ---: | ---: | ---: |
| 1 | 3.733 / 3.803 | 3.743 / 3.859 | +0.79% |
| 4 | 0.969 / 1.090 | 0.970 / 0.989 | +0.25% |

Context reuse won 13 of 31 pairs at one worker and 12 at four. A separate
warm validation-only loop measured a 0.516 µs median incremental cost
for `ZSTD_findFrameCompressedSize` across all 64 frames. Keep the existing
decoder and validation for this shape. Outer checksums, Delta reconstruction,
result copies, and joins were outside these decoder-stage scores.

#### Delta carry kernel probe

ClickHouse HEAD computes the within-block prefix before extending the running
sum. A Crystal kernel using this shape for pairs of UInt64 values produced
the same output as the existing scalar route on all 64 raw frames. It also
passed odd lengths, wraparound, unaligned pointers, and overlapping slices.
The public right-overlap case kept the backward route.
[ClickHouse Delta decoder at `64df569`](https://github.com/ClickHouse/ClickHouse/blob/64df5691d12c8031af9ef7f2b210eed6aab7791e/src/Compression/CompressionCodecDelta.cpp#L143-L168)

On 12 balanced blocks with 96 warm fixture passes per sample, the scalar
kernel took 22.942 ms at p50. Pairs took 14.409 ms and groups of four took
14.150 ms. Pairs beat scalar in all 12 blocks and reduced the median paired
time by 37.2%. The four-word variant shortened kernel time a further 1.7%.
The timed interval starts with the decoded Delta words. The profiled Delta
share predicts about a 1.6% full-scan gain at this frame size.

The full checked Wide runner compared the original scalar loop with the
pair loop and scalar odd tail. The two seeds `1337` and `20261202` each
used four fresh-process blocks of 24 balanced pairs per worker count. Four
warmup pairs preceded each block. The timer includes the scan and checksum
through the join. Exact ordered result comparison follows every scan.

| Workers | Baseline p50 / p95 (ms) | Delta pairs p50 / p95 (ms) | Pooled p50 change |
| ---: | ---: | ---: | ---: |
| 1 | 7.102 / 7.468 | 6.979 / 7.272 | −1.7% |
| 4 | 1.915 / 2.228 | 1.893 / 2.105 | −1.2% |

Delta pairs lowered p50 in all eight blocks at each worker count. Both
seed-level p95s fell at both worker counts. The p95 fell in eight of eight
blocks at one worker and four of eight at four workers. The largest
four-worker block p95 increase was 58 µs (2.8%). All 768 scored scans
compared both result columns with the native oracle after the timer. The
matched builds used Release, Boehm, `-Dpreview_mt`, and `-Dexecution_context`.
An independent replay passed exact sparse output, a selected late-frame
checksum failure, and a changed-oracle control on both builds at 1 and 4
workers. The source part retained all 13 file hashes. The scalar fallback
for odd counts and the backward overlap path retain wrapping arithmetic
and existing bounds. The focused Delta, compressed-block, and compressed
mark transport suites passed all 65 examples with both execution flags.

| Evidence | SHA-256 |
| --- | --- |
| Native RowBinary oracle | `cbdb8b27f267f2c878bb315996fa9adca0180eaa9ff720c9f673202d0632bce2` |
| Native part manifest | `9946e39cfb609e55adf2bf35e51e52d53733b6277a0653e20fa350a9130a62a7` |
| Checked stage profile | `abfe10563fd1b334cafa74e882236acf03124ca74e4e29557f3b382ef453ef68` |
| Result-copy timing samples | `fc6ffba5c349237d66f1cd4cc430a6550509ba38429a3aaae51a823c5636f615` |
| Native query and thread log audit | `dad6322ef2ba1b9e17ad58ba20fd8a27ea04c5b9ef0087d43c68cd3b93461d92` |
| Sparse marks and late failure controls | `1d3a1b92bbb6a5853e3420e411b53141334cda4a2b3f9e0ae3f0604b03ad0b37` |
| Nested ZSTD stage samples | `9076fd6f5a4d163caefb0ddcf523a17077145a97413b632bfc66a56fe9597b9f` |
| Delta kernel samples | `273ea9a97e18894fa613a4553e347b7cca80e6b3d6510ba38a190ce7c97ab588` |
| Delta checked full-scan samples | `cf515bb3392f5fa6fe75c5082b4010323c25eb5b2a6a06d26921b6cc429fdfef` |
| Delta sparse marks and late failure controls | `106fda93c6b90f15c10a362f3dbb84d202865e335aa18f3a50f09a6f89168fe5` |

Refresh after changes to the codec, frame sizes, runtime, or result layout.

## Deferred Tuple ownership findings from W96

These are source observations, not measured bottlenecks or W96 regressions.
Both paths already exist at the W95 anchor `e42367a`; numeric-leaf admission
does not establish their allocation or RSS cost. Optimization remains deferred
until compatible types and MV/projection work closes.

- `WidePartWriter::TuplePartWriter.validate_staged_part` reads a complete owned
  Tuple result, then calls `decoded.columns`, which clones every leaf buffer
  and String payload. The legacy UInt64/String accessors copy the selected
  buffers again. Writer snapshots, the decoded result and these copies can be
  live together. See
  [tuple_part_writer.cr](../src/crystal-click/internal/wide_part_writer/tuple_part_writer.cr#L508)
  and [wide_tuple_column_data.cr](../src/crystal-click/internal/wide_tuple_column_data.cr).
  A later probe should measure allocations/RSS by stage and compare a
  read-only retained-column or scalar comparison path while preserving owned
  public accessors, exact nominal types, raw numeric bits and corruption
  rejection. The existing 64 MiB charge is a logical result/input budget,
  not a limit on simultaneous allocations or peak RSS.
- Writer preflight charges field streams, rows, marks and aggregate logical
  materialization before taking snapshots, but metadata/checksum-file budget
  validation occurs after those snapshots and before staging. An invalid
  metadata profile can therefore perform bounded copies before rejection.
  See [tuple_part_writer.cr](../src/crystal-click/internal/wide_part_writer/tuple_part_writer.cr#L145).
  A later ordering experiment must retain canonical metadata/default counts
  and prove zero stage creation on rejection; reducing copies is not grounds
  for weakening the existing limits.

Caller mutation is a separate correctness boundary: synchronous writer input
must remain stable during the call. Keys are checked for sortedness before
their snapshot; concurrent mutation is not a supported thread-safe contract.
If that contract is proposed later, recheck the copied keys and add a
discriminating concurrent-input test rather than treating a performance edit
as implicit authorization to widen it.

Refresh these observations when Tuple ownership/accessors, staged validation,
preflight ordering or the writer's caller-mutation contract changes.

## Stop and rollback conditions

- Stop immediately if values, positional sequence, aggregate parity, mark
  provenance, fixture immutability, or existing corruption rejection changes.
- Stop an optimization if its gain disappears in paired full-path runs, depends
  on asymmetric checksum work, or exists only in a microbenchmark while the
  official path is unchanged or slower.
- Keep experimental kernels opt-in and preserve the current scalar path as the
  rollback target. Do not change the default backend until correctness gates
  and repeatable final-source measurements both pass.
- Re-run the controlled evidence when the fixture producer, host, Crystal or
  ClickHouse version, timer boundary, codec path, or relevant source changes.
