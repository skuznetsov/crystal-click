# Crystal Click landmarks

## Matched storage benchmarks

- The [type matrix](docs/mergetree-types.md) pairs the same Wide and Compact
  files and ordered RowBinary oracle across hosts. Use the [S9
  contract](docs/sdd/09-mergetree-performance.md) and re-run on input,
  reader, build or host changes. Report the combined scan first. A
  columnar callback can interleave reading and writing. The older
  [nested-column series](docs/mergetree-benchmark.md) uses a different
  reader lifetime and workload.

- [Wide numeric reuse](docs/mergetree-wide-direct.md) keeps the owned
  array independent. Only `read_numeric_mark_range_into` borrows the
  caller's exact writable slice. Consume before reuse and discard contents
  after errors. The C++ control starts with empty column slots. Recheck
  both scan and whole-iteration GC on reader, allocator or harness changes.
  [Replay](docs/mergetree-wide-direct.md#reproduce) on the same parts.

- [Matched output ownership](docs/mergetree-wide-ownership.md) checks
  C++ column identity and unique ownership after all three writers.
  Reusing the RowBinary sink can move GC into the timed scan even as
  total collections fall. Recheck process CPU and whole iterations on
  runtime or lifetime changes. Never reclaim a published result.

- The [single-mark phase study](docs/mergetree-wide-phases.md) uses the
  ownership binaries and part. C++ can load marks inside the first read.
  CrystalClick opens and parses them beforehand. Keep both boundaries,
  ordinary timings and the build without allocator timers. Replay with
  `python3 -B scripts/report_wide_phases.py --check` and
  remeasure on reader, cache, geometry, allocator, host or compiler changes.

- [First-use measurements](docs/mergetree-wide-first-use.md) require
  observed hits and zero mark-file loads on every warm scan. A cache
  pointer alone did not populate the cache. Check `save_marks_in_cache`.
  Isolated LZ4 gains differed from the linked reader. Keep short and
  long controls separate and time both inside `readRows`. SDK opens
  assume immutable parts and retain both stream-name checks. Recheck
  on build, data, cache or path changes with
  `python3 -B scripts/report_wide_first_use.py --check --check-source`.

- [Scoped Wide reuse](docs/mergetree-wide-reuse.md) requires one immutable
  offline part and one fiber. Reopening a pathname can silently pair old
  marks with valid replacement data. Bind the descriptor, recheck source
  identity and expire all reader copies together. A concurrent truncation
  remains unsafe. Repeat both the complete warm batches and separate
  setup measurements on lifetime, guard, compiler, data or host changes.
  Replay the original campaign with `python3 -B scripts/report_wide_reuse.py --check`.

- [Warm MarkCache and reader reuse](docs/mergetree-wide-warm.md) have
  different costs. A fresh 27.1 reader records a hit. Repeating mark zero
  on one reader recorded no further lookup or file read and skipped
  decompression on the single-frame inputs. Keep both controls and
  direct byte checks. Recheck on lifetime, data, compiler, cache, harness
  or host changes with `python3 -B scripts/report_wide_warm.py --check
  --check-original` and new paired runs.

- [Retained Wide frames](docs/mergetree-wide-hot.md) belong to one
  immutable column and reader. Verify the current source, checksum and
  exact encoded bytes before copying from owned decoded storage. Keep
  admission costs and short batches visible. Recheck after changes to
  guards, frame sizes, data, access order, CPU or compiler with
  `python3 -B scripts/report_wide_hot.py --check --check-source`,
  `python3 -B scripts/report_wide_hot_phases.py --check` and the
  [Graviton replay](docs/mergetree-wide-hot.md#reproduce).

- [One writer and parallel readers](docs/mergetree-wide-scale.md) use
  separate retained readers over immutable generations. Count wall time
  through the last worker and require a publication during the shared
  interval. For identical UInt64 values the writer changes the frame
  layout and the retained C++ reader's descriptor activity. Keep the two
  cases separate. Replay with `python3 -B scripts/report_wide_scale.py
  --check`. The source check requires `36c382d`. Remeasure after changes
  to packing, reader lifetime, writer pacing, checks, CPU allocation or
  host load.

- [Packing UInt64 Wide pairs](docs/mergetree-wide-pack.md) can speed up
  both readers and reverse their ranking. Separate reads of identical
  bytes from reads of each writer's own part. Keep the high-entropy
  control, eight-byte equality check and five final LZ4 literals. Use
  `python3 -B scripts/report_wide_pack.py --check --check-source` for
  the measured checkout. Repeat the paired measurements after changes
  to codec, granularity, validation, cache policy, build or host load.

- [Streaming Wide merges](docs/mergetree-wide-merge.md) use a bounded
  cursor per adjacent source, a stable heap and a second independent
  traversal to check staged bytes before publication. Keep the source
  lease through publication and revalidate the active interval under the
  catalog lock. The 2–16 part path covers embedded UInt64 and String.
  Four LZ4 inputs exceeded 150 GB on EPYC under an 8 GB cgroup including
  file cache. This single capacity run had no concurrent readers. In the
  small three-host matrix, distinguish checked keys/s from the fraction
  retained relative to pre-merge scans. Replay with
  `python3 -B scripts/benchmark_wide_merge.py --check-source` and
  `python3 -B scripts/test_wide_merge.py`. Remeasure after changes to
  codecs, distribution, verification, workload, hardware or disk limits.

- [Large String frame allocation](benchmarks/WIDE_MERGE_DATASETS.md#large-string-frames-on-epyc)
  accounted for most of the fourth GEOROC insert loss on EPYC. Turning
  off catalog overlap did not recover it. An extracted match loop still
  lost time after eliminating heap growth. Compare complete inserts with
  both SDK controls after compiler, GC, workload or scheduling changes.
  Preserve [one bounded retry](docs/sdd/09-mergetree-performance.md#compact-string-frame-attempt)
  and verify identical output and cleanup on failed growth.

- [Single-write metadata on M2 Max](benchmarks/WIDE_MERGE_DATASETS.md#eight-georoc-parts-on-m2-max)
  showed why lower allocations need a separate collection timing
  check. With compact frames the last GEOROC insert overlapped a
  collection more often even though no mark retried. Recheck both
  cold and repeated writes after changing the allocator, runtime,
  file buffering or mark distribution. Keep the [byte and failure
  contract](docs/sdd/09-mergetree-performance.md#single-write-metadata-files).

- [Staged String buffer lifetime](benchmarks/WIDE_MERGE_DATASETS.md#staged-string-buffer-lifetime)
  moved collections out of the last GEOROC insert on M2 Max in a
  controlled diagnostic. Only the [closed, non-yielding comparison](docs/sdd/09-mergetree-performance.md#staged-string-decode-storage)
  may retire a whole private padded allocation. Keep public views,
  lookahead and failed validation under GC ownership. EPYC ChEMBL4
  merges slowed in two replays and combined time remained uncertain.
  Recheck timing, peak memory, fault injection and retained views on
  decoder, collector, compiler, mark-size or concurrency changes.

## Single-mark Wide merge capacity

- The [EPYC ChEMBL recovery](benchmarks/WIDE_MERGE_DATASETS.md#single-mark-string-reservation-on-epyc)
  preserves the staged decode lifetime from `aa33b283`. Shortening it
  shifted collections and minor faults into later work. Reserve the decoded
  String total once only before a batch borrows the output and only if every
  cursor holds its entire run and the combined mark fits both limits.
  See the [capacity proof](docs/sdd/09-mergetree-performance.md#single-mark-merge-capacity)
  and `spec/wide_merge_reservation_spec.cr`. Recheck merge, subsequent scan
  and process wall time on allocator, decoder, workload or host changes.
  The four-part recovery does not imply an independent reader speedup.

- [Ordered String tails](docs/sdd/09-mergetree-performance.md#ordered-string-frames-at-the-end-of-a-merge)
  need exact decoded totals and two bounded, disjoint payloads. The shared
  worker encodes the earlier frame. Drain before releasing the lease and
  write both in order. Recheck with `spec/wide_merge_string_pair_spec.cr`,
  single-CPU affinity and the [GEOROC study](benchmarks/WIDE_MERGE_DATASETS.md#ordered-string-frames-in-wide-merges)
  when borrowing, admission, compression or GC changes.
  A Linux worker may try half capacity after at least 512 KiB of
  already emitted values compressed to half or less and source stream
  sizes suggest the remaining pair can fit. Keep the exact
  full-capacity retry and independent workspace. The same hint slowed
  the first scan on M2 Max. Recheck the [first-read comparison](benchmarks/WIDE_MERGE_DATASETS.md#first-read-after-a-wide-merge)
  with the same merge process and include skewed marks.

- [M2 Max first-read tail](benchmarks/WIDE_MERGE_DATASETS.md#first-read-tail-on-m2-max)
  after an eight-part GEOROC merge changed direction between two
  balanced windows with the same trial decoder. Keep checked lookahead
  and independent verification storage. A faster decoder in isolation
  also lost full reads on EPYC. Recheck both launch orders, identical
  binary controls, GC spans and long matches on compiler or load changes.
  A speculative store must not expand [logical LZ4 history](spec/lz4_wide_fast_path_spec.cr).

## SDK buffer lifetime and platform checks

- [Retained columns](docs/sdk-guide.md#keep-a-slice-without-copying-its-payload)
  may outlive the connection. A [receive slab](src/crystal_click/native/receive_slabs.cr)
  can immediately reuse unpublished scratch. A copied prefix may already
  have escaped through a buffered callback, even if the cursor did not
  advance. Preserve the published end through dedicated reads. Published
  bytes stay pinned through the last interior slice. Only finalize the
  [inline allocation](docs/sdd/08-native-read-cost.md#recycling-receive-storage),
  never a wrapper holding a separate buffer. Never reset on lease return. A tiny
  view may keep an entire immutable response alive. Preserve the
  [pointer checks](spec/sdk/retained_buffers_spec.cr),
  [fragmented reads and INSERT read-ahead](spec/sdk/receive_slabs_spec.cr)
  and the [detached comparison](benchmarks/sdk_retention.cr) on GC, runtime,
  framing or ownership changes.
- In the [receive cache](docs/sdd/08-native-read-cost.md#receive-cache-stability),
  publish the strong reference before the ready bit and claim the bit
  before checkout. Refund capacity only on failed publication, removal
  or eviction. Direct 64 KiB reads can reclaim surplus wide slots.
  String windows use the same size without triggering eviction. Re-run
  the [handoff tests](spec/sdk/receive_cache_spec.cr), lifetime bursts
  and paired scans at both block sizes after GC or cache changes.
- The [Native read cost analysis](docs/sdd/08-native-read-cost.md) separates the
  wire payload from slab overlap, string indexes and materialization.
  On [streaming IO](docs/sdd/08-native-read-cost.md#streaming-io-without-a-complete-peek),
  combine a payload only with an allowed length byte in the same lane.
  A successful read must leave the next block untouched.
  Re-run both tag profiles and the [lifetime and budget checks](spec/sdk/native_optimization_spec.cr)
  when changing the stride, IO windows, segment ownership or counts.
- On [Native TCP](docs/sdd/08-native-read-cost.md#native-tcp-with-a-reused-connection),
  the previous schema can bound one read ahead of a large lane. Always
  validate the wire header. A final String lane can also limit one
  refill from the sizes of complete slots. Never use that estimate as a
  length, a cursor or a budget. Check [read destinations](spec/sdk/receive_slabs_spec.cr)
  and count receive-buffer copies separately from client CPU after framing changes.
- [Wide string windows](docs/sdd/08-native-read-cost.md#wide-string-windows-on-linux)
  can pin 64 KiB for a single tag. Rotate only after consuming the
  entire window. Its last compact end is 65,535. Skip the allocation
  check only inside a single uninterrupted run of admitted slots.
  Recheck both block sizes with the cache on and off when changing
  refill, index width, compiler or GC.
- For [sequential string scans](docs/sdd/08-native-read-cost.md#sequential-string-views),
  keep traversal state local. One slab can hold disjoint runs on either
  side of a dedicated value. [Start at the recorded first payload](docs/sdd/08-native-read-cost.md#reading-short-strings-in-a-wide-block)
  because its prefix can straddle slabs. Check the indexed address
  and byte value across GC and compare against the same harness with
  observed block counts. Repeat `--compare-scans` on
  compiler or harness changes. Inlining the validator differently can
  change the indexed control's CPU cost.
- [Platform qualification](docs/sdd/07-platform-qualification.md) records
  the actual arm64 builds, logical memory limits, local filesystem contract
  and workload. Recheck exclusive directory publication, locking, readback
  and the full soak when changing compiler, OS, filesystem, server or load.
  The 27.1 testing binaries do not qualify a subsequent stable release.

## SDK batch transfers

- [S7](docs/sdd/04-transfers.md) keeps one source claim, one destination
  attempt per nonempty batch and original coordinates. Keep publication
  evidence separate from staging. A lost reply after an independently
  observed INSERT produced `Unknown` and one stored row. Re-run the
  [fault probes](docs/sdd/02-reference-probes.md#s7-batch-transfers) on
  changes to framing, delivery, adapters, the server or the filesystem.
- [PartSource](src/crystal_click/part_source.cr) inherits size-only checks
  on the qualified fixtures. A flipped frame checksum byte can survive
  that policy. [EmbeddedSource](src/crystal_click/embedded_batches.cr)
  verifies declared physical file hashes per part under the reader lock.
  Preserve the [same-size corruption witness](spec/integration/embedded_batches_spec.cr)
  when changing checksum policy, file layout or lock scope.

## SDK deployment

- [S6](docs/sdd/03-deployment.md) allows a route change only during DNS/TCP
  establishment. Preserve the actual direct endpoint for diagnostics. Never
  reconstruct a lost pinned session or infer a coordinator from a service DNS
  name. HTTP requires matching identity and complete validated framing.
- [Two-build controls](docs/sdd/02-reference-probes.md#s6-deployment) observed
  applied writes with `Unknown` receipts through Native, HTTP and crystal-db.
  Count server starts and stored rows independently. Requalify on changes to
  the scheduler, transport, server, proxy, driver or TLS policy. Managed Cloud
  service behavior needs its own evidence.

## SDK Native INSERT

- [S5](docs/sdd/00-crystal-click-sdk.md#writes-and-acknowledgement) binds
  ordered columns to the zero-row sample, requests `async_insert=0` and
  confirms only on terminal success after the last Data marker. A local
  ticket, socket flush or Progress packet cannot confirm delivery. Both
  [TCP disconnects](docs/sdd/02-reference-probes.md#s5-native-insert) returned
  `Unknown` with different row counts (0 and 1). Never replay on that signal.
  Preserve each group's receipt. Rerun after changes to revision flags,
  server settings, deadlines, queue ownership, Crystal buffered IO or TLS.

## SDK Native query inspection

- [S4](docs/sdd/01-query-observability.md#s4-native-inspector) uses one
  separate lease per Inspector on a direct coordinator. Scoped log events,
  fresh plans and measured work have separate provenance. Probe plan settings
  and the log column each time. Processor timestamps can postdate QueryFinish.
  Use the same grace period for collision detection and keep auxiliary
  evidence conditional on unique visible IDs. Bound parameters can remove
  comments, so the [server matrix](docs/sdd/02-reference-probes.md#s4-native-inspector)
  checks a result alias for replay. Rerun after protocol, log, settings,
  permissions, routing, compiler or build changes.

## SDK typed requests and delivery

- [S3](docs/sdd/00-crystal-click-sdk.md#typed-requests-and-delivery) sends
  parameters as CUSTOM fields after SQL at revision 54459. Replace a 54429
  lease before dispatch. Consume the per-column serialization byte only on
  the newer profile. Validate record/scalar headers even for zero rows.
  Keep maps as ordered pairs. Charge completed row callbacks on partial
  delivery. Rerun the [type oracle](docs/sdd/02-reference-probes.md#s3-type-matrix)
  and [server matrix](docs/sdd/02-reference-probes.md#native-client) on
  changes to mapping, escaping, framing, compiler or server build.

## SDK Native SELECT

- [S2](docs/sdd/00-crystal-click-sdk.md#native-select-over-tcp-and-tls)
  binds client revision 54429 to uncompressed TCP/TLS. Consume table name
  and BlockInfo before the S1 columns. A 0/0 marker cannot establish
  success. Preserve the first local decision through drain and retire any
  stopped or failed exchange. Rerun the [server controls](docs/sdd/02-reference-probes.md#native-client)
  after changes to the revision, packet reader, lease, cancellation, TLS,
  runtime or server build.

## SDK standalone Native blocks

- [S1](docs/sdd/00-crystal-click-sdk.md#standalone-native-io) keeps the core
  and formats loaders independent of storage. Ordinary Native arrays carry
  cumulative UInt64 ends. Nullable columns carry one physical slot per row,
  including NULL. Rerun the [two-way checks](docs/sdd/02-reference-probes.md#sdk-interoperability)
  after changes to IO, ownership, type binding, limits or server build.
  Keep packet framing out of the standalone stream contract.

## Recursive Compact columnar marks

- `CompactBinaryBulkColumnReader.open(..., columnar: true)` prepares a
  schema-bound plan for ordinary Compact MRK4 and offers a read-only mark
  view over checked, detached lanes. Array ranges, Tuple children, and
  Nullable compose over fixed-width numeric leaves and WithSizeStream
  String. Validate physical children even under NULL and enforce logical
  limits before returning a mark. The
  [matched probe](docs/COMPACT_TYPED_READER_FRONTIER.md#matched-crystal-probe-on-native-parts)
  covers both 4- and 64-mark layouts, with separate native controls for
  nested String and all numeric widths. Refresh the results after changes
  to lane binding, buffer ownership, budgets, or scan timing boundaries.
  [Direct lane binding](docs/COMPACT_TYPED_READER_FRONTIER.md#direct-compact-lane-binding-and-scan-local-slabs)
  maps authenticated callbacks to plan slots. Keep published offset ranges
  disjoint across marks and isolate nested scans. The [nested readRows baseline](docs/COMPACT_TYPED_READER_FRONTIER.md#direct-nested-readrows-comparison)
  covers one reader on three layouts. Recheck both ordinary and dense
  parts before generalizing the small median advantage on ordinary 64 marks.
  The [stage profile](docs/COMPACT_TYPED_READER_FRONTIER.md#nested-compact-stage-profile)
  found direct decode on all selected frames. Recheck LZ4 and CityHash128
  first on these layouts. Partial intervals have separate copy controls.
  The [exact-output replay](docs/COMPACT_TYPED_READER_FRONTIER.md#exact-lz4-short-matches)
  improves median read time on these layouts while retaining the 0x22 path.
  Keep the 64-mark tail and dense codec repeat as regression controls.
  Recheck after compiler or workload changes.
  [Disjoint padded decoding](docs/COMPACT_TYPED_READER_FRONTIER.md#disjoint-padded-lz4-decoding)
  relies on a fresh owner and ascending frame order. Keep the extra seven
  bytes private, check each frame and rerun the guard and retained-mark
  tests before changing ownership or parallelizing within one output.
  [Wide LZ4 copies](docs/COMPACT_TYPED_READER_FRONTIER.md#extended-lz4-matches-and-zero-literal-tokens)
  require length ≥ 19 and distance ≥ 16. Keep the zero-literal fast path
  separate. Remeasure the tail and run native x86-64 before claiming Intel gains.
  The [Compact tail replay](docs/COMPACT_TYPED_READER_FRONTIER.md#compact-read-latency-outside-lz4)
  isolates NULL validation, opening a checked descriptor and allocating
  detached output. Keep full 0/1 checks, file budgets and retained marks.
  Recheck the four-mark tail and dense GC overlap before changing lifetimes.
  [Repeated immutable scans](docs/COMPACT_TYPED_READER_FRONTIER.md#reusing-a-compact-mapping)
  may keep a single Unix mapping inside `with_reused_columnar_mmap`.
  Keep the part immutable for the whole block and use one fiber. Recheck
  geometry, budgets and selected checksums on each scan. Compare both
  modes with one open reader before attributing gains to mapping lifetime.
  [Retained mapping path allocations](docs/COMPACT_TYPED_READER_FRONTIER.md#retained-mapping-path-allocations)
  accounted for the extra 18 KiB on 64 marks. Use the image's detached
  path after checking context identity and keep the session's final
  file stamp check. Compare both builds with `--reuse-mapping` and
  `--baseline-reuse-mapping`. Revisit first-read costs separately.
  [Scoped scan storage](docs/COMPACT_TYPED_READER_FRONTIER.md#reusing-decoded-storage-between-scans)
  can be recycled only after the opaque scan expires. Keep ordinary marks
  detached, including across nested scopes and GC. Recheck large direct
  writes to custom IO, late checksum failure, mixed ranges, first read and
  retained capacity when changing slab ownership or the serializer.
  [Scoped descriptor reuse](docs/COMPACT_TYPED_READER_FRONTIER.md#reusing-scoped-mark-descriptors-and-lane-bindings)
  binds adjacent MRK4 lanes to a capped session pool. Clear payloads and
  offsets on every exit. Recheck mixed ranges, budget parity and late
  corruption with both arms in scoped mode. Forced LZ4 alignment showed
  no repeatable gain on the two 64-mark layouts on Apple M2 Max.
  [CityHash128 on Compact frames](docs/COMPACT_TYPED_READER_FRONTIER.md#cityhash128-on-compact-frames)
  checks one long input span before unaligned byte-copy loads. Preserve
  the 16-byte seed displacement, overlapping tail windows and file hash
  chaining. Recheck guard pages, both checksum halves and RowBinary when
  changing loads. Measure the checksum and full read separately. The
  checksum p95 still exceeded ClickHouse on this ARM64 run.
  [Disjoint LZ4 cursors](docs/COMPACT_TYPED_READER_FRONTIER.md#disjoint-lz4-cursors-on-compact-frames)
  require 18 readable bytes, 32 logical output bytes and seven writable
  padding bytes. Keep offsets relative to the produced prefix. Recheck
  extensions, forward overlap, guard pages and late checksum failures
  after loop changes. Compare plain reads and instrumented decode on
  all three layouts. A fixed literal width alone did not accelerate
  the dense layout.
  [Short LZ4 matches](docs/COMPACT_TYPED_READER_FRONTIER.md#short-lz4-match-copies-on-compact-frames)
  use the 32-byte disjoint loop margin for a fixed 18-byte fill only
  at distance one with no literals and no length extension. Check the
  distance first and advance by the logical length. Unconditional
  second-word copies for larger distances regressed all three median
  reads on M2 Max. Recheck the match mix and the paired reader before
  changing the copy width or restoring the token-zero shortcut.
  [Single-byte match extensions](docs/COMPACT_TYPED_READER_FRONTIER.md#keeping-match-extensions-in-the-compact-lz4-loop)
  keep short runs in the pointer loop across lengths 19–273. Check
  literals plus the entire match against logical space before moving
  either cursor. Return a 255 extension to the checked parser. On dense
  ARM64 frames, preloading the next short packet regressed reads.
  Inspect the compiled load and count interruptions before trying
  lookahead again. Recheck the 18-byte input boundary and padding.
- [Compact RowBinary numeric runs](docs/COMPACT_TYPED_READER_FRONTIER.md#rowbinary-numeric-runs-on-compact-arrays)
  bind validated lanes once per write. Only flattened numeric and
  nullable numeric fields sharing one child coordinate can bypass
  the inner opcode loop. Preserve the original body for programs
  over 64 instructions. Recheck 64/65 instructions, empty arrays,
  NULL placement, reentrant sinks, failures and native byte equality
  when changing the planner or lane lifetime. Compare write and total
  latency separately against `248f5d9` and the pinned C++ reader.
- [Grouped RowBinary writes](docs/COMPACT_TYPED_READER_FRONTIER.md#reserving-rowbinary-output-for-numeric-groups)
  bound each group by the remaining space divided by the maximum
  element width. Commit only bytes emitted. Keep a checked tail for
  NULLs that fit without their payload. Recheck unaligned, exact and
  one-byte-short destinations, IO reentry and byte equality across marks.
  Compare both sinks on the same build to isolate the cost of copying.

## Compact event scan follow-ups

- An explicit Compact event snapshot shares one admitted MRK4 context and
  owns compressed bytes authenticated against the manifest. Admit complete
  LZ4 or ZSTD frames, charge the retained image to the mark workspace limit,
  reset per-scan credits, and verify touched checksums before callback
  delivery. Keys and event slices are callback-scoped. The
  [snapshot replay](docs/COMPACT_JSON_SCAN_BENCHMARK.md#owned-snapshot-for-compact-event-views)
  reports fresh admission and repeated scans separately. Refresh it after
  changing admission, selected frame bounds, callback lifetime, or timers.

- An admitted event snapshot can retain one decoded event frame per mark
  within its frame, cache, and total mark workspace limits. A hit verifies
  the compressed bytes against the first checked decode's fingerprint and
  keeps the normal charges and callback order. Warm p50 fell by 37.5% on
  32 marks and 36.8% on the independent 64-mark layout. The
  [decoded frame replay](docs/COMPACT_JSON_SCAN_BENCHMARK.md#decoded-frame-reuse-within-a-compact-event-snapshot)
  includes oversized-frame fallback, a resealed late-frame probe, and
  cold and warm native controls. Refresh it after changing the codec,
  owning buffers, mark workspace accounting, or comparator cache settings.

- The exact Compact MRK4 event view binds four slots at admission and
  borrows their detached read-only slices directly. The
  [paired replay](docs/COMPACT_JSON_SCAN_BENCHMARK.md#direct-authenticated-lanes-for-compact-event-views)
  falls from 1.010/1.268 to 0.438/0.691 ms at 64 marks after capture.
  A separate cache-hit control puts this route at 0.408/0.648 ms
  against ClickHouse 26.12.1.1535 four-reader SQL at 0.723/0.827 ms.
  Keep lane extent, admission, and charge order even when their generic
  stream containers are absent. The physical window keeps slices valid
  through nested scans and GC until the callback expires. Refresh the 2,008
  differential outcomes and timing after changing lane binding, workspace
  accounting, or ownership.

- A fresh scalar Compact read can retain one descriptor when its range
  exactly covers a complete LZ4 or ZSTD frame. Check and charge every live
  header before authenticating the selected frame. Preserve fresh opens,
  first-error order, and the full-index fallback. The
  [paired live replay](docs/COMPACT_JSON_SCAN_BENCHMARK.md#fresh-compact-scalar-reads-with-one-full-frame-descriptor)
  improves 64-mark p50/p95 by 10.4%/9.9% with 29.0% fewer Boehm bytes.
  Refresh the same-size geometry and competing late-header controls after
  changing transport admission, header validation, or frame ownership.

- The exact Compact event batch stores its key slice and event view inline.
  Boehm allocated about 9.1% fewer bytes per 32-mark scan in both default
  replays. GC changed between campaigns and the equal-heap diagnostic had
  nearly identical p50 with zero timed collections in either Crystal arm.
  The [inline event replay](docs/COMPACT_JSON_SCAN_BENCHMARK.md#inline-batch-for-the-compact-event-pair)
  records the 26.12.1.1482 comparison and the late-checksum and lifetime checks.
  Refresh after changing the carrier, GC configuration, or delivery lifetime.

- `scan_typed_event_views` traverses authenticated detached lanes for one
  ordinary Compact MRK4 part with separate String sizes. It emits one mark
  per callback and keeps `scan_typed` as the owned API. On the pinned
  32-mark part, scan and RowBinary p50/p95 fell from 3.386/4.004 to
  2.287/2.675 ms and Boehm bytes fell 49.3%. ClickHouse 26.12.1.1462
  buffered SQL took 1.456/1.758 ms on one reader and 1.128/1.445 ms on four.
  Preserve checksum, workspace and traversal admission before delivery,
  whole-mark order, and detached lifetime across nested scans. Refresh the
  [integrated comparison](docs/COMPACT_JSON_SCAN_BENCHMARK.md#public-compact-event-view-scan)
  after changing scan ownership, transport, granularity, or the pinned oracle.

- At `efcbe61`, the exact Compact MRK4 `id, events` scan coalesces adjacent
  checked event lanes into one backing buffer. The repeated 8,192-row
  comparison reached 1.340 / 1.450 ms p50/p95 at one Crystal worker and
  allocated 15.2% fewer Boehm bytes. The
  [event scan backlog](docs/PERFORMANCE_BACKLOG.md#compact-event-scan-work)
  records the later shared mapping, borrowed output, and remaining dense
  transport cost.

- The Compact mark index stores cumulative row boundaries. On dense MRK4
  UInt64 and nullable-array scans over live files, the serial reader checks every
  live frame header twice per selected mark. The parallel reader checks
  geometry once and checks the source stamp per decoded mark and emitted
  batch. In the [26.12.1.1439 fixed-row replay](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#live-nullable-pair-replay-on-clickhouse-26121439),
  source checks and whole-index passes took 0.91 ms and 0.49 ms at
  one worker on 256 marks. The four-worker geometry cache prototype
  increased allocation and latency on that part. Refresh after changing
  source lifetime, frame validation, transport budgets, or batch delivery.
- A shared APFS mapping changed a live frame header without changing the
  observed file identity, size, mtime, or ctime. See the
  [retained frame validation checks](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#precomputed-method-validation-for-retained-frame-descriptors)
  before changing either live geometry pass in a scan.

## Ordered parallel typed part scans

- Exact-output LZ4 can specialize token `0x22` inside its existing fast-loop
  bounds. Copy the two literals before reading the distance, then copy
  exactly six disjoint bytes at distance six or more. Keep repeated-copy
  semantics below six. The [paired live replay](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#exact-lz4-token-for-two-literals-and-a-six-byte-match)
  cuts raw decoder p50 by 35.6% and 256-mark live p50 by 8.7% and 4.1%
  at one and four workers. Refresh mixed-token, alias, and malformed-input
  controls after any changes to the fast-loop bounds or copy ordering.

- The exact Compact MRK4 UInt64 and nullable-array snapshot hashes its owned
  compressed bytes against the admitted manifest, checks frame geometry at
  capture, and verifies the checksum of each touched frame on every scan.
  Snapshot callbacks may span four marks. Workers keep the key slab through
  the last callback, and a retained payload row keeps its owner. On the
  repeated 256-mark replay, the one-worker snapshot p50 was 0.878–0.886 ms
  and the four-worker p50 was 1.058–1.083 ms. Refresh the
  [snapshot integrity and replay checks](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#compact-nullable-pair-snapshot-and-grouped-batches)
  after changes to capture, transport budgets, or group buffer lifetimes.
- The exact snapshot can use private worker budgets once its captured MRK4
  grid proves the whole scan fits the shared transport limits and workspace.
  On 256 marks with four workers, p50 fell by 11% in two balanced runs.
  Sending two groups per acknowledgement raised p50 in its own experiment.
  Refresh the [transport accounting replay](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#worker-local-transport-accounting-experiment)
  after changes to charged calls, the slot profile, or codecs.
- The typed part reader and offline catalog assign ordinary Wide and Compact
  marks to isolated workers. The caller sees the serial order and coordinates.
  Workers wait for acknowledgements before reusing borrowed buffers.
  The exact Compact UInt64 and nullable-array pair acknowledges a bounded
  group after its last callback. Live Compact workers share one transport budget
  per part. Refresh the [grouped handoff checks and measurements](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#grouped-compact-nullable-array-handoffs)
  after changing group width, workspace limits, or callback ownership.
- The same exact Compact pair delivers its key slice and retained nullable
  view directly in the batch. On the 256-mark MRK4 part, four-worker scan
  and RowBinary p50/p95 fell from 4.338/5.559 to 3.358/4.854 ms, with
  29.8% fewer bytes allocated by Boehm. Refresh the
  [direct-batch comparison and guards](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#direct-compact-nullable-array-callback-batches)
  after changing batch carriers, mark geometry, callback ownership, or the
  pinned fixture.
- The exact MRK4 nullable-array decoder binds its three callbacks at
  admission and retains their authenticated slices directly. Frame-header
  validation reads both size fields together and still visits every header.
  Against `c4503a7`, the 256-mark four-worker scan and RowBinary reached
  1.461/1.795 ms p50/p95 with 53.8% fewer Boehm bytes. With admission the
  same run took 1.904/2.278 ms. ClickHouse 26.11 with its default
  `ReadPoolInOrder` took 1.081/1.202 ms with four readers. Refresh the
  [fixed-lane comparison and guards](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#fixed-lane-compact-nullable-array-decoding)
  after changes to bound lane names, codec or transport budgets, decoded
  buffer ownership, scan timing, or the native fixture.
- Reusing the parallel MRK4 nullable-array pair's per-mark workspace
  bounds saved 4.2% of Boehm bytes on 256 marks with four workers. The
  latency gain did not repeat. Revisit the
  [bounds-plan experiment](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#compact-nullable-array-bounds-experiment)
  after changes to lane validation, workspace accounting, or scan admission.
- A Compact frame-geometry pass reserves its known header-record charge
  once when capacity permits. Header validation runs outside the budget
  mutex, and an interrupted pass returns only its unvisited credits.
  Dense grids still repeat full header validation. Refresh the
  [contention and worker measurements](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#batching-compact-frame-record-charges)
  after changing budget reservations, geometry, or worker ownership.
- The native-backed comparison pins `main` at `09d3d95` and ClickHouse at
  `26.10.1.1201`. The Compact pilot exposed cumulative file-byte and single-mark
  materialization limits before timing. The admitted workload has 16 marks of
  8,192 rows and verifies the full RowBinary sequence plus every timed reduction.
  Refresh after reader admission, transport budgets, mark decoding, worker
  scheduling, timing boundaries, or native pin changes. See the
  [parallel scan contract and measurements](docs/PARALLEL_TYPED_SCAN_FRONTIER.md).
- For Compact scans of ordinary exact `UInt64` columns on little-endian
  hosts, each worker reuses one aligned slab after the final callback for a
  mark. Complete LZ4 and ZSTD frames decode into typed storage after checksum
  verification. Refresh the [slab comparison and Boehm counters](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#reusing-compact-decode-storage)
  after changing frame transport, slab lifetime, or the callback handshake.
- A Compact typed scan with one root `LowCardinality(String)` column and
  optional ordinary `UInt64` companions can retain one validated dictionary
  and packed-index plan per part within the working-memory bound. The plan
  retains each granule's own dictionary and authenticates the complete grid
  before delivery. On the 16-mark native MRK4 fixture, scan plus RowBinary
  p50 fell from 21.616 to 3.354 ms and Boehm allocation fell 93.9%. Including
  admission, the Crystal p50 was 4.587 ms versus 2.004 ms for the ClickHouse
  26.11.1.2919 query. See the [matched comparison and guards](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#compact-lowcardinalitystring-dictionary-reuse).
  Refresh after changing dictionary or index ownership, checksums, source
  lifetime, the fixture, or the timing boundaries.
- On that same part, a scratch four-worker scan sharing one checked plan
  lowered scan and RowBinary p50/p95 by 8.5% and 5.0%. At four workers it
  took 3.089/3.467 ms versus 1.723/1.996 ms for the ClickHouse query. Plan
  preparation took 0.777/0.877 ms and accounted for 64.8% of median scan
  allocation. At `0a315f4` the public four-worker scan rejected this
  selection. See the [worker-scaling measurements](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#compact-lowcardinalitystring-worker-scaling)
  for the measurement boundaries, allocator scopes, and integrity checks.
- Compact root `LowCardinality(String)` plans borrow key slices from the
  owned normalized index lane. Only keys referenced by a selected mark become
  Strings. Frame checksums, byte-wise dictionary identity and ID validation
  cover the entire mark grid before the first callback. On the same native
  MRK4 part, one-worker full-scan p50/p95 fell 15.1%/8.2%. First-mark
  p50/p95 fell 33.3%/40.0% and median allocation fell 34.7%. See the
  [lazy materialization comparison](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#lazy-compact-lowcardinality-key-materialization).
  Refresh after changing lane ownership, selected-mark output, workspace
  accounting, or the integrity checks.
- A Compact scan of one root `LowCardinality(String)` with ordinary `UInt64`
  companions shares the admitted physical context and lazily opens one
  scan-owned mapping for the numeric marks. The opened descriptor must match
  the validated LowCardinality source. Each touched numeric frame still
  passes its checksum. On the same native MRK4 part, public one-worker
  admission, scan and RowBinary p50/p95 fell from 4.045/4.600 to 2.405/2.701
  ms, versus 1.936/2.623 ms for ClickHouse. With the same scratch
  four-worker adapter in both builds, those times fell from 4.254/7.534 to
  1.945/3.316 ms, versus 1.836/2.762 ms for ClickHouse. The
  [mapping comparison and source guards](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#reusing-the-compact-uint64-mapping-beside-lowcardinalitystring)
  record timer boundaries and refresh conditions.
- The public parallel scan shares one checked LowCardinality plan per
  ordinary Compact MRK3 or MRK4 part and uses private worker decode storage.
  On the native 16-mark MRK4 fixture, four workers reduced Crystal
  admission, scan and RowBinary p50 by 16% and p95 by 11–15% across two
  interleaves. Total p50/p95 were 1.41×/1.35× ClickHouse 26.11.1.2919
  server time with the same checksummed RowBinary workload. See the
  [public scan comparison and guards](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#public-compact-lowcardinalitystring-parallel-scan).
- Repeated public Compact LowCardinality scans can keep the same
  `TypedPartTable` and borrow its admitted mark and frame indexes. The scan
  checks current mapped headers and selected frame checksums and starts with
  the original admission charges in its transport budget. The dictionary
  plan and its decoded bytes live within the scan. See the
  [retained reader checks and comparison](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#reusing-an-admitted-compact-reader).
- A scoped Compact LowCardinality mapping session lazily shares one read-only
  `data.bin` mapping per sealed part across sequential scans. The session
  pins the source and rechecks geometry and selected checksums. On the same
  16-mark MRK4 part, four-worker scan and RowBinary p50/p95 were 0.985/1.082
  ms versus 1.270/1.379 ms on `cab56f0` and 1.049/1.197 ms for ClickHouse
  26.11.1.2919 server SQL and RowBinary. See the
  [mapping lifetime and measurements](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#retaining-compact-lowcardinality-data-mappings).
- Compact physical windows take ownership of fresh checked range buffers.
  Ordinary normalization reads the protected rosters. Public snapshots
  still detach. On the same native LowCardinality part, the `9ce30ff`
  transfer and roster change removed about 232 KiB of median Boehm allocation
  per scan and lowered four-worker p50/p95 by 18.7%/5.2%.
  Window transfer alone raised one-worker p95 by 19.9% and shifted the
  observed collection cadence. Refresh the
  [copy and tail comparison](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#transferring-compact-physical-window-buffers)
  when window ownership, the cursor, or the collector changes.
- Ordinary Compact BinaryBulk cursors borrow complete MRK3 and MRK4
  payloads through read-only slices and normalize into owned lanes.
  Public cursor reads and sparse captures keep their isolation. On the
  pinned native LowCardinality MRK4 part, cursor borrowing saved about
  42 KiB of median Boehm allocation per scan with one and four workers.
  Four-worker p50 fell 2.1% and pooled p95 stayed within 0.1%. Refresh the
  [cursor comparison](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#borrowing-compact-window-payloads-during-normalization)
  after changes to the ownership, checks, fixture, allocator, or timers.
- Ordinary Wide scans of direct primitive numeric columns share the admitted
  part metadata and selected `.mrk2` indexes across workers. Worker decode
  state is local. Refresh the [direct reader comparison](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#wide-shared-admission-comparison)
  after changing Wide admission, mark indexing, worker scheduling, or the
  benchmark's checksum and timing boundaries.
- Ordinary direct Wide UInt64 batches borrow a bounded window of a decoded
  mark. Repeated public scans lease up to four cached workspaces, and each
  idle slot holds at most 512 KiB of buffer payload. Refresh the
  [public allocation comparison](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#allocations-in-repeated-public-wide-uint64-scans)
  after changing batch storage, the callback handshake, worker or mapping
  lifetime, the retention bound, or the Crystal runtime.
- Ordinary direct Wide UInt64 scans requesting two to four workers can
  lease a process-wide group of contexts and channels. The group is returned
  after all dispatched jobs release scan resources. A nested or concurrent
  scan uses its own workers while the group is busy. Refresh the
  [public worker reuse comparison](docs/PARALLEL_TYPED_SCAN_FRONTIER.md#worker-reuse-in-repeated-public-wide-uint64-scans)
  after changing the worker lifecycle, channel handshake, scan preparation,
  or the Crystal runtime.
- Compact Advanced root JSON scans can borrow sparse path columns and
  dense UInt64 companion slices after complete part admission. SharedData
  appends Copy values by bound column ordinal and verifies every populated
  cell and gap against per-path Data. The scan authenticates the source before
  each callback and reuses the worker's output when the callback returns.
  The pinned native full-document MRK4 reader gets SharedData values from
  Copy. The matched Crystal comparison measures leaf allocation changes
  with Copy/Data and source checks in both builds. See the
  [allocation comparison](docs/COMPACT_JSON_SCAN_BENCHMARK.md#shared-empty-child-storage-results).
  Refresh the [retained readRows comparison](docs/COMPACT_JSON_SCAN_BENCHMARK.md#direct-shareddata-columnar-results)
  after changing the output lifetime, source checks, JSON or SharedData
  decode, worker schedule, allocator, or native pin.
- At `87bf8da`, four-worker decode stacks on the two 8,192-row Compact
  Advanced JSON fixtures frequently waited on the Boehm allocation lock.
  On overflow, rebuilding Dynamic substream names in
  `BinaryBulkDecoder.child_path` accounted for over half of sampled allocator
  mutex waits outside collection.
  The [stage and stack profile](docs/COMPACT_JSON_SCAN_BENCHMARK.md#crystal-diagnostics)
  keeps the Copy/Data checks, source validation, and RowBinary oracle in scope.
  Refresh it after changing substream binding, value ownership, or Boehm.
- Dynamic discriminator and scalar arm cursors bind per mark and retain the
  previous per-use budget charges. On the overflow fixture, read allocation
  fell 27.6% and median read time fell 24.5% and 35.6% for one and four
  workers against `2dee2ae`. Four workers took 1.93× the one-worker median.
  Refresh after changing cursor lifetime, role planning, decode accounting,
  output lifetime, or the allocator. See the
  [matched measurements and guards](docs/COMPACT_JSON_SCAN_BENCHMARK.md#dynamic-substream-binding-results).
- On the same overflow part at `d0f23a3`, four-worker Copy decode had a
  median of 18.437 ms on the slowest worker and Data had a median of
  7.620 ms. Boehm mutex waits accounted for 6,782 of 9,974 sampled decode
  stacks, with 6,625 under `GC_generic_malloc_many`. The visible Copy value
  decoder accounted for 3,213 waits. The
  [overflow profile](docs/COMPACT_JSON_SCAN_BENCHMARK.md#overflow-profile-after-dynamic-binding)
  records the one-mark control and checksum, Copy/Data, and RowBinary guards.
  Refresh after changing value materialization, decoder allocation, worker
  scheduling, or Boehm.
- Compact Advanced SharedData keeps primitive Copy `String` payloads in
  read-only slices of prepared lanes and compares them with per-path Data
  before delivery. The callback borrows the slice and `value_at` and
  `snapshot` retain owned values. On the same overflow part, median read
  allocation fell 24.7% against `e2571d1` and read p50 fell 24.1% and 26.2%
  at one and four workers. Four workers still took 1.84 times the
  one-worker read median in the retained probe. Refresh the
  [Copy slice comparison](docs/COMPACT_JSON_SCAN_BENCHMARK.md#shareddata-copy-string-slices)
  after changing Copy ownership, cell accounting, verification, worker
  delivery, or the allocator.
- At `05ee0c7`, on the same overflow part, four-worker Copy decode p50
  was 0.306 ms on the slowest worker. Ordinary decode and Data decode
  took 18.111 and 13.168 ms. Boehm mutex waits accounted for 3,351 of
  4,970 sampled decode stacks, with 3,098 under `GC_generic_malloc_many`.
  Visible Data decode frames accounted for 1,568 waits. Refresh the
  [post-slice profile](docs/COMPACT_JSON_SCAN_BENCHMARK.md#overflow-profile-after-copy-string-slices)
  after changes to Data ownership, ordinary decode, worker scheduling, or Boehm.
- Compact columnar SharedData verifies exact Dynamic `String` Data values
  as read-only slices of the normalized lanes before delivering each batch.
  On the same overflow part against `05ee0c7`, read allocations fell 20.6%
  and read p95 fell 3.7% at one worker and 30.3% at four. The four-worker read
  median is 1.38× the one-worker median. At four workers, 3,184 of the 3,283
  remaining sampled Boehm mutex waits were in free-list refill. Refresh the
  [matched Data-slice comparison](docs/COMPACT_JSON_SCAN_BENCHMARK.md#shareddata-data-string-slices)
  after changing Data ownership, decoder budgets, worker scheduling, or Boehm.
- Declared Compact JSON `Nullable(UInt32)` paths expose borrowed value
  and byte NULL slices for each callback window. On the same overflow
  part against `04b421f`, read p95 fell 12.3% at one worker and 14.8%
  at four. Median Boehm read allocation fell 10.8%. At four workers,
  2,440 of the 2,534 remaining mutex samples were in free-list refill.
  Refresh the [matched rank comparison](docs/COMPACT_JSON_SCAN_BENCHMARK.md#declared-nullableuint32-slices)
  after changes to declared path ownership, decoder budgets, worker
  scheduling, or Boehm.
- Ordinary scalar bulk decoders bind lane cursors per mark and reuse
  validated Bool descriptors and canonical payload bytes. On the same
  overflow part against `76e0f24`, median read allocations fell 15.8% and
  four-worker read p95 fell 38.8%. Four-worker decode waits in sampled
  Boehm mutex stacks fell from 2,633 to 1,315 for the same scan count.
  Materialized `BinaryValue` cells dominate the remaining wait stacks.
  Refresh the [matched scalar comparison](docs/COMPACT_JSON_SCAN_BENCHMARK.md#ordinary-scalar-cursors-and-bool-storage)
  after changes to scalar ownership, lane binding, worker scheduling, or Boehm.
- A single regular MRK4 Advanced root JSON part can filter on one direct
  UInt64 column before reading JSON. The ordered callback borrows selected
  full marks and their matching row indexes. Its source receipt authenticates
  every predicate frame, including keys of skipped marks, and the selected
  JSON frames. The pinned overflow part inflates four key frames plus three
  frames per selected JSON mark. Refresh the
  [filter-first comparison](docs/COMPACT_JSON_SCAN_BENCHMARK.md#filter-first-advanced-root-json-scan)
  after changes to mark selection, frame boundaries, source receipts, worker
  delivery, or the ClickHouse fixture pin.
- Compact Advanced JSON can pack a selected mark into matching rows with
  `scan_compact_json_filtered_rows`. Its borrowed offsets still address the
  physical mark. SharedData Copy and Data must agree for rejected rows before
  publishing the batch. On the pinned overflow part, retaining one row in
  four keeps all four marks and their 16 key and JSON LZ4 frames. The masked
  decoder builds a Copy reference ledger for every source row in these marks.
  Refresh the [paired timing and stage measurements](docs/COMPACT_JSON_SCAN_BENCHMARK.md#stage-costs-of-packing-selected-json-rows)
  after changes to the selected decoder, workspace, validation, or fixture.
- At `168760c`, keeping one row in four with the masked decoder raised
  four-worker overflow read time by 1.095 ms at paired stock p50. A
  separate Boehm callback run measured a 0.302 ms increase in full GC
  pauses and a 0.636 ms increase in read time outside those pauses.
  System Trace identifies native runnable intervals and allocator mutex
  blocks, with substantial trace overhead.
  Refresh the [GC and scheduler comparison](docs/COMPACT_JSON_SCAN_BENCHMARK.md#gc-and-worker-scheduling-during-row-selection)
  after changes to row selection, worker scheduling, allocation, or Boehm.
- Declared `String` paths in Compact Advanced root JSON borrow validated
  read-only spans from the prepared mark through columnar delivery.
  Snapshots materialize owned values. On the pinned overflow part, read
  allocation fell by a paired median of 1.31 MiB in mark-only and masked
  scans at both worker counts. Four-worker mark-only latency varied across
  runs. Refresh the [declared String comparison](docs/COMPACT_JSON_SCAN_BENCHMARK.md#declared-string-slices-in-filtered-scans)
  after changes to String ownership, workspace, scan scheduling, or Boehm.
- A Bool-only ordinary Dynamic path with zero SharedVariant rows in the
  selected marks can use inline columnar cells. Public access and snapshots
  materialize independent values. The pinned overflow scan allocated about
  1.25 MiB less at both worker counts. Refresh the [inline Bool comparison](docs/COMPACT_JSON_SCAN_BENCHMARK.md#inline-dynamic-bool-cells-in-filtered-compact-json)
  after changes to Dynamic mark dispatch, cell ownership, or Boehm.
- A one-mark Dynamic path with only an ordinary `String` arm borrows read-only
  spans when SharedVariant is empty. String lane validation and accounting include
  rejected rows. On the pinned overflow part this removed another 2.69 MiB of
  read allocation per scan and brought the RowBinary median within 2.4% of
  ClickHouse Server in the longer confirmation. Refresh the [Dynamic String comparison](docs/COMPACT_JSON_SCAN_BENCHMARK.md#ordinary-dynamic-string-slices-in-filtered-compact-json)
  after changes to String arm dispatch, source mapping, workspace, or Boehm.
- A complete Compact JSON mark with ordinary `String` and `Int64` Dynamic
  arms and an empty SharedVariant lane can borrow String spans and retain
  Int64 inline. The decoder validates both lanes before emitting any cells
  for that path. On the pinned overflow part this lowered lazy masked worker
  allocation calls from 19,926 to 3,546 per warmed scan at both worker counts.
  Four-worker scheduler-blocked allocator wait p50 fell from 1.230 to 0.028 ms
  of summed worker time. Refresh the [mixed Dynamic comparison](docs/COMPACT_JSON_SCAN_BENCHMARK.md#compact-json-mixed-dynamic-scalar-lanes)
  after changes to lane dispatch, column ownership, or Boehm.
- The bulk decoder can use the complete role roster for ordinary traversal
  when the two role counts match. LowCardinality dictionary and index lanes
  are the only omissions from the ordinary roster. Dynamic discriminator
  decoding transfers its fresh rank array to the mark schedule while
  preserving detached public snapshots and independent per-mark arm offsets.
  The pinned lazy overflow scan reduced mark allocations from 3,546 to
  3,130 calls and saved 535,544 requested bytes at both worker counts.
  Refresh the [allocation comparison](docs/COMPACT_JSON_SCAN_BENCHMARK.md#bulk-role-rosters-and-dynamic-ranks-in-compact-json-mark-decoding)
  after changes to either role roster, schedule ownership, or Boehm.

## LowCardinality(String) keys in typed JSON Maps — W303

- Compact JSON static typed lanes use granule-local LowCardinality
  dictionaries in the index records. Wide keeps part-wide dictionaries.
  A native `CHECK TABLE` can succeed before a Compact query rejects a
  wrongly encoded index stream. Compare ordered RowBinary after attach.
- Wide and one-bucket Compact MAP with MRK3/MRK4 match ClickHouse
  26.11.1.2919 for `Map(LowCardinality(String), UInt64)` in a direct typed
  JSON path. MRK3 derives key and value extents from the sum of Map sizes
  and rejects a mismatched index row count before yielding. Refresh the
  [native and corruption checks](docs/OBJECT_DECLARED_LOW_CARDINALITY_FRONTIER.md#w303-qualification)
  after changing the callback schedule, mark geometry or dictionary policy.

## Parent row offsets in ordered projections — W302

- A virtual `_part_offset` in `SELECT key, _part_offset ORDER BY key`
  is written as `_parent_part_offset UInt64` in the child. Validate it
  against the transformed parent's row order and the child key before
  staging. Equal keys can have different offset tie orders. A physical
  `_part_offset` column retains its ordinary behavior.
- ClickHouse 26.11.1.2919 attached and checked all four parent/child
  layouts. The covering query read the child and the parent-only payload
  query used the projection during its parent read. Refresh the
  [native witnesses](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#w302-qualification)
  after changes to offset semantics, schemas, or mark grids.

## Compressed Compact aggregate projection indexes — W301

- Compact MRK4 aggregate callbacks opt into `primary.cidx` through
  `compress_primary_key: true`. Both parent layouts can publish a child
  with `data.mrk4` or `data.cmrk4`. Staging and readback share the
  parent operation budgets.
- State and key-only catalog reads check both index hashes and match every
  mark-start and terminal tuple against authenticated Compact key spans
  before callbacks, including at EOF.
- ClickHouse 26.10.1.1201 attached and checked the four cells in Debug
  and Release. Native decoding matched stock and generated index tuples
  to the actual Compact key streams. Refresh after changes to index
  framing, checksum binding, the Compact key or mark grid, schema
  binding, staged publication, typed admission, or the native pin.
  See the [compressed Compact index profile](docs/PROJECTION_PUBLICATION_FRONTIER.md#compressed-compact-aggregate-projection-indexes-w301)
  and [evidence](.landmark/evidence/materialized-view-aggregate-projection-w301.json).

## Compressed Wide aggregate projection indexes — W300

- Wide aggregate projection callbacks independently opt into `primary.cidx`
  through `compress_primary_key: true`. Both parent layouts share the
  staged index writer and operation budgets. One index representation is
  bound to the child by its manifest. The compressed entry records physical
  and decoded sizes and hashes.
- The offline reader checks each UInt64 key lane's mark spans and compares
  every mark-start tuple and the final key tuple before the first callback.
- ClickHouse 26.10.1.1201 attached and checked both parent layouts with
  both mark formats in Debug and Release. Its compressor decoded stock
  ZSTD and generated LZ4 indexes to the same scheduled key tuples.
  Refresh after changes to index framing, checksums, key or mark grids,
  schema binding, publication, typed admission, or the ClickHouse pin.
  See the [compressed index profile](docs/PROJECTION_PUBLICATION_FRONTIER.md#compressed-wide-aggregate-projection-indexes-w300)
  and [evidence](.landmark/evidence/materialized-view-aggregate-projection-w300.json).

## Compressed Wide aggregate projection marks — W299

- A Wide aggregate child independently opts into `.cmrk2` through
  `compress_marks: true`. Both parent layouts use the staged Wide writer
  and share its operation budgets. Each compressed sidecar records both
  its physical and decoded checksums. The typed reader checks hidden key
  and selected state spans over the full granule grid.
- ClickHouse 26.10.1.1201 attached and checked both parent layouts in
  Debug and Release. Crystal reopened stock ZSTD and generated LZ4
  children. Their state bytes and raw compound indexes matched. Refresh
  after changes to mark framing, checksum binding, key or state grids,
  publication, typed admission, or the native pin. See the
  [compressed mark profile](docs/PROJECTION_PUBLICATION_FRONTIER.md#compressed-wide-aggregate-projection-marks-w299)
  and [evidence](.landmark/evidence/materialized-view-aggregate-projection-w299.json).

## Ordered UInt64 group keys in aggregate projections — W298

- The callback supplies ordered UInt64 columns through either
  `precomputed_aggregate` constructor. Both layouts write keys in
  GROUP BY order and compare every staged index tuple with the key
  data. Compact typed scans check hidden key spans and raw index shape
  before yielding a row window.
- ClickHouse attached and checked all four Wide/Compact parent and child
  pairings. Extending the tested Wide child prefix with a fourth key
  reduced selection from two of seven granules to one. Refresh after
  changes to DDL binding, primary indexes, state serialization, marks,
  publication, typed scans, or the native pin. See the
  [ordered-key profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#ordered-uint64-group-keys-in-aggregate-projections-w298)
  and [evidence](.landmark/evidence/materialized-view-aggregate-projection-w298.json).

## Two UInt64 group keys in a Compact aggregate projection — W297

- Both parent layouts publish Compact MRK4 children with lexicographically
  ordered pairs of UInt64 keys in GROUP BY order. Each child reuses the
  existing aggregate state and compound index writers. The index records
  the first key pair at each mark and the final row's pair at the terminal
  mark. A typed state scan checks both key callback spans before yielding.
- ClickHouse matched the stock key and state bytes and selected one of five
  granules with the tested interior two-key predicates and two with leading
  keys or boundary pairs. Crystal reopened both attachments. Refresh after
  changes to DDL binding, index and state serialization, Compact marks,
  publication, typed admission, or the native pin. See the
  [Compact two-key profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#two-uint64-group-keys-in-a-compact-aggregate-projection-w297)
  and [evidence](.landmark/evidence/materialized-view-aggregate-projection-w297.json).

## Compact UInt64 aggregate projection publication from a transform — W296

- Both parent writers publish a Compact MRK4 child with one plain UInt64
  group key and caller-computed Sum, Min, Max, and Count states. The child
  stores states in SELECT order using the existing Wide aggregate codec.
- Typed aggregate reads preflight the hidden key and fixed-width state
  spans in every data mark. Mixed Wide and Compact selections compare the
  hidden group key names. Selected extrema also validate the presence byte.
- ClickHouse attached and checked both parent layouts, matched the stock
  state bytes and primary indexes, and selected one of three child
  granules for the tested key filter. Crystal reopened both attachments
  for full and cross-mark scans. Refresh after changes to DDL binding,
  state serialization, Compact marks, publication, typed admission,
  or the ClickHouse pin. See the
  [Compact aggregate profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#compact-uint64-aggregate-projection-publication-from-a-transform-w296)
  and [evidence](.landmark/evidence/materialized-view-aggregate-projection-w296.json).

## Compact Count projection publication from a transform — W295

- The callback supplies one strictly ascending UInt64 group key and positive
  Count states through `CompactPartProjection.precomputed_count`. Both parent
  writers use the same staged Compact MRK4 child writer after validating the
  Count total against the parent row count. The physical state callback is
  `count%28%29`, and BinaryBulk owns its canonical VarUInt encoding.
- A typed Count scan checks the hidden key's callback and exact byte width
  in every data mark before yielding a window. The mixed-layout reader
  checks the ordered hidden key names across the selected children.
- Both parent layouts passed native ATTACH, CHECK, exact index and state
  reads, forced projection queries, and offline full and window scans.
  The key filter read one of three child granules for each tested pair.
  Refresh after changes to DDL binding, Count encoding, Compact marks,
  publication, typed admission, or the ClickHouse pin. See the
  [Compact Count profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#compact-count-projection-publication-from-a-transform-w295)
  and [evidence](.landmark/evidence/materialized-view-aggregate-projection-w295.json).

## Two UInt64 group keys in an aggregate projection — W294

- Both writers stage a Wide aggregate child with its parent. The child
  stores keys in GROUP BY order, followed by states in SELECT aggregate
  order. The compound `primary.idx` contains each mark's first pair and
  the final pair. A typed Count scan checks declarations, file sizes, and
  mark grids for both key lanes even when it selects only the state.
- Both tested parent layouts passed native ATTACH, CHECK, literal index
  and state comparisons, and offline full and window reads. In each key
  order, ClickHouse read two of four granules with the leading key and
  one of four with both keys. Refresh after changes to DDL binding,
  index or state serialization, publication or typed admission, or the
  ClickHouse pin. See the
  [W294 profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#two-uint64-group-keys-in-an-aggregate-projection-w294)
  and [evidence](.landmark/evidence/materialized-view-aggregate-projection-w294.json).

## UInt64 Min and Max projection publication from a materialized-view transform — W293

- A caller supplies sorted UInt64 group keys and a state for each selected
  aggregate in SELECT aggregate order. The existing aggregate codec stores
  a present UInt64 extremum as `01` followed by eight little-endian bytes.
  The writer publishes the Wide child together with its Wide or Compact
  parent and checks the Count total whenever Count is present.
- Debug and Release each passed 168 affected examples. ClickHouse
  26.10.1.1201 attached and checked both parent layouts and read the exact
  states and grouped results with `by_group` forced. Crystal reopened both
  pairs and read through a child mark boundary. Refresh
  after changes to DDL binding, the state codec, part publication or layout,
  or the native pin. See the
  [W293 profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#uint64-min-and-max-projection-publication-from-a-transform-w293)
  and [evidence](.landmark/evidence/materialized-view-aggregate-projection-w293.json).

## UInt64 Sum projection publication from a materialized-view transform — W292

- One plain UInt64 group key admits one `sum(value)` over a plain UInt64
  column and an optional `count()`. The callback supplies the states in
  SELECT aggregate order through `WidePartProjection.precomputed_aggregate`.
  The key leads the physical schema, and the Sum state is a little-endian
  UInt64 with wraparound. A Wide child is staged and published with its
  Wide or Compact parent.
- Debug and Release each passed 132 affected examples. Both native pairs
  with Count and Sum passed ATTACH, CHECK, exact states, forced
  `by_group` reads, and offline full and cross-mark reads. Repeat these
  checks after changes to DDL binding, state serialization, part layout,
  or the native pin. See the
  [W292 profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#uint64-sum-projection-publication-from-a-transform-w292)
  and [evidence](.landmark/evidence/materialized-view-aggregate-projection-w292.json).

## Count projection publication from a materialized-view transform — W291

- The callback supplies sorted UInt64 group keys and positive counts through
  `WidePartProjection.precomputed_count`. The catalog binds the child to
  one `GROUP BY` key and `count()` in the target DDL. The physical state
  column is `count() AggregateFunction(count)` even when the SQL uses an alias.
  The existing writer checks the count total against the parent row count
  and publishes the Wide child with its Wide or Compact parent.
- Debug and Release each passed 115 affected examples. Both native pairs
  passed ATTACH, CHECK, exact RowBinary and forced `by_group` results on
  ClickHouse 26.10.1.1201, followed by offline full and cross-mark window reads.
  Refresh when changing the DDL binding, state codec, layout, or native pin.
  See the [W291 profile](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md#count-projection-publication-from-a-transform-w291)
  and [evidence](.landmark/evidence/materialized-view-aggregate-projection-w291.json).

## Projection publication from a materialized-view transform — W290

- Both transform outputs accept caller-computed Wide and Compact
  children. The catalog derives each ordered child schema from the
  target's plain projection declaration and binds it by name. The
  existing writer validates and atomically publishes the parent and
  children, each with its own mark grid.
- Debug and Release each passed 95 affected examples, including
  rollback after a staged child failure. Both mixed pairs passed native
  ATTACH, CHECK, exact queries, forced selection of `by_score`, and
  offline reopen. See the
  [W290 evidence](.landmark/evidence/materialized-view-projection-transform-w290.json).

## Compact and mixed projection publication — W289

- The Wide and Compact part writers accept caller-precomputed children of
  either layout through `projections:`. Each child uses its own grid and
  format-specific writer and readback. One exclusive rename publishes the
  parent with its verified child checksum summaries.
- Both Crystal build modes passed 125 affected examples and native ATTACH,
  CHECK, exact reads, forced projection selection and Crystal reopen for
  both generated mixed pairs. The late-child budget test confirms the
  staged parent is removed on failure. See the
  [W289 evidence](.landmark/evidence/compact-projection-publication-w289.json).

## Compact and mixed projection reads — W288

- Offline full and window projection scans resolve each child's physical
  format and reuse the selected Wide or Compact reader. Child rows and
  marks determine offsets. The parent path and name identify each batch.
- Both Crystal build modes read the stock Compact MRK4 and Wide MRK2 pairs
  on ClickHouse 26.10.1.1201. The checks cover exact full rows and windows,
  independent granule grids, and rejection of a late child whose manifest
  differs from the parent's recorded summary. See the
  [W288 evidence](.landmark/evidence/compact-projection-reader-w288.json).

## Selected Wide projection checksum binding — W287

- Full and window scans bind every selected Wide child manifest to the
  parent's uncompressed `<name>.proj` entry before callbacks. The writer and
  reader share the checked physical size and ClickHouse SipHash-128 summary.
- The old reader yields a valid same-size replacement. The new reader
  rejects it. Both Crystal build modes read stock Wide projections and pass
  native ATTACH, CHECK, literal reads and forced selection for library parts.
  See the [W287 evidence](.landmark/evidence/projection-checksum-binding-w287.json).

## Compact caller-run materialized-view targets — W286

- `OfflineCatalog#transform_materialized_view_part` can publish a detached
  Compact part for the admitted unpartitioned UInt64-key target. It shares
  one-shot scan, catalog revalidation, and ordered schema binding with Wide.
- Both Crystal build modes pass the four native MRK3/MRK4 and String S0/S1
  profiles through ATTACH, CHECK, exact RowBinary comparison and reopen.
  See the [W286 evidence](.landmark/evidence/materialized-view-compact-transform-w286.json).

## Recursive Compact Dynamic public reads — W285

- VERIFIED with a ROBUST hostile review for the tested public Compact MRK3
  profile. `TypedPartTable` and catalog `.values` reuse the recursive schema
  gate for canonical JSON and Dynamic declarations. Unsupported opaque
  Dynamic siblings fail even when the table has no parts.
- DEBUG and RELEASE each passed 46 cohort examples and one separately
  filtered W263 admission example. The public tests verify literal rows,
  Dynamic leaf limits and late-frame checksum rejection before publication.
  See the [W285 evidence](.landmark/evidence/compact-recursive-dynamic-w285.json).

## Recursive Compact Dynamic sibling — W284

- VERIFIED with a ROBUST hostile review for the direct Compact reader and
  writer on the tested W257 `Array(Tuple(JSON, Dynamic))` profile.
  Dynamic contexts bind by canonical schema path and retain root-local
  actual-arm plans. The parent ledger consumes prefixes in schema order
  before bodies, preserves inherited occurrence counts and authenticates the
  complete schedule before selected values are decoded.
- Crystal 1.22.1 / LLVM 23.1.4 DEBUG and actual RELEASE each passed 22
  focused and 683 affected examples. The W217 path comparison passed after
  changing the SSD scratch environment to the canonical path. The original
  attempt and first nine passing cohorts retain their raw logs.
- ClickHouse 26.10.1.1201 accepted eight generated parts per mode after
  ATTACH, CHECK and reopen. Each mode also read eight stock parts. Separate
  raw checks covered MRK3/MRK4, BASIC/COMPACT, String S0/S1 and V3
  first/later statistics. Both helper builds rejected the copied one-byte
  MRK4 coordinate change. See the
  [W284 evidence](.landmark/evidence/compact-recursive-dynamic-w284.json)
  for the sealed source, commands, runtime, captures and refresh conditions.
- W285 qualifies `TypedPartTable` and catalog column `.values` for the
  selected-read fixture. Historical Dynamic statistics, remaining type/layout
  products, and projection children need their own checks.
  Compatibility still precedes memory and throughput work. See the
  [W284 frontier](docs/COMPACT_RECURSIVE_DYNAMIC_FRONTIER.md).

## Recursive Compact Variant Bulk composition — W283

- VERIFIED / ROOT adversary ROBUST within the finite declared owner and pinned
  native interoperability scope (2026-10-16), over W282
  `1da498c397cc7e1341b9964b43e07771736ecab4`. Reuse BinaryBulk codecs; bind
  Variant BASIC/COMPACT mode prefixes by schema path before bodies, including
  zero occurrences. Preserve inherited site/arm Q, exact MRK3/MRK4 consumption,
  transactional read-only grammar views and complete-parent authentication.
- Current Crystal 1.22.0 / LLVM 23.1.3 DEBUG and actual RELEASE each pass
  682 examples / the exact same 122 affected paths across sealed runs, plus
  one separately filtered W263 admission example per mode. The 14-path format
  check passes. ROOT independently checked raw final logs and the complete
  RELEASE saved-argv/log index (`2863ef`); not full-suite qualification.
- Fresh native DEBUG/RELEASE each pass 8 stock/public-read plus 8 generated
  cells / 144 invocations, healthy CHECK and byte-preserving ATTACH/reopen with
  literal full/middle/last/EOF values. Per mode: six actual-capture mutants,
  64 independent literal windows and 192 bounded MRK4 prefix/body checks
  (36 zero-Q / 60 uniform / 96 mixed). Finite basis: eight rows / four marks,
  Variant BASIC/COMPACT x plain MRK3/MRK4 x ordinary S0/S1, Object V3/shared
  MAP0 and Map BASIC. No mixed-path-mode or general decoder/checksum claim.
- User approved the official full executable of the same CH `26.10.1.1201`
  build as new W283 oracle (SHA-256
  `5bb43958f4c0806cc363b84b9858e7206e56ac80263a24acc704271322e531ae`).
  Historical stripped pins/results and legacy defaults remain separate.
  Source pin remains `ed30948f095ecb70679986d7d60e27ad770ae27a`; it is
  separately pinned, not the runtime build revision. The 21-input seal is
  `e685469c592ad1d1198e2356f6925de00c69bcc85c703371bfa188a7106ce102`;
  14 original Crystal inputs, 122-path roster, 660-file src/support census and
  three protected user W263 specs remain unchanged.
- All bulk data stays on `/opt/mldata_ssd/`. After explicit consumer release,
  ROOT removed only compiler cache/tmp (265,067,337 logical bytes, rebuildable;
  `163d49`, `a69a97`). Preserve source Git/runtime/helpers/native captures/raw
  logs/reports; recreate canonical scratch before a future admitted launch.
  Refresh on source/spec/fixture/helper/instrument/toolchain/runtime/guard
  drift, admission widening or capture loss/change. Producer self-consistency
  and same-lineage model review are not independent evidence; ROOT checked
  decisive source, separate literal/raw witnesses and execution records.
- Next frontier PROPOSED, not admitted: exact W257 `Array(Tuple(JSON, Dynamic))`
  Compact write/read. First require an expected-success failing public probe;
  reuse Dynamic structure traversal with per-path contexts and variable-length
  prefix callbacks, preserving all-prefixes-before-bodies and inherited Q.
  Wide evidence does not qualify this Compact composition. Then reassess type /
  owner/layout gaps and Compact MV output/projection children. Full goal ACTIVE;
  memory/performance deferred and <=10% slowdown unmeasured. This packet's
  containing atomic local commit is the feature binding; no push. See
  [W283 evidence](.landmark/evidence/compact-variant-bulk-w283.json) and
  [frontier](docs/COMPACT_PART_WRITER_FRONTIER.md).

## Stateful LowCardinality Bulk composition in recursive Compact JSON — W282

- VERIFIED / ROOT adversary ROBUST within finite declared LC-owner and pinned
  native interoperability scope (2026-10-14), over W281
  `818f00b47e7cbb9c9e57cce532a46e940581d545`. Reuse BinaryBulk codecs and
  AdditionalKeysOnly per parent mark; compile schema-DFS JSON/LC prefixes
  before bodies, including LC V1 at zero occurrences. Bodies retain inherited
  Q/C and exact MRK3/MRK4 extents, LC dictionaries use S0 under ordinary S1,
  and complete-parent authentication precedes publication. One bounded LC
  index-record grammar also serves the old Compact normalizer.
- DEBUG and actual RELEASE each pass 652 examples on the same exact 117 paths
  (nine/four disjoint guarded cohorts), plus one separately filtered W263
  admission example per mode. Fresh native matrices (`62ddd5`, `7dce2e`)
  each pass four stock plus four generated cells / 72 invocations across
  MRK3/MRK4 x ordinary S0/S1, with CHECK/ATTACH/reopen and exact
  full/middle/last/EOF values. No full-suite/all-layout claim.
- ROOT raw audits (`99cfe7`, `ac0a9a`/`d1ed43`) and independent checks
  confirm 32 literal stock/attached windows plus 144 LC V1 prefixes, 144 empty
  dictionary bodies, 84 zero-Q empty indexes and 60 positive-Q nonempty indexes
  per mode. Six actual-capture mutations are rejected per mode; sixteen
  Ruby-only seeded controls pass. Auditor/model coupling remains; bounded raw
  checks are not a complete JSON/frame/CityHash decoder.
- Safe borrowed grammar views are read-only; holder/reference bounds preflight
  before allocation/charge, raw parent bytes are prepaid once, detached
  packaging is accounted. Owner-local budget and safe-write retry checks do
  not establish full-operation exact limits or RSS/allocator peaks. Unsafe
  pointer writes remain outside the claim. Earlier memory guard stops are
  non-passes; guards were unchanged. A native trailing-directory-separator
  auditor repair did not change production/helper/fixture/matrix source.
- Preserve 23 owned hashes, the 659-file src/support census, exact 117-path
  roster and three protected user W263 specs. Refresh on owned source/spec/
  compiler/instrument/source/runtime drift, admission widening or capture loss/
  mutation. Remaining: owner-specific stateful/layout and public admission
  composition, Compact MV output and projection children, then memory/
  performance. Full goal ACTIVE; <=10% slowdown unmeasured. Local atomic commit,
  no remote push. See [W282 evidence](.landmark/evidence/compact-low-cardinality-bulk-w282.json)
  and [frontier](docs/COMPACT_PART_WRITER_FRONTIER.md).

## Prefix-free static Bulk parity in recursive Compact JSON — W281

- VERIFIED / root adversary ROBUST within finite static-owner and native
  interoperability scope (2026-10-14), over W280
  `b8beb088a81c16a47aa32f4814c171d5e709ca7c`. Reuse generic BinaryBulk value
  codecs, not per-type Compact copies. Preserve serializer-DFS callbacks and
  P/Q/C domains, including empty callbacks. Bind S0/S1 end-to-end; String0
  captures only its grammar-consumed MRK3 suffix/MRK4 shard. The shared
  StorageStaticBulkDeclaration fallback checks source and residual limits
  before copying and transfers all trial counters only after successful
  admission. Failed/rejected trials leave the parent budget unchanged.
- DEBUG passes 618 examples / exact 113 paths (`f56708`); actual RELEASE
  `--no-debug` passes the same roster/count in six disjoint guarded executions
  (`e40c71`, `019e27`, `e83943`, `9badb9`/`5bdb8d`, `ccc46d`, `446fd3`).
  Separately filtered W263 admission passes in both modes; no full-suite claim.
  Fresh native matrices (`467477`, `36fad9`) each pass four stock + four
  generated cells and 73 recorded invocations. Basis: S0/S1 x MRK3/MRK4,
  plain/MAP0/bucket-one/BASIC/Object-v3, eight rows/four data marks plus EOF.
  ATTACH/CHECK and literal full/middle/last/EOF values are observed. Bare
  Nothing's Code370 rejection is a guard, not native-compatible storage.
- ROOT raw audits (`8aa4f0`, `ad7eda`) bind 365 invocation sidecars per mode,
  raw part inventories/metadata/marks and exact ATTACH invalidation sidecar.
  Fifteen seeds and eight real-capture mutations reject the intended invalid
  evidence. A separate no-oracle-import spot-check confirms 16 native outputs
  and 24 raw mark files (`135462`). The auditor shares the Ruby fixture model;
  neither check is a full independent frame/JSON/CityHash decoder. Initial
  helper compilation and auditor path/slash-escaping construction failures
  were instrumentation failures, not library failures. Host-memory guard
  stops before tests remain non-passes; guards were not relaxed.
- Preserve 21 owned hashes, 656-file src/support census, exact 113-path roster
  and the three protected user W263 specs. Stateful opaque islands, further
  layouts/public carriers, Compact MV output/projection children and RSS/
  performance remain open; existing support outside the opaque owner is not
  removed. Refresh on code/test/compiler/source/runtime/instrument drift,
  capture loss/mutation or admission widening. Next: owner-specific type/layout
  qualification, Compact MV/projection composition, then optimization. Full
  goal ACTIVE; <=10% slowdown unmeasured; local atomic commit/no push. See
  [W281 evidence](.landmark/evidence/compact-static-bulk-w281.json) and
  [frontier](docs/COMPACT_PART_WRITER_FRONTIER.md).

## Recursive Compact Array/Tuple JSON traversal — W280

- VERIFIED / root adversary ROBUST within bounded structural and native
  interoperability scope (2026-10-14), over W279
  `9667d75842e1cbf7feae3ce8372776843f5740b8`. Reuse Object/BinaryBulk codecs;
  compile root-local prefix phase then serializer-DFS bodies. Array size lanes
  immediately precede their own children; retain separate P/Q/C domains and
  zero-occurrence obligations. Authenticate the complete parent mark before
  publishing children. Replace four-site caps with bounded preflight, not
  another topology whitelist. JSON-free Bulk initially admits recursive
  UInt8/Array/nonempty Tuple only; physical-name collisions fail closed.
- Post-guard DEBUG (`48b3ba`) and actual RELEASE (`4c11d8`) each pass 455
  examples / the exact 85 paths, plus the separate self-contained W263 case.
  Fresh native matrices (`2ee6e1`, `1a9ec5`) each pass ten stock + ten generated
  cells. ROOT raw audits (`cc66b6`/`419b91`, `84fc78`/`23849f`) each bind 180
  records / 900 sidecars and literal ATTACH/CHECK/full/middle/last/EOF reads.
  Basis: five shapes, MRK3/MRK4, plain/S0/MAP0/BASIC. Raw EOF marks and public
  data marks are distinct. Generated files stay byte-identical through ATTACH;
  only the exact pinned native invalidation sidecar may be added.
- Integration RED exposed uncharged metadata visits/edges and an observer
  after Bulk-stream clear. Charge both dimensions before allocation and observe
  staged/decoded overlap. Limits remain logical, not RSS/allocator/decoder-peak
  or PhysicalPlan-internal guarantees. First native inventory and subsequent
  raw-auditor failures were instrumentation defects, not production RED.
- The 652-file src/support census, 17 owned hashes and three protected user
  W263 specs remain sealed. Same-lineage review is correlated; independent
  literal/mark checks are not complete-frame JSON/CityHash validation. No new
  all-leaf/layout/compressed/S1/shared-child cross-product, Compact MV output,
  projection-child, full-suite or performance claim. Refresh on pin/code/test/
  compiler/instrument drift, raw evidence loss or admission widening.
  Continuation: generic static-leaf parity, then Compact MV/projections, then
  optimization. Full goal ACTIVE; <=10% slowdown unmeasured; local commit/no
  push. See [W280 evidence](.landmark/evidence/compact-recursive-arrays-w280.json)
  and [frontier](docs/COMPACT_PART_WRITER_FRONTIER.md).

## Typed-Dynamic JSON child shared layouts — W279

- VERIFIED / root adversary ROBUST within finite serialization/native
  interoperability scope (2026-10-13), over W278
  `b54685723f01adebeef514a225c73f253be03e41`. Reuse recursive codecs and Compact
  relocation; admit matching parent/child Object wire 4, MAP0/bucket-one or
  SharedData v1/v2/v3 with two buckets, matching ordinary S0/S1 and shared S0.
  Child counts come from each selected Dynamic arm and successive Array size
  lanes; zero occurrences still own headers/callbacks. Advanced validation is
  owner-local, with exact prefix/physical identity, roles, bindings and context.
- Fresh DEBUG (`de2f6b`) and actual RELEASE (`785043`) pass 433 examples / the
  same 81 paths. Fresh native matrices pass 64 stock + 64 generated cells per
  mode (`c24aef`, `5d7541`); root composed raw audits (`4fc16e`, `2f37fe`) each
  bind 1,344 records / 6,720 sidecars and reject 43 controls. Child headers and
  String lanes are library-coupled physical observations, not independent
  complete-frame/chunk decoding. Same-lineage review is correlated.
- Original temporary source/runtime disappeared; exact pins were restored.
  Current nine-file / 17,902-byte defaults match the durable W264 digest witness
  (`ae4db0`), not a newly observed raw baseline. Separate historical W263 raw
  roots remain unavailable; the W279 81-path cohort did not lose any paths.
  Auditor helper/full-summary and raw-schema normalization repairs are not
  production RED. Protected user W263 specs remain unchanged.
- Public outer JSON wrappers are still a finite subset. No arbitrary products,
  further child JSON, mixed layouts/versions/buckets, full-suite, Compact
  MV/projection, RSS or performance claim. A tight retained-child-context
  codec-budget test remains unexecuted. Refresh on code/compiler/source/runtime/
  probe drift, evidence loss or widening; rollback only this atomic slice.
  Continuation: stock-backed two-Array JSON topology/public-carrier qualification,
  then Compact MV/projections, then optimization. Full goal ACTIVE; <=10%
  slowdown unmeasured; local commit/no push. See
  [W279 evidence](.landmark/evidence/compact-child-json-writer-w279.json) and
  [frontier](docs/COMPACT_PART_WRITER_FRONTIER.md).

## Advanced shared-data JSON Compact writer — W278

- VERIFIED / root adversary ROBUST within finite serialization/native
  interoperability scope (2026-10-13), over W277
  `865ff29c428e0cda2b8917fda420b24d4b5344b6`. Existing recursive codecs now
  admit root `JSON`, `Array(JSON)`, `Array(Tuple(JSON, UInt8))`, and
  `Tuple(JSON, JSON)` for Object V3 SharedData ADVANCED/ADVANCED_CHUNKED,
  two buckets, String0/String1, MRK3/MRK4, plain/compressed marks, and
  BASIC/COMPACT. W277's refusal is superseded only for these owners.
- Final DEBUG (`1fb9c8`) and actual RELEASE (`552f3b`) each pass 302 examples /
  59 affected paths. Native stock+generated matrices each pass 32+32 cells in
  DEBUG (`68c4a3`) and actual RELEASE (`f17865`); raw audits each bind 576
  records / 2,880 sidecars; stock-only audit passes 192 / 960. Four negative
  controls reject. The header check sees 96 observations per mode: 80 named
  MRK4 sites and 16 MRK3 root
  first-mark sites, confirming Object v4, the cell's actual shared-data
  version 2/3 and bucket count 2.
  It reuses the library physical/Object parser; nested MRK3 headers are not
  independently checked. The frozen W264 default-byte witness remains nine
  files / 17,902 bytes in both modes.
- At W278, typed-Dynamic JSON children remained MAP0/bucket-one/shared-S0;
  W279 supersedes that restriction only for its matching sealed layouts.
  Other carriers, Object layouts/products, full-suite, MV/projections, RSS and performance are
  outside the claim; the <=10% target is unmeasured and the full goal ACTIVE.
  Source/runtime pins are distinct. Refresh on source/test/compiler/runtime/
  probe drift, evidence loss or owner/layout widening; rollback W278 only and
  preserve protected W263 specs. See the
  [W278 evidence](.landmark/evidence/compact-advanced-json-writer-w278.json)
  and [frontier](docs/COMPACT_PART_WRITER_FRONTIER.md).

## Propagated context String1 Compact writer — W277

- VERIFIED / root adversary ROBUST within finite serialization/native readback
  scope (2026-10-13), over W276 `1e85f91c467b3fb57172d43ed5ebfec89999b3aa`.
  The selected String0/String1 profile now binds existing Dynamic/JSON inputs,
  callback plans, ordinary body owners, metadata and staged readback. Recursive
  codecs remain shared. Object shared envelopes and SharedVariant embedded
  type/value payloads retain their default serializer; LC dictionaries do too.
  The MRK3 typed-Dynamic JSON-child comparison admits matching S0/S1 parents,
  preserving exact profile equality, budget and child MAP0/bucket-one/S0 guards.
- DEBUG and actual RELEASE each pass 407 examples / 75 disjoint paths in two
  executables: 289 Compact/affected plus 118 other shared-plan consumers.
  Fresh matrices each pass 16 stock and 16 generated cells: MRK3/MRK4 x
  plain/compressed marks x BASIC/COMPACT discriminator x MAP/MAP_WITH_BUCKETS.
  Eight rows, four two-row data marks plus EOF, local/native full/middle/EOF
  and native ATTACH/CHECK are qualified. Outer MAP_WITH_BUCKETS uses two
  buckets; its three-column witness omits the MAP-only typed-Dynamic Array-chain
  JSON child. The frozen default String0 witness stays nine-file / 17,902-byte
  identical in both modes. Code/protected hashes, format and syntax pass.
- Root raw audits pass stock-only 80 records / 400 sidecars (`28dc5e`) and
  full matrices 256 / 1,280 each (DEBUG `8ceafe`, actual RELEASE `c4aa39`).
  Exact post-PIN SQL projections/tables/windows, literals, RowBinary ingress,
  raw-row/roster mirrors, pins and captured/current active bytes are checked.
  Eight negative controls reject, including hardcoded SELECT output and an
  additional SQL statement. Capture-shape repairs and SQL-projection audit
  false-greens are recorded separately from production RED and DoD.
  The oracle is finite, not a general SQL/parser security proof. Same-lineage
  review is correlated; captured pre-ATTACH inventory is not late attestation.
- At W277, ADVANCED/CHUNKED Compact writer layouts were rejected. W278
  supersedes that refusal only for its four schema-bound owners above.
  Unsupported nominal/public carriers, arbitrary recursive products and
  mixed profiles remain rejected. Whole-part sorted UInt64-key and quiescent
  parts/stage only; no arbitrary-key/append,
  all-layout/full-suite, granule-only-I/O, RSS/speed or global closure claim.
  Next: remaining stateful/ownership layouts and public typed carriers, then
  Compact MV/projections; those precede optimization. <=10% slowdown remains
  unmeasured; full goal ACTIVE. Atomic local commit/no push, preserving protected
  W263 specs. Refresh on source/test/compiler/runtime/profile drift, temporary
  evidence loss or widening; rollback only W277. See
  [W277 evidence](.landmark/evidence/compact-context-string-writer-w277.json) and
  the [frontier](docs/COMPACT_PART_WRITER_FRONTIER.md).

## Propagated static String1 Compact writer — W276

- VERIFIED / root adversary ROBUST within finite serialization/native readback
  scope (2026-10-13), over W275 `e3c4d7ebf49b486b6ebf850b7f4c1a124df8acac`.
  Optional part-wide BinaryBulk profile defaults to String0. The public input,
  key, callback roster/body and propagated metadata share the selected profile;
  existing recursive codecs/physical backend are reused. String1 with explicit
  Dynamic/JSON context owners rejected before staging at W276; W277 supersedes
  that guard for admitted context owners. Public type/carrier
  admission is not widened; bare Array(Nullable(String)) remains rejected.
- DEBUG and actual RELEASE each pass 274 examples / 52 disjoint paths in two
  executables. Fresh matrices (`c168f9`, `e4f92b`) each pass four stock and four
  generated MRK3/MRK4 x plain/compressed cells with local/native full/middle/EOF
  values and native ATTACH/CHECK. Finite nested String, named Tuple(Array
  (Nullable(String))), LC(String) and Variant(String, UInt64) witnesses include
  empty/NULL/non-UTF8/NUL/long/zero-child values. LC dictionary serialization
  stays String0 by default. Five physical marks include four data marks + EOF.
- Root raw audits (`247130`, `c1f9c7`) pass 60 invocation records / 300 sidecars
  per matrix with exact SQL subjects, pins, independent literal rows and current
  source/active byte inventories. Bounded negative controls reject. Captured
  pre-ATTACH detached inventory is not late OS attestation; same-lineage review
  is correlated, not independent model replication. Metadata/profile/key and
  tiny-budget adversaries pass. Default plain MRK3 stays nine-file / 17,902-byte
  identical in both modes (`ecbb1d`); source/protected seal, format and syntax pass.
- The entry RED establishes the missing API. Carrier, escaped callback names,
  hex casing, Ruby/Crystal helper API, symbol/JSON-key, process-label, physical
  vs data mark and scratch-auditor issues were instrument defects, not reasons
  to widen admission. Failed captures and the prior overlapping LLDTAPI probe
  are excluded from DoD; no global serial-compliance claim. Exact lineage is in
  [W276 evidence](.landmark/evidence/compact-string-writer-w276.json) and the
  [frontier](docs/COMPACT_PART_WRITER_FRONTIER.md).
- Quiescent parts/stage and whole-part sorted UInt64-key only. No all-layout/
  full-suite, Dynamic/JSON String1, granule-only-I/O, RSS/speed or global closure.
  LC reads may replay the full selected-column schedule. Next: remaining
  stateful/profile/ownership and typed carriers, then Compact MV/projections;
  types/layouts and MV/projections precede optimization. <=10% slowdown
  unmeasured, full goal ACTIVE. Local commit/no push. Refresh on source/test/
  compiler/runtime/profile drift, temporary evidence loss or widening; rollback
  only W276 and preserve protected W263 specs.

## Compressed Compact marks writer — W275

- VERIFIED / root adversary ROBUST within finite serialization/native readback
  scope (2026-10-13), over W274 `717068035289565a4a74db61e385e9095766c921`.
  Public `compress_marks : Bool = false` is orthogonal to MRK3/MRK4.
  `CompactPhysicalMarkOutput` owns detached bytes, actual sidecar names and
  physical/raw checksum records; grids and recursive value codecs are reused.
  Shared frame preflight and aggregate retained-output bounds precede mark
  allocations; staged readback agrees before atomic publication. The factory
  retains the production caller's canonical-file-precharge precondition.
- DEBUG/actual RELEASE each pass 217 examples / 44 disjoint paths in two
  executables. Four stock plus twelve generated native cells per mode pass
  CHECK and independent full/middle/EOF literals: finite static and depth-2
  JSON-in-Dynamic, MRK3/MRK4, plain/compressed, JSON BASIC/COMPACT. Root audits
  (`4a3cb4`, `d12f1c`, `a452e7`) check record/raw bijections, SQL subjects,
  pins and physical/current source/active inventories; three negative controls
  reject. Captured pre-ATTACH detached inventories are not late OS attestation.
  Six candidate data/canonical-mark pairs and the nine-file / 17,902-byte plain
  MRK3 frozen witness pass; no independent decompression/CityHash proof follows.
- Baseline API RED established the gap. Test-seam, probe/helper and scratch
  audit repairs were instrument defects, not reasons to widen production
  admission. One disclosed unguarded read-only agent Ruby inspection is
  excluded from DoD; no global guard/serial-compliance claim. Reviews remain
  correlated. Exact commands, hashes, rosters and failure lineage are indexed in
  [W275 evidence](.landmark/evidence/compact-marks-writer-w275.json) and the
  [frontier](docs/COMPACT_PART_WRITER_FRONTIER.md).
- Whole-part sorted UInt64 key only; no append/new logical type/site/profile.
  Literal LZ4 frames qualify validity, not size reduction. Quiescent stage/part
  assumed; no universal layout/full-suite/granule-only-I/O/RSS/speed claim.
  Next: String/stateful/profile/ownership and public carriers, then Compact
  MV/projection composition. Types/layouts and MV/projections precede
  optimization; <=10% slowdown unmeasured, full goal ACTIVE. No push.
  Refresh on source/test/compiler/runtime/profile drift, temporary evidence
  loss or widening; rollback only W275 and preserve protected W263 specs.

## Compressed Compact marks reader — W274

- VERIFIED / root adversary ROBUST within finite transport/public integration
  scope (2026-10-13), over W273 `73c85f6219000de789f7f0c33438604dc8aa2f1e`.
  A schema-neutral mark-file adapter separates compression from MRK3/MRK4;
  canonical grid and recursive logical codecs are reused. Actual detached mark
  names propagate to four readers; one strict hint serves four dispatch sites.
  No new logical type/profile/owner/site or writer compression is admitted.
- Bounds precede payload allocation. Physical checksum on the same mmap,
  frame authentication and exact canonical size/hash precede grid exposure.
  Reject ambiguous/unknown/undeclared/missing sidecars, flag disagreement,
  symlinks and FIFO. Physical-only hints do not fall through to Wide; exactly
  `data.mrk`, `data.mrk2`, `data.cmrk`, `data.cmrk2` remain Wide controls.
- DEBUG and actual RELEASE each pass 275 examples / 29 disjoint paths in two
  serial executables, not a full suite. Fresh four-cell native/helper matrices
  and root raw/record audits pass in each mode: nine records / 36 raw files,
  canonical bytes, raw rows `[2,2,2,0]`, UInt64/MAX and full/middle/EOF typed
  table coordinates. Root source/hash review and nine audit self-controls pass.
  Exact sources, captures, digests and command/chunk lineage are in the
  [frontier](docs/COMPACT_PART_WRITER_FRONTIER.md) and
  [W274 evidence index](.landmark/evidence/compact-marks-reader-w274.json).
- Public entry RED and pre-integration neutral/table RED establish the two
  admission gaps. Unsupported UInt8 test input, helper Slice-to-JSON reporting
  and auditor dropped-table identity are instrument errors with bounded repairs,
  not production format failures. Preserve the failed captures, not their
  discarded conclusions. W273 seals/counts below are historical, not current.
- Native typed semantics cover UInt64 pk/value; String1/Array(Int32) observations
  are raw windows only. Local Dynamic/JSON compressed fixtures do not establish
  native JSON x compressed-mark coverage. Reviews are correlated, not independent
  model replication; no independent decompression/CityHash or OS-attestation
  claim. Assume quiescent parts. No all-layout/full-suite/RSS/speed claim.
- Next: compressed Compact marks writer (W275), preserving one physical
  assembler, budgeted compression/checksums and staged readback, then remaining
  stateful layouts and Compact MV/projections. All types/layouts and MV/projections
  precede optimization; <=10% slowdown unmeasured, full goal ACTIVE. No push.
  Refresh on source/test/profile/compiler/runtime/capture drift, temporary
  evidence loss or widening; rollback only W274 and preserve protected specs.

## Previously qualified recursive Array-chain JSON ownership — W273

- VERIFIED / root adversary ROBUST within the finite serialization scope
  (2026-10-13). Root's final hostile source/diff and raw/native/byte/negative
  review authorized this bounded claim only. Baseline W272 is
  `c39487774c0aefdba95f966ac25f236116567b52`; final held seals were rechecked:
  production 609 files
  `78766bc34791de62d336ad3fa8ef18fd4f0ba9eea923474ede61e9e7b254cf03` and
  all 2042 source/spec/script files
  `32bf269693e24ee72107e5e2b6b6b53f6094d610e29e67db0a2721f20b709c32`.
  Root verified exact SHA-256 equality for all 12 protected/frozen W263 and
  W271/W272/W273 fixture-control-baseline files; the three user-owned W263
  specs remain unchanged.
- Scope: bounded `Array* → JSON` actual at the existing root typed-Dynamic
  field inside Object V3/wire 4, String0, MAP0/one bucket, plain MRK3/MRK4,
  BASIC/COMPACT. Native depths 2/3; depth 4 local-only. Reuses existing Array
  and JSON value codecs; `BinaryArrayJsonLeafShape` validates exact descriptor
  shape while owner/site identity stays with callers. Grammar derives each
  nested occurrence from its parsed sizes role. Direct JSON and one Array from
  W272 remain unchanged; no root-Dynamic or arbitrary-wrapper admission.
- DEBUG and actual RELEASE each pass 979 examples / 158 disjoint paths in seven
  serial executables. Four 119-invocation native matrices and root
  physical/mutant/pressure audits pass in both modes/depths. Run roots, hashes,
  cohort IDs, raw byte evidence, and audit chunks are indexed in the
  [frontier](docs/COMPACT_PART_WRITER_FRONTIER.md) and
  [W273 evidence packet](.landmark/evidence/compact-part-writer-w273.json).
- Fresh W272 RELEASE native/byte regression (106 invocations / 424 raw files)
  and the nine-file / 17,902-byte frozen-static guard pass narrowly. The
  checksum-resealed nested size-count fault has an independent exact-byte audit:
  only `data.bin` and checksums change, one raw byte at offset 589 is changed,
  and the selected reader rejects trailing bytes after the JSON occurrence
  schedule. No native CHECK/query or independent CityHash claim is made for
  that supplemental fault.
  The SQL-subject binder is a detached pre-ATTACH snapshot, not OS attestation.
  JSON full-grid preflight can reject mark 0 after mark 3 corruption; no
  granule isolation or granule-only-I/O claim.
- Next slice: compressed Compact marks before advanced/chunked
  ownership. No stock compressed-mark execution is recorded here. Other open
  wrappers/sites/profiles and Compact MV/projection composition remain in the
  active goal. All types/layouts and MV/projections precede optimization;
  <=10% slowdown remains unmeasured. The guarded formatter check exited 1 and
  left seven paths not format-clean; no format-clean/polish, full-suite,
  all-types/layouts, RSS, granule-isolation, speed, or global-completion claim
  follows. Full goal ACTIVE; no push.

## Previously qualified typed-Dynamic Array(JSON) Compact ownership — W272

- VERIFIED / root adversary ROBUST within the finite W272 scope over W271
  `10e12bd283df225499dce649cc83df93e4b60352` (2026-10-13). One Array(JSON)
  actual at declared `payload Dynamic(max_types=1)` inside an existing Compact
  Object column: Object V3/wire 4, String0/MAP0/one bucket, plain MRK3/MRK4,
  BASIC/COMPACT. Common-codec GREEN and public physical-admission RED precede
  implementation at an unchanged production seal. Ordinary Array(JSON) already
  had support; this closes its Dynamic-owned child callback composition only.
- Exact root/canonical arm/[0] binding, child owner identity/depth/array level,
  schema/profile and parsed-prefix statistics are preserved. MRK3 child framing
  uses parsed Array sizes for E, not parent P or selected-array A. The literal
  grids A `[1,0,2,1]` and E `[2,0,1,3]`, selected `[]` versus NULL, A=0/E=0 and
  A=1/E=0 marks are checked. No blanket descriptor traversal or encoder layout
  relaxation. Deeper/root-Dynamic/grandchild JSON and advanced/chunked profiles
  remain open and fail closed.
- DEBUG and actual RELEASE each pass 956 unique examples / 152 disjoint paths
  in seven serial executables; all zero failures/errors/pending. Per mode,
  fresh native evidence authenticates 106 invocation records / 424 raw files,
  two stock and four generated cells, six-tape/19-callback byte oracles and
  exact SQL/physical windows. The native empty SQL row pk=5 is not the two-row
  local mark (2,1). Child discriminator modes are independent; decoded BASIC,
  stock COMPACT and generated COMPACT tapes are 575/584/581 bytes respectively.
  This is not compressed-byte, full-suite or fresh-clone parity.
- One checksum-resealed child Dynamic wire-version byte 4 -> 5 at mark-derived
  offset 338 preserves marks/frame extents; CHECK remains healthy, local
  selected read rejects and native selected child read exits 117 with exact
  invalid-version/mark-2 context. Independent PK control returns 5,6. CHECK is
  not semantic or I/O-locality proof. A fresh current-source W271 RELEASE
  native/raw regression passes 94 records / 376 raw files and exact six tapes;
  nine frozen static files / 17902 bytes, both frozen fixture triplets and
  three protected W263 specs remain unchanged and outside unrelated staging.
- Held production 608-file and source/spec/script 2033-file seals remain equal
  before/after cohorts and native checks. Exact pins, commands, rosters,
  repaired oracle/auditor construction defects and captured roots are in the
  [frontier](docs/COMPACT_PART_WRITER_FRONTIER.md) and
  [W272 evidence index](.landmark/evidence/compact-part-writer-w272.json).
  Luna source review is correlated; root raw/source/native checks support the
  finite verdict. Refresh on source/test/profile/compiler/runtime/capture
  drift, temporary-evidence loss or widening; rollback only the atomic feature.
- Next stock-first falsifier: an advanced/chunked child profile or deeper/
  root-Dynamic JSON owner with nonuniform, empty, NULL and later-prefix marks.
  Then Compact MV/projections, then optimization. Writer remains whole-part
  sorted UInt64-key, not append/arbitrary-key. Full goal ACTIVE; <=10% speed
  objective unmeasured; local commit only/no push.

## Previously qualified Dynamic-owned Compact JSON callback composition — W271

- VERIFIED / root adversary ROBUST within this finite slice: direct JSON actual
  arm of declared
  `payload Dynamic(max_types=1)` inside an existing Compact Object column:
  Object V3/wire 4, MAP0/one bucket, plain MRK3/MRK4 and BASIC/COMPACT. Native
  stock child path is inferred `value: Int64`; the local typed-UInt8 witness is
  separate. Root/standalone Dynamic ownership, wrapped/grandchild JSON, child
  LowCardinality/QBit, String1, advanced/chunked profiles and compressed marks
  remain outside this slice and open in the full goal.
- DEBUG and actual RELEASE native captures passed the record
  auditor: 94 invocations each with authenticated captured records; separate raw six-tape and
  one-byte semantic-negative audits passed. Captured roots and summary hashes,
  source/runtime pins, query windows, and exact negative semantics are recorded
  in the [writer frontier](docs/COMPACT_PART_WRITER_FRONTIER.md). DEBUG and
  actual RELEASE each pass 941 unique examples / 148 disjoint paths in seven
  serial executables per mode (14 total; zero failures/errors/pending). Fresh
  W270 RELEASE native and audit, nine-file/17902-byte static guard, original-capture audit and
  protected-file rechecks pass. Held seals are recorded in the frontier; these
  are not full-suite or fresh-clone results.
- Primary risk is stale child ownership or incorrect zero-arm extent;
  preserve exact owner-local prefix/statistics and callback selection, parsed
  authority, and CHECK-versus-semantic distinction. Do not infer byte parity:
  generated COMPACT-parent child framing is BASIC and has a different raw tape
  size than either stock mode.
- Historical next falsifier, qualified by W272 above: typed Dynamic actual
  `Array(JSON)` from the W271 adversary fixture; ordinary `Array(JSON)` already
  has support.
  Root-Dynamic/wrapped/grandchild JSON, child LowCardinality/QBit, advanced or
  chunked profiles and compressed marks remain open. Full goal ACTIVE; all
  types/layouts and MV/projections precede optimization; no <=10% performance
  claim or push. See the [W271 evidence packet](.landmark/evidence/compact-part-writer-w271.json).

## Previously qualified recursive typed-Dynamic Compact framing — W270

- VERIFIED / root adversary ROBUST over W269 baseline
  `f4e0c6f0bc6cb299267d96f0c60da791ec5d4b94` within the finite native witnesses
  and affected cohorts (2026-10-12). Frozen public-writer RED and unchanged
  GREEN precede qualification; frozen MRK4 name-pair RED establishes the
  canonical/raw callback-domain defect. Recursive value serde is reused;
  own-file extent grammar and Compact physical coordination are distinct.
- Independent read plans compare exact descriptor/profile/site/depth/arm/
  version/cap/role layout, excluding deliberately stripped statistics.
  Parsed prefixes retain statistical authority; encoder identity is unchanged.
  Canonical physical and raw logical callback identities remain paired, not
  interchangeable. Preserve legacy raw selectors and explicit physical
  selectors; reject canonical mismatch without raw-name fallback.
- Final DEBUG and actual RELEASE each pass 890 unique examples / 133 paths:
  five disjoint cohorts contribute 876, six new focused paths 14. The focused
  executable passes 34 with 20 overlaps. Held seals: production 606 files,
  source/spec/script 2008; separate executables, no full-suite/fresh-clone
  claim. Root-only serial one-worker/thread, unchanged 12 GiB / 50%-free guards.
- Native root `/private/tmp/crystal-click-w270-native.gQR1oe` (`ac751f`),
  independent root audit `4d73c4`: 207 invocations / 828 authenticated raw
  files. Four stock MRK4 cells and eight generated MRK3/MRK4 cells qualify
  Array(Nullable(Int64)) typed Dynamic arms across four JSON topologies / five
  sites. Object V3 (wire 4), String0, MAP/one-bucket or MAP_WITH_BUCKETS/two-
  bucket, BASIC/COMPACT; exact 6/2/1/0-row windows. Two separate generated
  Array(JSON)/Array(UInt8) BASIC cells qualify both mark formats and exact
  native 8/2/1/0 windows/dynamicType. Local UInt8 COMPACT is not native proof.
  Native/source pins differ; no latest/all-version/physical-byte/speed claim.
- Copy-only resealed middle-root ArraySizes byte 0 -> 1 keeps frame/mark
  extents but causes local CorruptPartError and native 117 INCORRECT_DATA
  (compact discriminator granule 6, root_json, mark 1), despite CHECK=1.
  Independent key/array controls stay exact; no granule-I/O locality claim.
  Auditor label, Ruby-method, CHECK-key and copied-exit-code construction
  errors are not production RED; corrected final auditor passes held captures.
- Fresh final-source Variant/LC/static/Dynamic probes and frozen raw auditors
  pass (249 invocations / 996 raw files). Nine frozen static files remain
  identical (17902 bytes); three protected W263 specs and original 52 parts /
  544 files / 756378 bytes stay unchanged and outside staging.
- Return pointers: [writer frontier](docs/COMPACT_PART_WRITER_FRONTIER.md),
  [project status](docs/PROJECT_STATUS.md),
  [W270 evidence](.landmark/evidence/compact-part-writer-w270.json).
  Next falsifier: stock-first Dynamic-owned JSON or advanced/chunked writer
  positive with nonuniform/empty/NULL marks, later prefixes and semantic
  copy-only corruption. Then Compact MV/projections, then optimization.
  Public writer remains whole-part sorted UInt64-key, not arbitrary-key or
  append. Full goal ACTIVE; <=10% speed objective unmeasured. Local atomic
  commit only/no push. Refresh on relevant source/test/profile/compiler/
  runtime/capture drift, temporary-evidence loss or widening. Rollback: revert
  W270 only; preserve protected specs, captures and frozen byte/native oracles.

## Context-owned declared Compact JSON writer — W269

- VERIFIED / root adversary ROBUST over baseline
  `5e62ad32fc902e2112b2ed98ba63d9d2b3e86451` within the finite context-bound
  Object V3 (wire 4), String0, MAP/one-bucket and MAP_WITH_BUCKETS/two-bucket,
  BASIC/COMPACT, plain-MRK3/MRK4 witness (2026-10-12). Focused specs: 19 examples.
  Final serial DEBUG and actual RELEASE each pass 127 disjoint paths / 876
  examples in five executables: 202 writer + 108 LC + 59 Variant + 109 Dynamic
  + 398 JSON, zero failures/errors/pending. Held seals; no combined/full-suite/
  fresh-clone claim. One worker/thread, unchanged 12 GiB / 50%-free guards.
- Own-file `CompactJsonWriteContext`, input, callback-plan and encoded-column
  owners bind explicit `CompactPartColumn.json` storage/context inputs. Reuse
  Object/Dynamic codecs, recursive occurrence grids and the sole physical
  assembler; do not rebuild whole-part statistics from sample/mark values.
  Version-correct later prefixes and unresolved-relocation refusal stay intact.
  Staged semantic comparison covers Object paths/nested values independently
  of zero scalar bytes or public BinaryValue identity; separate equal decodes
  pass, changed path/value mutants refuse. Logical budgets are not RSS proof.
- Final native root `/private/tmp/crystal-click-w269-native.Dr5s2A`
  (`c576de` / `165466`): four stock MRK4 cells and eight generated cells,
  134 native/helper invocations / 536 authenticated raw files. Four declared
  topologies contain five independent Object sites, including late shared paths
  and zero-child marks. Native ATTACH/CHECK=1 and literal 6/2/1/0-row windows
  pass. Independent root source/raw audit (`0f26e3`) checks every generated
  tape/mark/EOF and first/later-prefix statistics; decoded MAP 2259/2293 and
  MAP_WITH_BUCKETS 2506/2540 bytes match across generated mark formats.
  Native rosters are 84/99 slots, not one shared layout. Source/runtime pins
  differ; no latest/all-version, compressed-byte parity or speed claim.
- Copy-only resealed middle Object 4 -> 3 changes decoded byte 1193 only.
  CHECK=1 is nonsemantic; selected local/native reads refuse, key/root controls
  pass. Same-column late/empty observations do not establish locality. No W269
  unsealed-control or granule-only-I/O claim; local preparation visits the grid.
- Fresh current-helper Variant/LC/static/Dynamic native/raw guards pass (249
  invocations / 996 raw files). All nine frozen W264 static files remain equal
  (17902 bytes); three user-owned specs and original 52 parts / 544 files /
  756378 bytes stay unchanged and excluded from staging.
- At W269, OPEN: typed-Dynamic Array(UInt8) under nonempty Array(JSON) on MRK3
  lacks a physical body-owner handler despite logical plan admission. Staged readback
  refuses with no publication/residue; this is safety, not capability closure.
  W270 above qualifies the finite named witness, not all recursive layouts.
  Bool/UInt64 framing is narrowly native-qualified. Next falsifier is a native
  positive for that broader body owner; Dynamic-owned JSON, advanced/chunked
  layouts and Compact MV/projection composition remain separate frontiers.
- Return pointers: [writer frontier](docs/COMPACT_PART_WRITER_FRONTIER.md),
  [project status](docs/PROJECT_STATUS.md) and
  [W269 evidence](.landmark/evidence/compact-part-writer-w269.json).
  Full goal ACTIVE; types/MV/projections before optimization, no <=10% speed
  claim. Local atomic commit only/no push. Refresh after relevant source/test/
  profile/compiler/runtime/capture drift, evidence loss or widening. Rollback:
  revert W269 only, preserve protected specs and original captures.

## Context-owned Compact Dynamic writer — W268

- VERIFIED / root adversary ROBUST over baseline
  `8007cf0d1f2f5c610e0552ee2968224879e0a799` within the finite context-bound
  Dynamic, plain-MRK3/MRK4 witness and exact cohorts (2026-10-12). Serial DEBUG
  and actual RELEASE each pass 66 paths / 478 examples: 202 writer, 108 LC,
  59 Variant, 109 Dynamic; zero failures/errors/pending. Held seals, one worker/
  thread, unchanged 12 GiB process-tree / 50%-free guards. No full-suite claim.
- Immutable own-file `CompactDynamicWriteContext` freezes exact site structures
  and full first-block statistics, not recomputed final-part statistics.
  Explicit `CompactPartColumn.dynamic_bulk` joins static inputs through a mixed
  own-file plan and the existing sole physical assembler. Reuse Dynamic serde,
  recursive prefix traversal and Variant framing; validate ordinary actual arms at the
  real site depth. No shared scalar codec, reader grammar or Wide-policy change.
- The ordinary-arm callback guard is not a blanket SharedVariant envelope
  refusal. Existing common envelope gates remain; only String/UInt64 shared
  payloads are native-qualified in W268. The mixed witness has an inserted
  UInt64 key plus Dynamic value columns, not arbitrary static-value interleavings.
- Native root `/private/tmp/crystal-click-w268-native.dfVKhU` (`b2623b`):
  79 invocations / 316 authenticated raw files. Two stock MRK4 modes read in
  Crystal; four generated cells ATTACH/CHECK=1 and literal 12/4/2/0 windows pass.
  Root raw audit (`bfcb65`) independently checks BASIC 629 / COMPACT 645 bytes,
  all 406 coordinates, two independent sites, late shared values and empty/
  NULL-only marks. Compression frames differ; no speed or physical-byte parity.
- Copy-only nested middle wire-version 4 -> 3 changes decoded byte 291.
  Unsealed ATTACH succeeds, CHECK fails data.bin checksum (code 40); resealed
  CHECK=1 does not prevent native code 117 / local CorruptPartError on selected
  middle reads. Native key/root middle and ctx last/empty, local key/root
  middle controls stay exact. Local outside-window/EOF traversal is not claimed.
- Fresh Variant (`0f367b` / `8ef175`), LC (`aab86e` / `c79cf8`) and static
  (`e777ef` / `5fba60`) native/root guards pass. Nine frozen W264 files remain
  equal (17902 bytes); three user-owned W263 specs and original 52 parts /
  544 files / 756378 bytes are unchanged and excluded from staging.
- Return pointers: [writer frontier](docs/COMPACT_PART_WRITER_FRONTIER.md) and
  [W268 evidence](.landmark/evidence/compact-part-writer-w268.json). Next:
  context-owned JSON writing, remaining layouts/profiles/combinations, Compact
  MV/projections, then measured optimization. Full goal ACTIVE; no full type
  parity, RSS or <=10% speed claim. Local commit only/no push. Refresh after
  relevant source/test/profile/compiler/runtime/capture drift, evidence loss or
  widening. Rollback: revert W268 only, preserve user-owned specs and captures.

## Bounded recursive Compact Variant writer lifecycle — W267

- VERIFIED / root adversary ROBUST over baseline
  `260599cd2ad058a602824f65f6ddcbbccd8a1677` within the finite BASIC/COMPACT,
  plain-MRK3/MRK4 witness and exact affected cohorts (2026-10-12). Serial DEBUG
  and actual RELEASE each pass 32 paths / 202 + 11 / 108 + nine / 59, zero
  failures/errors/pending. Held seals; no combined/full-suite/fresh-clone claim.
  One worker/thread, 12 GiB process-tree and 50%-free guards stay unchanged.
- Own-file discriminator-mode enum is bound through the public operation,
  immutable plans and encoded column. Default mode COMPACT, default marks
  MRK3. Reuse recursive one-granule logical encoding and existing framing
  adapter; aggregate all lanes/marks on both budget axes before adaptation.
  LC and Variant prefix roles remain distinct. One physical assembler owns
  all callbacks/marks/EOFs. No shared-codec/reader/Wide-policy change.
- Native root `/private/tmp/crystal-click-w267-native.HpgrTG` (`3c8695`):
  69 bounded invocations / 276 authenticated raw files. Two independently
  INSERTed stock MRK4 modes read in Crystal; four generated mode/mark cells
  ATTACH/CHECK=1 and literal 8/4/2/0-row windows pass. Independent root audit
  (`efa219`) finds identical decoded BASIC 673 / COMPACT 689 bytes, every
  140-position MRK4 grid and 15-position MRK3 projection. The 28-slot roster
  includes prefix-first ordering, inactive arms and zero-body nested marks;
  no virtual read-only null-map slot. Compressed frames differ, not speed parity.
- Resealed copy-only middle mode 1 -> 2 changes decoded byte 209. Native
  ATTACH/CHECK=1 pass; selected full/middle SELECT fail code 117, last/empty
  remain exact. Local unselected pk accepts, but local late payload rejects
  because LC preparation visits the whole grid. CHECK is not semantic proof;
  neither this guard nor recursive admission proves granule-only I/O.
- Fresh LC regression (`79b5f6`, root audit `f2fc01`): 33 / 132 raw files,
  same 601-byte tape, 55 MRK4 / 20 MRK3 positions. Static regression (`808eb3`,
  root audit `9a16b8`): 68 / 272, all nine frozen W264 files equal (17902 bytes).
  Protected three specs and original 52 parts / 544 files / 756378 bytes stay
  unchanged. Oracle/tooling corrections are not behavioral format REDs.
- Return pointers: [writer frontier](docs/COMPACT_PART_WRITER_FRONTIER.md) and
  [W267 evidence](.landmark/evidence/compact-part-writer-w267.json). Next:
  context-owned Dynamic/JSON writes, remaining layouts/profiles, Compact
  MV/projections, then measured optimization. Prior Wide/metadata support
  stays separate; full goal ACTIVE, no all-types/RSS/<=10% speed claim.
  Local commit only/no push. Refresh dependent evidence after relevant
  source/test/profile/compiler/runtime/capture drift, evidence loss or widening.
  Rollback: revert W267 only, preserve user-owned specs and captures.

## Bounded Compact LowCardinality writer lifecycle — W266

- VERIFIED / root adversary ROBUST over baseline
  `1b113ed1c8c1c0a3cd458e1d0dbbab64ef079d44`, finite plain-MRK3/MRK4 LC witness
  and exact affected cohorts (2026-10-12). Final serial DEBUG and actual RELEASE
  each pass 32 paths / 202 and 11 paths / 108, zero failures/errors/pending.
  Held production/source-test-script seals; no combined-executable/full-suite
  claim. Single worker/thread, 12 GiB process-tree and 50%-free guards unchanged.
- `CompactBinaryBulkCallback` separates physical prefix/body events from
  logical roles. `CompactEncodedColumn` reuses one-granule AdditionalKeysOnly
  calls with a cumulative budget; stateless encoding stays unchanged. One
  physical assembler emits repeated eight-byte LC prefixes, distinct empty
  dictionary-body slots, all MRK3/MRK4 positions and EOF pairs. No shared LC/
  String codec, Wide policy, reader grammar or publication primitive change.
- Independent stock/native witness: eight rows/four real marks, LC String,
  nullable LC keys and an Array LC site with an entirely empty middle child
  granule. Final root `/private/tmp/crystal-click-w266-full.mK58ZB` (`b14ff9`):
  33 bounded invocations / 132 authenticated raw files. Stock-to-Crystal reads,
  both generated formats ATTACH/CHECK=1 and literal 8/4/2/0 values pass. Root
  independently checks key/index associations and raw MRK3/MRK4 grids:
  same 601-byte decoded tape, all 55 MRK4 / 20 MRK3 logical positions (`925f3d`).
  Stock/generated compression frames differ (16/20), not speed/physical parity.
- Resealed copy-only middle root prefix 1 -> 2 changes only decoded byte 173.
  Local selected reader rejects its version; local unselected pk gives 103/104.
  Native ATTACH/CHECK=1 pass, full/middle SELECT give code 117 / invalid LC
  version, last/empty remain exact. Checksum success is not serde-state proof.
  First full tooling run stopped on a Ruby symbol/string size key mismatch,
  not native format failure; fresh-root corrected run passes.
- Prior static probe: 68 invocations / 272 authenticated raw files; all nine
  frozen W264 default-MRK3 files equal (17902 bytes, `58cfbe`). Local adversaries
  cover named-Tuple independent LC sites, all-empty children and repeated-prefix
  budgets. All 52 original captures / 544 files / 756378 bytes and three
  protected W263 specs remain unchanged and outside staging.
- Return pointers: [writer frontier](docs/COMPACT_PART_WRITER_FRONTIER.md) and
  [W266 evidence](.landmark/evidence/compact-part-writer-w266.json).
  Next: Variant/Dynamic/JSON writer lifecycle, remaining combinations/profiles,
  Compact MV/projections, then measured optimization. LC selected reads still
  replay whole-grid preparation. Prior Wide/metadata support is separate; full
  goal ACTIVE, no full writer parity, RSS or <=10% speed claim, local commit
  only/no push. Refresh after relevant source/test/profile/capture/compiler/
  consumer drift, evidence loss or widening. Rollback: revert W266 only.

## Bounded static Compact plain-MRK4 writer extension — W265

- VERIFIED / root adversary ROBUST over baseline
  `ba6fbf46b5344e48d7cb5896a9cb4e3d893d35dd` within the finite static/plain
  MRK3/MRK4 witness and declared guards (2026-10-12). Exact 95-path DEBUG:
  628 examples (`061657`). Same disjoint union in actual RELEASE: 32 paths /
  202 (`4aca62`) and 63 paths / 426 (`1f1a18`), all zero failures/errors/pending.
  No combined-RELEASE/full-suite claim; held production/source-test-script
  seals match across final runs. Two executables do not certify every
  cross-subset optimized/order interaction.
- One immutable write plan binds declaration order and physical callback slots.
  Static recursive serde stays shared; the neutral assembler owns granule ->
  column -> callback, compressed positions/fold and every zero-byte/EOF slot.
  Plain MRK4 is headerless, record width `16*S+8`, actual callback count `S`.
  `columns_substreams.txt` is exact staged metadata but intentionally absent
  from native checksums. Including it caused native CHECK code 226; source and
  separately INSERTed stock output refute that earlier checksum design.
- Fresh native root `/private/tmp/crystal-click-w265-native.BXzRsT`, result
  `cd5ab2`: 68 bounded invocations / 272 authenticated raw files. Default MRK3
  and explicit MRK4 ATTACH, active Compact eight rows/five marks, CHECK=1 and
  literal 8/4/1/0 reads pass. Independent stock MRK4 matches 8970 decoded bytes,
  saved/computed fold, all 85 logical positions and sidecar. Compression frame
  counts differ (282 vs 32), not a physical-byte or performance claim. Nine
  frozen W264 default-MRK3 files also match exactly (17902 bytes).
- Stale checksum: selected corrupted `pk` refuses, unselected `gap` accepts;
  native ATTACH succeeds, CHECK returns 0/code 40, full/middle SELECT raise.
  Fold-only poison accepts locally/natively. Resealed child coordinates and
  unchecked roster poison refuse locally but native ATTACH/CHECK and exact
  values pass. CHECK alone is not fold/association/sidecar proof.
- Publication cap RED is test-path calibration, not a Release-only production
  failure: one additional staging-path byte adds exactly `2+3*8=26` retained
  bytes (`43122c`, repeat 9). Source-derived maximum suffix slack changes only
  the test; the direct eight-slot-pass/17-slot-fail discriminator and production
  limits stay unchanged. Corrected RELEASE publication binary passes 32 repeats
  of two examples, not 64 independent cases. Refusal captures cumulative
  progress, real opened-reader prefix/17-slot grid and owned-stage cleanup.
- Source/runtime revisions remain distinct pins; root independently checks
  actual native records, byte/coordinate oracles, source, corrupt controls and
  held seals. Same-lineage Luna review is correlated. Three user-owned specs
  remain untouched/outside staging; two are exact-cohort local prerequisites.
- Return pointers: [writer frontier](docs/COMPACT_PART_WRITER_FRONTIER.md) and
  [W265 evidence](.landmark/evidence/compact-part-writer-w265.json).
  Next: per-granule stateful lifecycle/context-owned Dynamic/JSON and remaining
  types/profiles, then Compact MV/projection composition and measured optimization.
  Prior Wide/metadata MV/projection qualification is not replaced. Full goal
  ACTIVE; no full writer parity, RSS or <=10% speed claim; local atomic commit
  only, no push. Refresh after source/test/profile/capture/compiler/consumer
  drift, temporary-evidence loss or scope widening. Older records are historical.

## Bounded static Compact MRK3 physical writer — W264

- VERIFIED / root adversary ROBUST over baseline
  `b91dafb547ba77e0667e936cd86ec5ae3687bbb3` within the declared static/plain-MRK3
  writer and finite eight-column native witness. Exact 92-path DEBUG: 620
  examples. Same disjoint union in actual RELEASE: 29 paths / 194 and 63 paths /
  426 examples; overlapping W264/W260 boundary: 37 separately, all zero failures/
  errors/pending. Combined RELEASE compile hit the unchanged 12 GiB RSS guard
  before tests, not test GREEN or runtime memory evidence.
- Reuse recursive logical codecs, ordered physical roles and neutral checksum/
  index/exclusive-publish helpers. Assemble granule -> column -> callback into
  shared LZ4 `data.bin`; retain zero-byte callbacks and global saved pairs.
  Complete plain MRK3, metadata, checksum-fold and staged typed readback precede
  publication. Old Wide aliases preserve bytes, stage prefix and refusals.
  Exact Map(String, UInt64) typed conversion preserves order/duplicates/raw
  String bytes/MAX UInt64; no generic carrier-gate bypass.
- Behavioral REDs expose caller alias publication, post-open grid allocation,
  missing exact Map carrier and undercounted physical workspace. The calibrated
  old observer reaches callback three (`420091`); full-workspace preflight
  refuses before the value window at callback two (`2cdd57`). Transport bounds
  cover their declared owners, not every allocation, transitive capacity or RSS.
- Final fresh native probe (`13b17e`) records 33 bounded raw invocations in
  `/private/tmp/crystal-click-w264-native.RyQZdG`. Separately INSERTed stock
  Compact and generated part have the same 8970-byte decoded tape and saved/
  computed fold. Generated ATTACH / active Compact / CHECK=1 / literal 8/4/1/0
  reads pass; `data.bin`/`data.mrk3` stay unchanged, while native metadata adds
  `invalidated_system_columns.txt`. Stale checksum gives CHECK=0. Fold-only
  poison gives CHECK=1 and unchanged rows. Resealed mark poison gives CHECK=1
  but CorruptPartError publicly and native SELECT code 33. CHECK alone is not
  structural/fold proof. Earlier probe stops are INCONCLUSIVE, not format RED.
- Source/runtime pins are distinct; native DDL explicitly requests MRK3 because
  current per-substream default is MRK4. Root verifies actual source, raw native
  observations, corrupt controls and source seals; Luna review is correlated.
  Protected specs and original native captures stay unchanged and uncommitted;
  two protected specs remain exact-cohort local reproduction prerequisites.
- Return pointers: [writer frontier](docs/COMPACT_PART_WRITER_FRONTIER.md) and
  [W264 evidence](.landmark/evidence/compact-part-writer-w264.json). Next: MRK4,
  stateful/context-owned Dynamic/JSON, remaining layouts/types and Compact
  MV/projections; then measured optimization. Goal ACTIVE, no <=10% speed,
  full-suite or full writer-parity claim; atomic local commit only, no push.
  Refresh after source/test/profile/capture/compiler/consumer drift or widening.
  Older checkpoints below remain revision-scoped history.

## Bounded recursive/public/offline Compact JSON readers — W263

- VERIFIED / root adversary ROBUST over `39b16a039e78806be3df4a9f31e0b198055b0160`
  within the unchanged 48-part/four-declaration capture. Exact 63-path cohort:
  426 examples in each serial DEBUG/actual RELEASE mode, zero failures/errors/
  pending. Focused native/adversary run: 65; narrow Dynamic DDL cohort: ten.
  Complete root diagnostic: 48 layouts/native rows and 48 readers / 192
  operations pass. Production/source-test-script seals match across final runs.
- Root JSON, Array(JSON), Array(Tuple(doc JSON, slot UInt8)) and Tuple(left JSON,
  right JSON) preserve existing public carriers, caller column order and
  Compact-only offline cumulative limits. Independent site prefixes/grids and
  exact selected parent lifecycle retain original whole-data coordinates;
  existing logical codecs are reused. Seventeen new adversaries cover count/
  association, callback/byte/column/mark ownership, later corruption and budgets.
- Refuted fixture route: Advanced raw-tape re-encoding with only outer mark
  remapping invalidates inner pairs. In-place LZ4 edits also fail safe incomplete/
  aliased-byte checks. Those refusals are not count-mismatch proof. Final MAP
  MRK3 copy changes only two logical size words, remaps all outer marks and
  authenticates the entire intended tape before independent row comparison.
- W257's old whitespace-Dynamic guard is independently RED on unchanged HEAD;
  W262 already admits that spelling. The narrow comparison uses the descriptor
  only when it matches the selected type. Exact whitespace-positive transform/
  detached-part readback and real unsupported/ambiguity guards pass. Not a new
  native server cross-read. First RELEASE exit 143 has no test result; only
  timeout increases for the successful retry, all safety guards remain.
- Root checks actual sources, native/literal oracles, adversaries and final
  unchanged seals; Luna evidence is correlated. Original captures, frozen
  positive pair and three protected user-owned specs stay untouched. Protected
  inputs remain outside the commit; exact-cohort reproduction needs them.
- Open: repeated whole-grid preparation under cumulative transport limits;
  topology admission does not cover arbitrary Object inner roles. No all-zero
  child-mark witness, arbitrary owners/buckets/profiles, compressed marks,
  mixed Wide/Compact JSON values, Compact writer or scale/speed claim.
- Return pointers: [recursive/public evidence](.landmark/evidence/compact-recursive-json-public-w263.json)
  and [W263 frontier](docs/COMPACT_JSON_READER_FRONTIER.md). Next proposed storage
  phase: static MRK3 writer, MRK4, then context-owned Dynamic/JSON. Reuse logical
  serde/role plans/publication, not compressed Wide lane envelopes. Full types,
  MV/projections and later performance remain required. Goal ACTIVE; atomic
  local commit only, no push. Refresh after source/test/profile/capture/compiler/
  consumer drift or scope widening. Older checkpoints below are historical.

## Compact root JSON MRK3 bucketed MAP and Advanced shared layouts — W263

- VERIFIED / root adversary ROBUST over `d8d150479d030b52f71c86279a9b55f8f00907b1`
  within twelve new plain-MRK3 root cells: Object wire v4 / Dynamic v3,
  SharedData v1/v2/v3, two buckets, S0/S1 and BASIC/COMPACT. Final exact 47-path
  cohort: 308 examples in each serial DEBUG/RELEASE mode, zero failures/errors/
  pending. Final authenticated diagnostic: 48 layout/native-literal checks and
  48 readers / 192 operations pass, exit 0. Internal finite matrix only.
- Unchanged native RED first observes twelve explicit capability errors. The
  first candidate exposes four premature MAP schedule binds and four fixed-S0
  nested String profile errors. Fresh bulk settings do not replace the retained
  Dynamic serialization profile; native S1 uses UInt64 raw byte sizes and raw
  bytes without NUL terminators. Two frozen positive files retain their hashes.
- Existing logical codecs/decoders remain. MRK3 adds bucket-local MAP framing,
  an own-file Advanced parent-lane grammar and authenticated positional spans.
  The source's seven lanes per bucket plus Copy are contiguous even when
  CHUNKED; saved pairs corroborate grammar, not delimit it. Ordinary MAP binds
  once in its materializer; Advanced binds only after authenticated preparation.
- Measured guard RED accepts another/out-of-grid mark and rejects another column
  only at a later roster comparison. The metadata-only fix checks raw column,
  escaped root prefix and exact saved selected slot before publication. Fifteen
  adversaries pass, including both logical preflight limits and unauthenticated
  nonpublication. Auth/raw byte-charge delta is body slice size, not zero.
  One-bucket refusal is a sealed-scope guard, not body contradiction evidence.
- Root checks actual sources, independent literal/bit oracles and final unchanged
  seals; Luna evidence is correlated. All 504 original native files, sibling
  manifests and three protected specs remain unchanged. No public/recursive JSON,
  arbitrary buckets/profiles, compressed marks, Compact writer or speed claim.
- Return pointers: [MRK3 shared-layout evidence](.landmark/evidence/compact-static-json-mrk3-shared-layouts-w263.json)
  and [W263 frontier](docs/COMPACT_JSON_READER_FRONTIER.md). Next: recursive/public/
  offline JSON, then static MRK3 writer, MRK4 and context-owned Dynamic/JSON.
  Reuse recursive logical serde, not Wide lane envelopes. Full types, MV/
  projections and later performance remain required. Goal ACTIVE; atomic local
  commit only, no push. Refresh after source/test/profile/capture/compiler/
  consumer drift or widening. Older sections are revision-scoped history.

## Compact root JSON MRK4 bucketed MAP and Advanced shared layouts — W263

- VERIFIED / root adversary ROBUST over `0e75688f40eea66d6731f2836e8068f68e28e5b5`
  within eight additional native MRK4 root cells: Object wire v4, SharedData
  v1 MAP_WITH_BUCKETS or v2 ADVANCED, two buckets, S0/S1 and BASIC/COMPACT.
  Existing recursive codecs/owners are reused; no public or writer admission.
  Exact 45-path cohort: 273 examples in each serial DEBUG/RELEASE mode, zero
  failures/errors/pending, unchanged production/source/test/script seals.
- Four native MRK3 guard failures refuted the schedule-only containment and
  the claim that named Tuple fields would force an earlier Unsupported role.
  Both buckets emit the same logical MAP roles; single-map state rejects the
  second sizes lane as Corrupt. The reader now refuses non-MAP SharedData
  before MRK3 body capture. Final diagnostic: all 48 layout/native-row checks
  pass, 36 readers pass, twelve MRK3 cells explicitly refuse Unsupported.
- Fourteen adversaries check exact reordered rosters, checksum-valid late
  structure poison, deferred selected-mark inner String corruption and
  rejected bucket-count change. An early test inspection tried to parse
  relabeled id bytes as Object; corrected fixture inspection, not production.
  Native mutation copies preserve outer extents/frame geometry and remap
  Advanced saved pairs before same-length poison. MRK4 MAP EOF preparation
  does not validate shared-value String-v0 envelopes or inner semantics.
- Final copy-only two-predicate gate reversal restores eight Unsupported
  errors with all 41 controls passing; the new MRK3 guard stays intact.
  Root checks actual source paths, independent literals and finite guards;
  same-lineage Luna review is correlated. Original captures/siblings and three
  protected specs remain unchanged. No full-suite or memory/performance claim.
- Return pointers: [shared-layout evidence](.landmark/evidence/compact-static-json-mrk4-shared-layouts-w263.json)
  and [W263 frontier](docs/COMPACT_JSON_READER_FRONTIER.md). Next: twelve MRK3
  non-MAP cells and recursive/public/offline qualification, then the separate
  Compact writer backend. Mixed-version marks, arbitrary buckets, remaining
  types/MV/projections and performance stay open. Goal ACTIVE; local atomic
  commit only, no push. Refresh after source/test/profile/capture/compiler/
  consumer drift or widening. Older checkpoints below are revision-scoped.

## Compact root JSON propagated String-v1 and EOF extent guard — W263

- VERIFIED / root adversary ROBUST over `5da83124018ba422f04e575cfcd318720901906f`
  within 28 authenticated existing-layout root cells: MAP Object/Dynamic v1/v2/v3
  on plain MRK3/MRK4 and v3 ADVANCED_CHUNKED on plain MRK4, S0/S1 and
  Variant-BASIC/COMPACT. Final serial DEBUG/RELEASE: exact 43-path cohort,
  251 examples per mode, zero failures/errors/pending. Not public or recursive
  JSON, offline admission, a Compact writer or full 48-cell GREEN.
- Root JSON's ordinary String-v1 comes from authenticated propagated metadata;
  nominal descriptor children omit its typed/discovered paths. Object shared
  MAP/Copy keeps default String-v0. Complete/WithSizeStream ordinary size/data
  lanes are checked after preflight and before publication by an own-file guard:
  adjacent owner/path/logical roles, exact canonical callback names, whole LE
  UInt64 words and subtractive exact payload exhaustion. No value decoding or
  repeated byte charge. PrefixOnly recursive consumers stay unchanged.
- Refuted route: logical `.string_sizes/.data` suffixes are not native callback
  spellings `.size/bare_name`; two positive unit errors exposed the candidate's
  false pairing constraint. Corrected pairing preserves all native controls.
  Four authenticated late-mark MAX/overrun/underconsumption/SharedVariant size
  poisons now refuse at EOF; framed inner BinaryValue poison stays deferred.
  Extent is not occurrence cardinality; additional zero entries may pass EOF.
- Final copy-only profile reversal restores 14 profile assertion failures;
  removing only the guard call restores 4 native no-raise failures while 13
  direct guard cases and 2 native controls pass. Root checks actual diffs,
  independent literal oracles and unchanged production/test seals; Luna review
  is correlated. All 504 original capture files, sibling manifests and protected
  specs remain unchanged. Mutation helpers qualify selected root pairs only.
- Final authenticated diagnostic: 48 layout/native-row successes, 28 readers
  pass, 20 explicit capability refusals (12 MRK3 non-MAP; 8 MRK4
  MAP_WITH_BUCKETS/ADVANCED). Next: separate eight-cell MRK4 RED, then remaining
  layouts and recursive/public/offline consumers. Compact writing needs a
  physical coordinator; MV/projections and later performance remain required.
  Goal ACTIVE; local atomic commit only, no push or speed claim. Refresh after
  source/test/profile/capture/compiler/consumer drift or widening. Return pointers:
  [String-profile evidence](.landmark/evidence/compact-static-json-string-profile-w263.json)
  and [W263 frontier](docs/COMPACT_JSON_READER_FRONTIER.md).

## Bounded internal MRK3 COMPACT Dynamic frames — W263

- VERIFIED / root adversary ROBUST over BASIC/NULL checkpoint
  `af32c8dfc7fb083c0c5de6144c0675376056deaa`: six stock Object-v1/Dynamic-v1/
  MAP/S0/COMPACT rows form mixed, uniform-NULL and uniform-String two-row marks.
  Unchanged production first refused the valid COMPACT mode at EOF; the BASIC
  sibling passed preparation as a control.
- One private MAP framer uses the existing discriminator frame validator and
  recursive value codecs. Consume exactly one frame with its exact mark rows;
  NULL 255 contributes no arm occurrence. Every represented row still consumes
  logical budget; all empty arms and the following MAP callbacks remain events.
  No tag vector, new public API, recursive/offline admission or Compact writer.
- Root executes seven focused DEBUG cases and the exact 39-path / 189-example
  cohort in serial DEBUG and RELEASE: zero failures/errors/pending. Independent
  raw tapes, prefix statistics, eight ordered callbacks and body deltas 20/19/21
  qualify full/single/cross-mark/EOF behavior. Unknown mode/format, zero/mismatched
  frame rows and mixed/uniform tag 254 refuse before prepared publication.
- Later all-NULL corruption refuses at EOF. A final-mark-only compressed-frame
  corruption leaves the earlier physical window readable but also refuses EOF.
  A one-line copy-only uniform-tag undercharge fails the exact 19-versus-18
  all-NULL budget gate; the other six controls pass. Test compiler/iterator/message
  corrections were instrument repairs, not capability evidence. Original 504-file
  capture, both sibling capture pairs and protected specs remain unchanged.
- Return pointers: [COMPACT evidence](.landmark/evidence/compact-static-json-mrk3-compact-w263.json)
  and [W263 frontier](docs/COMPACT_JSON_READER_FRONTIER.md). Older checkpoint
  refusals below are revision-scoped history. Next: remaining JSON profiles and
  recursive/public/offline qualification. Compact physical writing is a separate
  backend; MV/projections and performance remain required. Goal ACTIVE; local
  atomic commit only, no push. Refresh after source/test/profile/capture/compiler/
  consumer drift or widening. Same-lineage Luna review is correlated.

## Bounded internal MRK3 BASIC Dynamic NULL — W263

- VERIFIED / root adversary ROBUST over `87fd164189d31adee3253daaa1e28124d8a9c62c`:
  a separate four-row stock Object-v1/Dynamic-v1/MAP/S0/BASIC part has mixed and
  all-NULL two-row marks. Unchanged production first refused valid tag 255.
- The existing MAP grammar walker skips NULL only for canonical arm counts,
  still charges every row and retains both empty arm callbacks plus the following
  16/0/0-byte MAP callbacks. The reserved sentinel bounds the roster at 255;
  unknown modes are corrupt, while the genuine stock COMPACT sibling stays
  unsupported. No new serializer, public API or recursive/offline admission.
- Root executes five new, 155 affected, 19 native MAP/CHUNKED and three unchanged
  original stock-oracle examples in each serial DEBUG/RELEASE mode: all pass with
  zero failures/errors/pending. Complete raw-prefix/body literals are independent
  of the grammar walker. Native NULL display `None` is a runtime observation,
  not a source/runtime revision-identity claim.
- A body-budget prediction first missed the three charged prefix lookups;
  source review corrects the deltas to 20 mixed / 19 all-NULL. A one-line copy-only
  non-NULL-charge mutant fails the exact mixed assertion, with four other controls
  still passing. Late discriminator faults do not publish prepared state. All 504
  baseline files and all three protected specs remain unchanged.
- Return pointers: [NULL evidence](.landmark/evidence/compact-static-json-mrk3-null-w263.json)
  and [W263 frontier](docs/COMPACT_JSON_READER_FRONTIER.md). Refresh after
  source/test/profile/consumer drift. Next: valid COMPACT framing before widening
  remaining profiles and recursive/public/offline consumers. Goal ACTIVE;
  MV/projection and later performance remain required; local commit only, no push.

## Bounded internal MRK4 ADVANCED_CHUNKED root JSON — W263

- VERIFIED / root adversary ROBUST for the stock V3/Dynamic-v3/CHUNKED
  MRK4/S0/BASIC root over `5605a70259f2a03fe79c050593aee00c669bb62b`:
  eight literal rows, four two-row marks, two buckets and two chunks/bucket/mark.
  Three named internal roots are now qualified; no general JSON/public admission.
- One authenticated Compact context preserves the complete 30-event root roster,
  empty callbacks, cumulative path intervals and original whole-data saved pairs.
  The private-constructor owner derives ordinary streams and raw shared preparation
  only from its completed source. Advanced holders are request-local: full-column
  structural preparation repeats at EOF and across calls; only selected values
  decode. MAP's qualified stream-only cache remains unchanged.
- Root executes 11 focused, 155 affected and eight native MAP examples per
  serial DEBUG/RELEASE mode, zero failures/errors/pending; the unchanged original
  V3 oracle passes both. Same-budget foreign framer, unfinished capture, forged
  supplied and retained roles refuse. Private `new` blocks a cross-source attack;
  removing only privacy in a copy admits its type-check. The isolated same-object
  finite-counter reset makes only the final aggregate-cap assertion fail.
- A test-copy frame-boundary error came from missing nested saved-pair remaps,
  not semantic preparation. The corrected helper verifies all rewritten pairs
  and outer logical intervals. The well-framed inner Copy poison prepares at EOF,
  leaves an unselected later mark readable and refuses on poisoned selection.
- Retained-owner estimates count Compact capture slices/context/shards, not
  complete transitive metadata/hash allocation, decoder peaks or RSS. No
  allocation ceiling, thread-safety, full-suite/matrix or speed claim. Parts
  remain quiescent; failed operations are discarded. Protected specs are unchanged.
- Return pointers: [CHUNKED evidence](.landmark/evidence/compact-static-json-mrk4-chunked-w263.json)
  and [W263 frontier](docs/COMPACT_JSON_READER_FRONTIER.md). Next: valid MRK3 NULL
  255 and remaining representations, then the unchanged recursive/public/offline
  matrix, remaining types and MV/projections. Goal ACTIVE; optimization deferred;
  local atomic commit only, no push. Refresh after source/compiler/profile/
  consumer/capture/pin drift or widening. Same-lineage Luna review is correlated.

## Bounded internal MRK3 MAP root JSON extension — W263

- VERIFIED / root adversary ROBUST for the stock V1/Dynamic-v1/MAP MRK3/S0/BASIC
  root over `d85572848cfccee65d47ac15e0a849c0fce1cd4a`: eight literal rows and
  four two-row marks. The prior V2 MRK4 cell remains covered; two of three
  mandatory internal roots are now qualified, not all JSON or public APIs.
- A transactional Compact-only grammar seam commits consumed prefixes, not the
  unlabelled remainder. A paired role walker derives body extents without value
  decoding or fake physical names; MRK4 retains exact named event boundaries.
  Complete statistics, EOF-first preparation, stream-only caching, detached
  metadata and one request budget remain intact.
- Root executes 155 affected and eight explicit native examples in each serial
  DEBUG/RELEASE mode, zero failures/errors/pending. The unchanged original V1
  oracle passes in both modes. Checksum-valid Object-count and MAP-size corruptions
  refuse before values. Temporarily resetting implicit budgets per mark makes
  the calibrated aggregate refusal test fail; the reader is restored exactly.
- Qualification is narrow: valid Dynamic NULL 255 is currently unsupported and
  misclassified as corruption. MAP preparation validates outer nonempty String
  envelopes, not their nested semantic values. No allocation/RSS, full-suite,
  performance or general MRK3/layout claim follows from this stock cell.
- Return pointers: [MRK3 evidence](.landmark/evidence/compact-static-json-mrk3-map-w263.json)
  and [W263 frontier](docs/COMPACT_JSON_READER_FRONTIER.md). Next: stock advanced
  multi-chunk MRK4 preparation and request-budget lifetime, remaining valid
  representations, then unchanged 48-cell/public/recursive gate. Goal ACTIVE;
  performance deferred, local atomic commit only, no push. Refresh after
  source/profile/consumer/test/capture/pin drift or scope widening.

## Bounded internal MRK4 MAP root JSON reader — W263

- VERIFIED / root adversary ROBUST for one stock V2/Dynamic-v2/MAP MRK4/S0/BASIC
  root cell over advanced-phase commit `959252abcac084d4c399ad16113d545460c9f57d`.
  Eight literal rows, four two-row marks and sixteen named callbacks qualify
  the internal reader, not general JSON/public/typed/offline admission.
- Separate manifest/framer/schedule/prepared-context/materializer/reader owners
  reuse serde, keep static sites keyless, retain full prefix statistics and parse
  the complete selected column before selected ObjectDocument values. No cached
  documents, fake Dynamic keys, Wide registry or rebased coordinates.
- Root executes 149 affected examples and four explicit native examples in each
  serial DEBUG/RELEASE mode, zero failures/errors/pending. Late checksum and
  valid-metadata callback reorder refuse; metadata snapshots remain detached.
  Finite prep+single caps admit individually but aggregate selection refuses.
  Temporarily resetting budgets makes that test fail; production hash is restored.
- Extra-newline metadata and aggregate>prep calibration errors were instrument
  diagnostics, not capability evidence. Workspace is an estimate only; caller
  handoff, failed-operation discard and quiescent-part assumptions remain.
- Return pointers: [MAP evidence](.landmark/evidence/compact-static-json-mrk4-map-w263.json)
  and [W263 frontier](docs/COMPACT_JSON_READER_FRONTIER.md). Next: MRK3 grammar
  extents and advanced multi-chunk EOF preparation with explicit per-request
  budget lifetime, then all three roots and unchanged 48-cell/public/recursive
  gate. Goal ACTIVE; performance deferred, local commit only, no push. Refresh
  after code/profile/consumer/tests/capture/pin drift or scope widening.

## Advanced Object inline preparation/value phase split — W263

- VERIFIED / root adversary ROBUST within one authenticated inline v2/v3 mark
  over `8cdd10209f65b1556bb1593c78f93dee53cbbe51`. Raw bucket/Copy preparation
  retains original coordinate owners and exact chunk-header spans; value decode
  reuses the existing codec and exact read-operation budget.
- Root observed complete cross-source artifact substitution through public seal;
  Copy-only replacement was already rejected and did not establish the failure.
  Source-only holder construction plus private seal/initializer fixes that
  boundary. Both external seal and generated new have executed private-access
  compile witnesses, separately from runtime positives.
- A clean staged-source export, excluding pending MAP/prefix edits, passes the
  exact 21-file / 145-example cohort in serial DEBUG and RELEASE, zero failures/
  errors/pending. Semantic-delay, foreign-owner, fresh-budget and detached-Copy
  controls pass; source hashes stay unchanged. Luna review is correlated.
- No raw Compact/root/native/public JSON qualification, cross-operation rebinding,
  full workspace/RSS, thread-safety or speed claim. Failed operations are discarded.
  Return pointers: [phase evidence](.landmark/evidence/object-shared-advanced-preparation-w263.json)
  and [W263 frontier](docs/COMPACT_JSON_READER_FRONTIER.md). Next: qualify the
  bounded MRK4/MAP staging reader, then complete all three native roots and the
  unchanged 48-cell recursive/public/offline target. Full goal ACTIVE; performance
  deferred, local commit only, no push. Refresh on source/compiler/owner/budget/
  consumer/test drift or scope widening.

## Split Object chunk-header spans — W263

- VERIFIED / root adversary ROBUST within the callback-local metadata seam
  over `300dccb5bc86c6896ce25cc43baaaf859a8decd2`. The old record API and new
  own-file span value share one generic parser; allocation capacity/order and
  inherited budget charges remain unchanged. No per-chunk callback is invented.
- Root observed missing-API compile RED before production edits. Independent
  literals pin [0,2)/[2,16), multibyte [0,3)/[3,137), suffix pairs, truncation,
  and caller-prepaid prefix + once-only suffix charges. Final serial 20-file
  cohort passes 140 examples per DEBUG/RELEASE mode, zero failures/errors/
  pending, with source hashes unchanged across both executions. The cohort
  includes separately uncommitted reader-prefix seams, indexed explicitly.
- Span offsets are within the one original StructurePrefix buffer. The value
  alone does not authenticate a physical callback, grid or saved-pair target.
  No CHUNKED value, root/native/public JSON, full-suite, RSS or speed claim.
- Return pointers: [span evidence](.landmark/evidence/object-shared-chunk-spans-w263.json)
  and [W263 frontier](docs/COMPACT_JSON_READER_FRONTIER.md). Next: finish the
  streams-only internal reader, then all three native roots and unchanged
  48-cell recursive/public/offline gate. Goal ACTIVE; performance deferred,
  local commit only, no push. Refresh after parser/budget/consumer/test drift
  or scope widening; do not confuse missing raw captures with success.

## Preframed Object callback source and keyless prefix — W263

- VERIFIED / root adversary ROBUST within single-owner preframed cursor and
  existing inline-regression scope over `271c5abc2a749ad658a94f2a65dd84226725d367`.
  The exact 18-file cohort passes 131 examples per DEBUG/RELEASE mode under the
  unchanged serial guard, zero failures/errors/pending. Not the full suite.
- Own-file source/prefix/reader owners reuse recursive serde. Literal full
  Object/Dynamic statistics and inherited-depth controls pass. Static sites
  remain keyless; real Dynamic children keep scoped keys and legacy registries.
- Root REDs establish caller-budget-before-take, exact foreign-plan refusal
  in capture/decoder/materializer, and same-source parser reservation. Rescued
  nested re-entry cannot release the outer reservation or consume a second
  duplicate-name event. Root executed both final modes; Luna review is correlated.
- No raw mrk3-tail framing, Complete static body GREEN, parser-budget/metadata
  rollback, immutable-array proof, thread safety, public/native admission or
  performance claim. Failed operations are discarded; statistics offsets and
  consumed-prefix retention remain obligations for the actual Compact reader.
- Return pointers: [checkpoint evidence](.landmark/evidence/compact-object-callback-prefix-w263.json)
  and [W263 frontier](docs/COMPACT_JSON_READER_FRONTIER.md). Refresh after source,
  tests, profile or consumer drift/widening. Next: three native root witnesses,
  then unchanged 48-cell recursive/public/offline qualification. Goal ACTIVE;
  memory/performance deferred, local atomic commit only, no push.

## Compact JSON native multi-chunk baseline — W263

- VERIFIED / root adversary ROBUST for baseline instrumentation only, over
  coordinate commit `820050f761a7f388d89fbd5a9a1820c304229eec`. The DEBUG helper
  and fresh guarded 48-cell oracle pass; public JSON remains rejected. Root
  checks 504 live file hashes/sizes, 48 raw CHECK successes, 384 native rows,
  all six persisted Object/shared triples and the exact 384/144 refusal widths.
- Actual mrk3 whole-column tapes agree with ordered mrk4 callbacks. Five Object
  sites retain full static structure statistics, persisted one-row chunk
  records and a multiple-chunk mark each. Outer Array size witnesses come from
  their real UInt64 callbacks and match independent per-parent literal counts.
  Paired reports reuse the mrk4 witness; they are not independent replications.
- Three isolated report seeds reject same-total reordered Array sizes, merged
  chunks and a reordered full callback roster. This qualifies the instrument's
  sensitivity, not production JSON framing or corruption behavior.
- The disappeared native runtime is recovered from the immutable official
  artifact with unchanged carrier/expanded/stripped identities. No new runtime
  pin, source/build equivalence, release helper, JSON GREEN or speed claim.
- Return pointers: [native baseline evidence](.landmark/evidence/compact-json-w263-native-baseline.json)
  and [W263 frontier](docs/COMPACT_JSON_READER_FRONTIER.md). Next: sealed keyless
  prefix/Compact framer/internal-reader checkpoint, then the unchanged full
  recursive/public/offline target. Source, instrument, profile, pin or capture
  drift reopens evidence; no push and full goal ACTIVE.

## Compact Object saved-pair coordinate prerequisite — W263

- VERIFIED / root adversary ROBUST within the finite piecewise-path scope over
  `efb84e8d96a378e4833b8ca63a9f5fa16743d78e`. The common coordinate contract
  keeps the concrete Wide API; the own-file Compact owner resolves original
  data.bin pairs without rebasing or inventing a Wide lane.
- Exact slot, saved grid interval and fresh payload authentication reject
  fabricated shards. Ordered non-contiguous and multi-slot paths, empty
  intervals, foreign site identity, altered callback bytes and final/non-final
  terminals are exercised. Logical census includes retained frame descriptors
  and shard objects/bytes/names, not allocator capacity or RSS.
- Four focused examples pass; the exact 12-spec W240/W259/W260/W262/W263 cohort
  passes 90 examples in both DEBUG and RELEASE under the unchanged serial
  180-second / 12-GiB guard, zero failures/errors/pending. Not the full suite.
  Root fixed two instrument/compiler issues before GREEN: abstract Int in a
  generic Tuple and mutation through a read-only String slice. Neither initial
  failure qualified coordinate behavior.
- Compact JSON/Object remains rejected publicly. The new internal-reader
  test gives the exact missing-API compile RED. The 48-part/504-file native
  baseline was authenticated live; new multi-chunk collector execution and
  full-statistics Object reader GREEN remain open. Array/Tuple forwards the
  Compact PREFIX/PREFIX_EMPTY settings to static child Object sites; the
  stats-free inline Dynamic-JSON parser is not the static Compact parser.
- Return pointers: [W263 frontier](docs/COMPACT_JSON_READER_FRONTIER.md),
  [coordinate evidence](.landmark/evidence/compact-object-coordinate-w263.json).
  Source/test/tool/coordinate-consumer drift, capture loss or widening reopens
  dependent evidence; refresh exact modes and the affected falsifiers.
- Next: keyless common Object prefix, a genuinely Compact callback framer and
  prepared reader, then recursive/public/offline qualification over all 48
  native cells. Full goal ACTIVE, performance deferred; no push or speed claim.

## Context-owned recursive Compact Dynamic reader — W262

- VERIFIED / root adversary ROBUST within the finite Default/plain-mark target
  over `30818166dc9651b65ad867aecfe98c13b670e74a`, after the live-baseline
  accounting falsifier and final two-mode refresh. Own-file learned
  prefix traversal, immutable prepared context and reader reuse the shared
  Compact lifecycle normalizer and BinaryBulk decoder, including empty child
  callbacks and partwide frozen ordinary rosters. No per-product value serde.
- Root baseline RED: eight stock cells, 16 public UInt64 positives and 48
  intentional Dynamic refusals. Independent raw prefix instrument observes
  96 wire-v4 callbacks and passes 3 positives/14 framing negatives; one INSERT
  does not measure freezing across separate writer input blocks.
- Final exact nine-spec roster: 80 examples in each DEBUG/RELEASE mode with
  the native accounting fixture explicitly enabled (79 portable examples),
  zero failures/errors/pending; both helpers built and fresh eight-cell native
  matrices passed literal/window/EOF-first/public/offline assertions. All
  84 part-file pairs / 36,628 bytes agree across modes. Root capture closure:
  234 regular files / 18 manifest-bound native aliases unchanged; helper
  semantics agree. Auditor is not a second codec or independent CityHash.
- Root's DEBUG-compiled public instrument ran against both final captures:
  later wire-version corruption refused four EOF/empty requests per capture;
  injected retained logical estimates refused two aggregate-limit requests
  per capture. Clean positives and original-byte preservation pass. This
  qualifies public accounting, not RSS, allocator capacity or preallocation.
- Corrected obligation: separate base + physical and physical + peak checks
  missed the simultaneous sum. Root's native RED measured the missing
  2,634-byte live-reader base; a checked observer wrapper passed the same
  regression, then both modes/native matrices were refreshed. Across-part
  cached aggregate limits remain outside this single-part logical guard
  qualification; neither RSS nor allocator capacity is covered.
- Refutations: raw ATTACH DDL whitespace differs from canonical columns.txt;
  the bounded offline bridge keeps strict owner/raw metadata unchanged. The
  newly admitted whitespace route replaces one inherited W220 expectation,
  retaining malformed/reordered/default-cap refusals. Ruby Float64 wire-hex
  versus numeric-bit-hex was an oracle error, not a serde error; four positive
  and three mismatch controls pass before fresh native requalification.
  Native table/metadata aliases refuted the private auditor's no-links-anywhere
  assumption; exact allow-list repair passes three positives/five negatives
  and detects raw link-target replacement without traversing aliases.
- Global profiles remain narrower than CH's recursive effective settings:
  Tuple passes settings, Dynamic may reset them. Valid mixed String-v1/v0
  trees are refused; fix through per-node context, not product-specific serde.
  Full-grid prefix preparation is not lazy access or complete future-payload
  authentication. Quiescent parts/trusted ancestry remain assumptions.
- Return pointers: [W262 frontier](docs/COMPACT_DYNAMIC_READER_FRONTIER.md),
  [root evidence](.landmark/evidence/compact-dynamic-reader-w262.json).
  Separate comparison/runtime pins: `ed30948f095ecb70679986d7d60e27ad770ae27a`
  / `d9bcb5ab007f0f6299f7f973f2642245bab3d028`. Source/test/helper/oracle/tool/
  profile/consumer drift, widening or capture loss reopens affected evidence;
  refresh exact modes, fresh native matrices and affected negative controls.
- Next: Compact JSON/Object prepared binding; remaining aggregate/SAF/QBit/Geo
  layouts/effective profiles, parent `.proj` authentication and composition,
  general keys/partitions/facade decomposition. Full all-types/MV/projection
  goal ACTIVE, no native MV SQL/trigger/freshness claim. Memory/performance and
  <=10% parity deferred; local atomic commit only, no push.

## Ragged Wide selected-column metadata admission — W261

- VERIFIED / root adversary ROBUST within the finite canonical-stock/common
  profile over `7996476d260bf7507d326fed54b90642b3ec2e6b`. Four minimal hooks
  reuse existing metadata/typed readers for generic Array(Tuple) and recognized
  Map types without an unrelated two-column or unique external UInt64 law.
  Exact selected stream sets bind canonically; actual UInt64 siblings use
  canonical escaping. No leaf codec, carrier, writer or new type grammar.
- Exact 100 legacy spec paths: 430 examples per DEBUG/RELEASE mode; two new
  W261 paths add 13 examples. Thus 102 paths / 443 distinct examples per mode,
  zero failures/errors/pending, with nine focused repeats (452 final executed
  examples). Legacy modes use 20 DEBUG / 12 RELEASE guarded commands; not the
  full repository suite. Both final formatted helpers build and fresh stock
  ten-column native cells pass public values/windows/EOF/facades/budgets.
- All 85 stock files / 12,722 bytes per mode agree. Root actual-capture audit:
  two positives / 20 negatives, 96 original input paths unchanged per capture;
  auditor self-test: 64 mocked negatives. Reused oracle, not a second codec or
  exhaustive corruption proof. Late child coordinate controls reject full and
  suffix reads before callbacks. All 545 production source hashes stay sealed.
- Refuted root hypothesis: every `.mrk2` stream stores outer rows
  `[2,2,2,2,0]`, not flattened counts; pinned CH writer confirms the law.
  W55's reordered-roster expectation fails at exact baseline HEAD; its narrow
  test-only repair asserts values and retains missing-stream refusal.
  Harness/format diagnostics remain separate from behavioral compatibility.
- Crystal's parsed-object proof is last-wins for duplicate raw JSON members;
  raw duplicate rejection is unqualified, as are Poco duplicate semantics.
  Full unselected non-UInt64 physical roster validation, every metadata/layout
  version and all future payload authentication are not claimed. Quiescent
  parts/trusted ancestry remain assumptions; logical budgets are not RSS.
- Return pointers: [W261 frontier](docs/WIDE_RAGGED_SELECTED_METADATA_FRONTIER.md),
  [root evidence](.landmark/evidence/wide-ragged-selected-metadata-w261.json).
  Separate source/runtime pins: `ed30948f095ecb70679986d7d60e27ad770ae27a` /
  `d9bcb5ab007f0f6299f7f973f2642245bab3d028`. Source/test/harness/oracle/tool/profile
  drift or capture loss reopens dependent checks; refresh exact modes and raw
  native/audit evidence. Next: context-owned remaining layouts, parent `.proj`
  authentication and projection composition, general keys/partitions and facade
  decomposition. Full goal ACTIVE; native MV SQL/trigger/freshness and speed
  claims remain open. Performance deferred; local atomic commit only, no push.

## Recursive Compact typed facade and offline consumers — W260

- VERIFIED / root adversary ROBUST within the finite static Compact/plain-mark
  target over `62f0e2cdf320d0900a91aebe470a38b127a68981`. `TypedPartTable`
  and the own-file Compact backend normalize recursive lifecycle events into
  existing BinaryBulk codecs and established typed carriers. Offline values,
  typed scans, UInt64-PK candidates and caller-run Compact-source/Wide-target
  composition reuse that seam; no per-product serde or Compact writer.
- Fresh per-column/granule prefix/body/suffix state preserves declared Tuple
  order, P/Q/Q_i alignment, zero-child callbacks and exact mrk4 physical roster.
  All candidates' metadata, grids and cloned schedules preflight before first
  callback; touched-frame authentication is not whole-future-payload proof.
- Final 108-input seal: exact 84-path command roster; 392 examples in each
  DEBUG/RELEASE mode, zero failures/errors/pending, 28 DEBUG and 46 RELEASE
  serial cohorts with the unchanged 12-GiB guard. Original RELEASE cohort 20
  was killed before examples; the 27 remaining files were requalified singly.
  Both helpers build. Fresh native cells each pass 11 parts covering String
  v0/v1, LC, Variant BASIC/COMPACT and nested
  zero/unequal child counts, literal values/coordinates and public seams.
- Root actual-capture audit: two positives/56 negatives; original captures
  unchanged, bytes/helper semantics equal. Per cell: 174 native files/60,888
  bytes plus 105 copied source files/50,868 bytes. Auditor reuses the runner
  oracle. Root-authored normalizer controls and 25-path format check pass;
  finite controls do not establish every layout or the full repository suite.
  Fixture-gated W177/W221 zero-example commands are compile-only, not native
  Count/SAF consumer qualification.
- Root-observed observer/resident-baseline/metadata-census REDs were repaired
  before final sealing. Bare `Nothing` empty-table refusal reproduced at exact
  HEAD; the narrow table/catalog guard does not alter placeholder codecs.
  The refuted whitespace hypothesis and a new test-only Dynamic expectation
  error are retained as diagnostics, not production compatibility failures.
- Return pointers: [W260 frontier](docs/COMPACT_TYPED_READER_FRONTIER.md),
  [root evidence](.landmark/evidence/compact-typed-reader-w260.json).
  Separate source/runtime pins remain `ed30948f095ecb70679986d7d60e27ad770ae27a`
  and `d9bcb5ab007f0f6299f7f973f2642245bab3d028`. Source/test/harness/tool/profile
  drift or capture loss reopens dependent qualification; refresh affected
  exact-mode rosters and native/falsifier checks.
- Next frontier: context-owned Compact layouts and remaining type/state
  products; inherited Wide N-column Array(Tuple)/Map restrictions; parent
  `.proj` authentication and transform/projection composition; general keys,
  partitions and facade decomposition. Logical budgets exclude construction,
  shared parsed graph, facade/caller snapshots and allocator capacity; they
  are not total heap/RSS. No native MV SQL/trigger/freshness or speed claim.
  Full goal ACTIVE; performance deferred. Local atomic commit only, no push.

## Actual Compact physical windows and lifecycle roster — W259

- VERIFIED / root adversary ROBUST within the qualified plain `.mrk3`/`.mrk4`
  physical-window target over baseline `ef4980eaf70b207df8a2190d4da774ebf515967e`.
  `CompactPartPhysicalContext` retains validated adaptive grids and returns
  detached ordered shards by column/mark window. Ten own-file physical and
  metadata owners reuse existing parser, resolver, mmap/authentication/codec
  seams. No new per-product value serde or typed Compact admission.
- Stock baseline RED: `.mrk3` lacked the Wide substreams sidecar; `.mrk4`
  searched for nonexistent Wide streams. Source shows `.mrk4` roster uses a
  prefix/empty-body/suffix dry run with first-seen unique getter names, not
  generic enumeration. Live Compact marks follow getter events. The interval
  law stays scoped to the observed monotone grid/matching roster; arbitrary
  serializer replay equality is not an interface theorem. Equal coordinates
  and empty Array child callbacks are retained, not deduplicated.
- The sealed 15-file roster passes 149 examples per DEBUG/RELEASE mode, zero
  failures/errors/pending. Both helpers build; fresh stock Wide/mrk3/mrk4 cells
  pass actual CHECK=1, schema and exact rows. An independent raw Ruby oracle
  matches all 70 physical windows per mode. Typed Wide stays positive; typed
  Compact keeps its baseline guards. The full repository suite was not run.
- Root audits all process/I/O/deadline/pin/CHECK records and complete native
  file closure: 62 files / 14,643 bytes per mode agree byte-for-byte. Thirteen
  actual-capture negatives per mode and 16 parser/LZ4 negatives reject, with
  positive controls and original captures unchanged. Root uses the runner
  oracle, not a second Ruby codec; CityHash is not independently recomputed.
  Same-lineage model review remains correlated; finite audits are not exhaustive.
- Root observed the zero-window descriptor-charge RED, then checked the repair
  before both final test runs. Logical budgets are not RSS/snapshot limits;
  touched payloads only are authenticated. Trusted directory ancestry and
  quiescent parts are assumptions, not no-follow/access-control guarantees.
- Return pointers: [W259 frontier](docs/COMPACT_PHYSICAL_CONTEXT_FRONTIER.md),
  [root evidence](.landmark/evidence/compact-physical-context-w259.json).
  Source `ed30948f095ecb70679986d7d60e27ad770ae27a` and executable build
  `d9bcb5ab007f0f6299f7f973f2642245bab3d028` are separately pinned. Refresh after
  physical/parser/budget/transport/consumer/helper/oracle/tool drift, capture
  loss or a widened profile. Next: typed Compact lifecycle integration and
  stock read/write qualification. Compressed marks, remaining state/products,
  parent `.proj` authentication, transform/projection composition, general keys
  and facade decomposition remain open. Full goal ACTIVE, perf deferred;
  local atomic commit only, no push or <=10% speed claim.

## Static typed selected-column metadata and physical identity — W258

- VERIFIED / root adversary ROBUST within the finite declared Wide target over
  baseline `24ff9a4e30dcf3c3f502ae672b768649b9d9bd85`. One own-file metadata
  owner reuses typed Array, named scalar Tuple, LowCardinality(String) and
  Variant(String, UInt64) readers, public batches and owned offline values.
  Exact Default/String1/propagated-version metadata may omit a column record;
  it does not require a two-column schema or unique UInt64 sibling.
- Behavioral RED: ordinary N-column reads stopped at whole-part shape guards.
  Subsequent falsifiers exposed physical roster-order coupling, fictitious
  UInt64 sibling roles, unsupported records hiding malformed Tuple descendants,
  and a narrower literal Tuple spelling check than the existing type plan.
  The bounded common-field prepass and exact unique stream identity repair
  retain hard corruption failures and at most one legacy metadata validation.
  Generic Array(Tuple), arbitrary JSON/Dynamic products and key policy are not
  widened; no per-product codec or performance rewrite is introduced.
- All 28 sealed spec files: 180 examples per DEBUG/RELEASE mode, zero
  failures/errors/pending. Both helpers build; two reciprocal native cells
  complete all three actual processes with exit 0, empty stderr, raw CHECK=1,
  exact schema and full/middle literal rows. The seven-column, eight-row
  fixture has two-row marks plus EOF and an empty first Array mark. Public
  typed EOF and offline values pass. The full repository suite was not run.
- Root independently checks raw process/I/O records, complete file closure
  and 16 mark streams per part. Generated DEBUG/RELEASE bytes agree in all
  40 files / 6,517 bytes. Fourteen controls over actual captures reject nonzero
  exits, raw CHECK=0 and file omissions; original captures remain unchanged.
  Fourteen mocked oracle and three None refusals have positive controls.
  These finite audits do not certify exhaustive production corruption behavior.
- Retain startup, TSV-null, part-name, trailing-slash and process-guard
  diagnostics separately from proof. The root auditor's own trailing-slash
  mismatch was corrected without changing original captures or library sources.
  Same-lineage Luna review is correlated; root's source/raw-byte checks supply
  distinct evidence. Selected admission is not full declared-type validation
  of every unselected non-UInt64 sibling roster; logical budgets are not RSS.
- Return pointers: [W258 frontier](docs/STATIC_RECURSIVE_SELECTED_METADATA_FRONTIER.md),
  [root evidence](.landmark/evidence/static-recursive-selected-metadata-w258.json).
  Comparison `ed30948f095ecb70679986d7d60e27ad770ae27a` is distinct from executed
  CH build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`. Refresh after metadata/
  Tuple/codec/layout/consumer/helper/oracle/tool drift or capture loss.
- Return frontier: the stock top-level Compact event/mark framing falsifier,
  including empty-child Array marks, not new serde for each wrapper product.
  Remaining aggregate state laws, parent `.proj` authentication, transform/
  projection composition, general keys/partitions and facade decomposition stay
  open. Full goal ACTIVE; memory/performance deferred; local commit only,
  no push or <=10% speed claim.

## Catalog-bound caller-run materialized-view part transform — W257

- VERIFIED / root adversary ROBUST within the bounded target over baseline
  `84ba802c503f7d9be8fc75e9a7d07cbf8ecfa99c`. One complete selected-source-part
  scan feeds caller Crystal logic, then exact target-DDL binding and identity
  refresh precede detached Wide publication through existing column owners.
  Input, output, coordinator, binding and typed-selection admission each have
  their own file. No SQL SELECT interpretation, provenance, trigger or freshness
  guarantee; caller output is independently sorted and nonempty.
- Baseline W88 identity control passes while non-identity SELECT is refused.
  A native fixture exposed the offline typed-DDL handoff gap, not missing serde;
  one shared admission owner now routes exact Dynamic/Object/recursive roots to
  existing readers while preserving selected ALIAS, canonical and physical
  identity guards. A separate parser RED showed duplicate CHECK overwriting a
  raw zero; duplicate completed blocks now reject. Initial fixture/harness
  diagnostics and two compile-only memory-guard kills are not certificates.
- Same ordered 29-file roster: 159 examples per DEBUG/RELEASE mode, zero
  failures/errors/pending. RELEASE uses seven serial nonoverlapping cohorts
  with unchanged flags/12 GiB ceiling. Both helpers build; two fresh native
  cells pass actual ATTACH/CHECK=1/exact schema and literal transformed values.
  Five columns exercise static, Dynamic, typed-only Object and ragged
  Array(Tuple(JSON, Dynamic)); six source rows become four changed rows.
- Root's six protocol controls pass each mode, including full-count early break,
  swallowed violations and post-success retained-handle refusal. Literal native
  RowBinary agrees (source 257 bytes / target 184 bytes); 25 finite auditor
  controls reject per mode, then acceptance passes and 24 captures/cell remain
  unchanged. Generated modes agree in all 58 files / 7,358 bytes. These checks
  do not qualify unseen layouts or exhaustive production corruption behavior.
- Detached `all_9_9_0` becomes fresh active `all_1_1_0`; the sole allowed added
  file is `invalidated_system_columns.txt`, exact `_block_offset\n_block_number\n`
  (28 bytes). Every original generated file remains unchanged. Block identity
  is neither key range nor provenance.
- Return pointers: [W257 frontier](docs/MATERIALIZED_VIEW_TRANSFORM_FRONTIER.md),
  [root evidence](.landmark/evidence/materialized-view-transform-w257.json).
  Comparison `ed30948f095ecb70679986d7d60e27ad770ae27a` is distinct from executed
  CH build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`. Refresh after input/admission/
  binding/codec/layout/publisher/tool/helper/oracle changes or capture loss.
  Same-lineage model review is correlated. Caller accumulation is not bounded
  before owner preparation; concurrent catalog/payload mutations and caller
  external effects are not transactional.
- Return frontier: remaining aggregate state laws and common physical-context
  handoffs, bounded output appenders, transform/projection composition and reader
  parent-manifest authentication. Local nested Object Compact-like adapters
  already exist; connect their event/mark semantics to top-level framing rather
  than inventing serde per wrapper product. Next context falsifier: a stock
  Compact part with representative static/Array/Tuple/Dynamic/Object values,
  selected reads and reciprocal value oracle; proposed, not yet implemented.
  General keys/partitions and broad facade decomposition remain open. Full goal
  ACTIVE; memory/performance deferred; local commit only, no push or speed claim.

## Caller-precomputed projection publication through shared column owners — W256

- VERIFIED / root adversary ROBUST within the finite target over clean baseline
  `fdb644a2faa66be7ab7b0ec9ecfaacd267ea8d4f`. `WidePartProjection.precomputed`
  retains detached identity/keys and existing column owners. Separate prepared-
  child and summary owners reuse the N-column codecs; independently keyed/
  gridded children consume the same parent operation counters. Typed readback,
  sorted CH checksum-summary input/ordinary SipHash-128, and exclusive parent
  publication are one envelope. No raw-file injection or nested projections.
- Behavioral RED: flat parent/child composition omits the parent `.proj`
  checksum entry. A guard-removal RED admits an over-limit final child path.
  Numeric-array metadata/version and exact-name-set canonicalization are narrow
  prerequisite adapter repairs, not new recursive codecs or Sparse admission.
- Same ordered 29-file affected gates: 163 examples per DEBUG/RELEASE mode,
  zero failures/errors/pending; both sealed helpers build. Two fresh native
  cells qualify stock public reads and library ATTACH/CHECK=1/exact schema/
  literal rows. An actual forced `ReadFromMergeTree` node describes `by_score`;
  analysis mentioning the name is not a use witness. Fixture: id/score UInt64,
  String with NUL/UTF-8/empty values, ragged Array(UInt16); parent [2,2,2]+EOF,
  generated child [3,3]+EOF and a different key/sort order.
- Root independently checks 12 streams per parent/child pair across four pairs.
  Generated DEBUG/RELEASE bytes agree: 40 files / 4,715 bytes. Twelve summary,
  eighteen nonzero-exit, six raw CHECK=0 and ten false-EXPLAIN controls reject;
  acceptance is rechecked and original captures remain unchanged. Corrected
  harness/auditor diagnostics are excluded; these controls are not exhaustive
  production corruption evidence. Path 4096/+1 is preflight, not OS portability.
- Return pointers: [W256 frontier](docs/PROJECTION_PUBLICATION_FRONTIER.md),
  [root-owned evidence](.landmark/evidence/projection-publication-w256.json).
  Comparison `ed30948f095ecb70679986d7d60e27ad770ae27a` is distinct from executed
  CH build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`. Refresh after writer/hash/
  metadata/budget/consumer/fixture/helper/tool/oracle drift or capture loss.
  Same-lineage review is correlated. Selected readers still do not authenticate
  the parent's `.proj` entry; no SELECT equivalence, freshness or provenance.
- Confirmed next frontier: selected-source-part DDL/type preflight, caller-run
  Crystal batch transform, target-schema-bound detached output. Next falsifier:
  read JSON/Dynamic input, filter [1,2,3] to [1,3], compute changed String output;
  wrong target or a callback throwing after partial append leaves no publication.
  Source discovery alone and a renamed caller-row writer do not establish MV
  execution. Owner-specific bounded output appenders, general keys/partitions,
  remaining type/state/layout products and facade decomposition stay open.
  Full goal ACTIVE; memory/performance deferred; local commit only, no push.

## Bitwise aggregate states through the shared recursive storage owners — W255

- VERIFIED / root adversary ROBUST within the finite target over clean baseline
  `8119e11b35c1e0647e649fc177223e93f3573c8e`. One own-file policy admits exact
  unary, version-zero, zero-parameter groupBitOr/And/Xor over twelve bare integer
  types. The existing fixed-state owner supplies width and zero/FF neutral
  bytes; existing recursive codecs/physical consumers compose the leaf. SAF
  scalar storage is not AF state admission. No per-product codec or contextual
  guard relaxation is introduced; shells/combinators remain locally refused.
- Ordered 40-file affected gates: 239 examples per DEBUG/RELEASE mode, zero
  failures/errors/pending; both helpers build. Two reciprocal cells qualify
  36 root states and one ragged Array(Tuple) schema through direct/window/table/
  offline reads and native ATTACH/CHECK=1/schema/raw state readback. Parent
  P=[2,2,2]+EOF and child Q=[3,1,2] remain separate coordinate domains. Quote
  exact wide fixture operands before CAST; unquoted SQL literals can hit the
  Float64 parser fallback and are not an exact bit oracle.
- Root independently audits 41 streams per part across four stock/library
  parts. All 90 generated files / 18,553 bytes per mode match. The 392 raw
  fixture controls, ten successful-classification/nonzero-exit controls and six
  raw CHECK=0 controls reject at intended audit guards; acceptance is rechecked
  and original captures are unchanged. This is not exhaustive production
  corruption coverage; native CHECK supplies frame/checksum acceptance.
- Return pointers: [W255 frontier](docs/AGGREGATE_FUNCTION_BITWISE_FRONTIER.md),
  [root-owned evidence](.landmark/evidence/aggregate-bitwise-w255.json).
  Comparison `ed30948f095ecb70679986d7d60e27ad770ae27a` is distinct from the
  executed CH build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`. Refresh after
  admission/state/recursive/physical/consumer/tool/helper/oracle/runtime changes
  or capture loss. Corrected harness/oracle diagnostics are excluded;
  same-lineage model review is correlated.
- Confirmed frontier: remaining aggregate state laws/admission shells and
  physical products, then native MV/projection writes and broader facade
  decomposition. Next discriminator: source law plus a bounded stock state
  fixture for the next family, not reader/writer agreement alone. Full goal
  ACTIVE; memory/performance deferred; local commit only and no speed claim.

## Complete legacy JSON MAP admission through existing owners — W254

- VERIFIED / root adversary ROBUST within the finite complete root Object
  V1/V2 Wide/MAP target, baseline `e33f4c0453e4ccb2feb54d20599b692ae61f34eb`.
  Behavioral RED locates a shared admission fence, not missing recursive serde.
  Existing codecs/owners are reused; statistics rebuilding preserves wire 0/2
  and canonicalizes fresh V1 capacity to actual path count. Exact decoded V1
  legacy identity survives. Legacy inline roots/descendants remain refused
  before prefix export; no new codec, class, dependency or default is added.
- Ordered 48-file affected gate: 321 examples per DEBUG/RELEASE mode, zero
  failures/errors/pending; both helpers build. Four reciprocal native cells
  establish direct/table/offline reads and ATTACH/CHECK=1/schema/literal values.
  Root independently audits 16 complete Object/Dynamic streams and marks in
  eight parts; generated modes agree in all 76 files / 10,713 bytes. Thirty-six
  raw controls and eight successful-exit CHECK=0 controls reject, baseline
  acceptance passes again, and 12 retained part snapshots remain unchanged.
- Return pointers: [W254 frontier](docs/JSON_LEGACY_MAP_LAYOUT_FRONTIER.md),
  [root-owned evidence](.landmark/evidence/json-legacy-map-layout-w254.json).
  Fresh shallow comparison `ed30948f095ecb70679986d7d60e27ad770ae27a` is not the
  executed CH 26.10.1.1201/build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`.
  Refresh after serialization/admission/statistics/inline/stream/tool/helper/
  oracle/runtime changes or capture loss. Same-lineage review is correlated.
  Legacy inline/Compact/remaining products/states/RE2/native MV and projection
  writes and broader facade decomposition stay open. Full goal ACTIVE;
  memory/performance deferred; no push and no speed-parity claim.

## Shared JSON SKIP-path policy through recursive owners — W253

- Status: VERIFIED / root adversary ROBUST within the finite target over clean
  baseline `05e34b374a1a540785efd398af2965649e156eb4`. Behavioral RED separates
  missing policy metadata/consumption from existing recursive value serde. One
  own-file `JsonSkipPaths` supplies immutable raw identity, duplicate-inclusive
  budget preflight, directional typed-path conflict and the stock binary
  lower-bound predicate. Existing descriptor/name/Object/Dynamic owners retain
  the policy. Skipped binary values are validated before omission; stored bulk
  reads do not rerun text normalization. No per-product codec, dependency or
  new physical layout is introduced.
- Same ordered 48-file affected roster: 329 examples per DEBUG/RELEASE mode,
  zero failures/errors/pending; both final helpers build. Four reciprocal cells
  qualify V1/single and V2/sized profiles in both modes, root Dynamic,
  Array(Dynamic) and root Object, used/unused JSON arms, six typed raw paths,
  Int64 dynamic lanes, NULL, empty windows and EOF. Eight native/four helper
  calls establish ATTACH/CHECK=1/exact schemas/values/types and direct/public/
  owned Dynamic or offline Object reads of stock parts.
- Root reconciles 104 raw Dynamic structures/statistics/mark coordinates and
  complete part rosters, typed/null/parent lanes and Array wire sizes. Root
  Object object_structure metadata is presence/roster/snapshot-bound, not fully
  independently decoded. Actual generated bytes agree: 572 files / 125,471
  per mode. Six in-memory SKIP/cap/value/statistics/roster/coordinate forgeries
  reject at intended guards, followed by restored four-cell acceptance without
  capture mutation. Initial harness/auditor diagnostics are excluded.
- Real SKIP REGEXP remains refused pending RE2-compatible semantics. Quoted raw
  REGEXP renders to a stock non-reconstructible SQL name: retain scalar wire
  identity but reject SQL-name-dependent schema/binding/legacy handoffs. The
  constructor, scalar binary and text-ingestion predicates are distinct.
- Return pointers: [W253 frontier](docs/JSON_SKIP_PATHS_FRONTIER.md),
  [root-owned evidence index](.landmark/evidence/json-skip-paths-w253.json).
  Source comparison `fe0f91b6c3de9e1efa33a1bce4ca9bcbfb4c509d` is distinct
  from runtime CH 26.10.1.1201/build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`.
  Refresh after policy/path/parser/budget/binding/stream/compiler/helper/oracle/
  runtime changes or capture loss. Same-lineage review is correlated. Remaining
  layouts/states, general ingestion, Compact writing, native MV/projection
  writes and facade decomposition stay open. Full goal ACTIVE;
  memory/performance deferred; no push and no speed-parity claim.

## Shared raw JSON path identity across recursive owners — W252

- Status: VERIFIED / root adversary ROBUST within the finite target over clean
  baseline `40a347f9ebf966b7cbf74832e721ee5b52483581`. Behavioral RED exposes
  inconsistent raw-path admission, not missing recursive value serde. One
  own-file `JsonPathSqlName` handles raw validation, canonical SQL spelling,
  bounded token decoding and escaped-size preflight. Embedded descriptors,
  root Object schemas and Dynamic bindings reuse it; raw wire identity and
  physical component escaping remain distinct. Existing embedded 256-byte cap,
  root budget limits, V3 defaults and SKIP/REGEXP fences remain. No per-product
  value codec, new storage layout or dependency is added.
- Same ordered 43-file affected roster: 286 examples in each DEBUG/RELEASE
  mode, zero failures/errors/pending; both final helpers build. Four reciprocal
  cells qualify V1/single and V2/sized profiles in both modes, root Dynamic,
  Array(Dynamic) and typed-only root Object. Eight native/four helper calls
  establish ATTACH/CHECK=1/exact schema/typed values and direct/public/owned
  Dynamic or offline Object reads of stock parts. Distinct dot/percent paths,
  backtick/equals names, NULL, unused arms and zero windows are in scope.
- Root reconciles 40 raw Dynamic structures/statistics/marks plus typed/null/
  parent UInt8 lanes and Array sizes. Wire sizes [0,0,2,1,1,1] are distinct from
  cumulative offsets [0,0,2,3,4,5] and Q=[0,3,2]; all physical marks retain
  P=[2,2,2] plus EOF. Empty arms retain metadata and a BASIC Variant prefix.
  Object structure metadata is presence/snapshot-bound, not independently
  fully decoded. SipHash2/4 identifies stream filenames; native CHECK supplies
  checksum acceptance. Actual generated bytes match: 392 files / 78,185 per
  mode. Six in-memory identity/value/statistics/coordinate forgeries reject
  at intended guards; baseline and final four-cell acceptance pass unchanged.
- Corrected harness/oracle assumptions are excluded diagnostics. Same-lineage
  model review is correlated; root-observed code, tests, native captures and
  raw controls support only this target. Source comparison
  `fe0f91b6c3de9e1efa33a1bce4ca9bcbfb4c509d` differs from executed CH
  26.10.1.1201/build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`.
- Return pointers: [W252 frontier](docs/JSON_PATH_IDENTITY_FRONTIER.md),
  [root evidence index](.landmark/evidence/json-path-identity-w252.json).
  Refresh after path/parser/budget/binding/stream/compiler/helper/oracle/runtime
  changes or capture loss. Remaining layouts/states, general ingestion/SKIP,
  MV/projection writes and broader facade decomposition stay open. No full-suite,
  invalid-UTF-8 physical, all-product, Active-state or speed-parity closure.
  Overall goal ACTIVE; memory/performance deferred; no push.

## Shared canonical JSON SQL-name and legacy physical handoff — W251

- Status: VERIFIED / root adversary ROBUST within the finite target over clean
  baseline `8dd4f558880d4d7f33fae8f95bd6bee23b7e1772`. Behavioral RED demonstrates
  the common legacy roster parser gap, not missing recursive value serde.
  One existing parser gains a cohesive JSON grammar method; the existing Object
  children and Dynamic owners perform physical composition. No per-product
  codec or production class was added. Canonical descriptor identity, borrowed
  legacy aggregate budgets, inherited depth and V3 defaults remain. Count's
  syntax admission is distinct from its explicitly retained JSON storage fence.
- Same ordered 22-file roster: 133 examples in each DEBUG/RELEASE mode, zero
  failures/errors/pending; both final helpers build. Four reciprocal native
  cells qualify V1/single and V2/sized String in both modes, not all products.
  Root Dynamic and Array(Dynamic) have used and unused JSON arms and nested
  counter structures; P=[2,2,2], Q=[0,3,2], raw EOF sentinel 0. Eight native and
  four helper calls establish library ATTACH/CHECK=1/exact schema/values/types
  and stock-part direct/public/owned reads. Root reconciles 40 raw structures.
  Actual generated bytes agree across modes: 264 files / 44,885 bytes per mode.
- Four forged statistics/coordinate reports reject at the intended raw guards
  after baseline acceptance. Physical specs reject unbound/missing unused
  children before publication and corrupted unused children before callbacks
  on empty/EOF reads. Initial semantic-grid, private-fixture compilation and
  root auditor assumptions are excluded diagnostics, not qualification. Raw
  records do not certify complete child environments or immutable execution/
  link closure. Same-lineage review is correlated, not independent evidence.
- Pre-existing standalone canonical parsing/rendering uses separate bounded
  budgets; the one-consumptive-operation claim applies only to borrowed legacy
  roster parsing. Full quoted/dotted path and SKIP/RE2 semantics need descriptor
  and physical support. Other layouts/state families, general keys/partitions,
  native MV/projection writes and broad facade decomposition remain open.
- Return pointers: [W251 frontier](docs/JSON_SQL_TYPE_NAME_FRONTIER.md),
  [root-owned evidence index](.landmark/evidence/json-sql-type-name-w251.json).
  Source comparison `fe0f91b6c3de9e1efa33a1bce4ca9bcbfb4c509d` is distinct from
  runtime CH 26.10.1.1201/build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`.
  Refresh after parser/descriptor/budget/consumer/compiler/helper/fixture/oracle/
  runtime changes or capture loss. This is not all-product/whole-suite, stock
  re-emission/discovery, Active-state or speed-parity closure. Full goal ACTIVE;
  memory/performance deferred; no push.

## Shared persisted Dynamic V1/V2 structure framing — W250

- Status: VERIFIED / root adversary ROBUST within the finite persisted-version
  target over clean baseline `16983dafadd8175b016ac0df39e519137baf3848`. A valid
  literal legacy metadata RED separates missing framing from recursive value
  serde. One existing structure codec dispatches V1/V2 SQL-name rosters and
  mandatory unflagged statistics; V3 binary descriptors/defaults remain.
  The immutable owner and statistics rebuild preserve version and exact V1
  legacy maximum. ClickHouse ignores that field on read; it is not a type cap.
  Parsing uses a borrowed operation budget and inherited depth, not per-name
  allowances or per-container codecs.
- Same ordered 30-file scoped roster: 193 examples per DEBUG/RELEASE mode, zero
  failures/errors/pending. All four final helpers build. Four fresh reciprocal
  native cells qualify V1/single and V2/sized String in both modes, not the full
  eight-cell Cartesian product. Six Dynamic sites/five recursive families,
  adaptive Wide/BASIC, P=[2,2,1,EOF0]. Sixteen native and sixteen helper calls
  establish exact schema/values/actual types, both CHECK=1, direct/table/window/
  candidate/offline reads. Root independently reconciles 48 raw structure
  streams, statistics and `.mrk2` positions. The 208 generated files / 32,219
  bytes per mode match by actual bytes.
- Stock's recursive child registers String and spills Int64; the library does
  the reverse. Both origin-specific literal censuses pass. Two metadata changes
  in private copies reject at the actual probe's post-snapshot guards, followed
  by byte-exact restored acceptance; qualified captures remain untouched.
  Mixed local V1/V2/V3, arbitrary ignored V1 maxima, statistics rebuilding,
  prefix tapes, exact budgets/depth and UTF-8/layout fences have local coverage,
  not general native-layout qualification. Early diagnostics do not count.
- Source: shallow `fe0f91b6c3de9e1efa33a1bce4ca9bcbfb4c509d`, commit UTC
  2026-10-10T09:01:51Z. Separate runtime CH 26.10.1.1201, build
  `d9bcb5ab007f0f6299f7f973f2642245bab3d028`. Root-owned guarded builds bind
  helper binaries to the pinned sources; standalone observed hashes do not
  certify arbitrary build provenance. Same-lineage model review is correlated.
- Return pointers: [W250 frontier](docs/DYNAMIC_STRUCTURE_VERSIONS_FRONTIER.md),
  [root-owned evidence index](.landmark/evidence/dynamic-structure-versions-w250.json).
  Refresh after parser/codec/budget/consumer/compiler/helper/fixture/oracle/runtime
  changes or capture loss. JSON SQL-name grammar, further contextual layouts
  and aggregate states, MV/projection writes, general keys/partitions and facade
  decomposition remain open. Offline synthetic reads do not prove Active state
  or stock-root discovery. Overall goal ACTIVE; memory/performance deferred;
  no speed/10% parity claim and no push.

## Recursive Dynamic nominal Nested declaration handoff — W249

- Status: VERIFIED / root adversary ROBUST within the finite target over clean
  baseline `a5a02c8a4b9d317d5266814683df3871fbe66dc5`. Behavioral RED separated
  already-working direct recursive serde from a declaration/public handoff
  failure. The fix is explicit DynamicBulk admission on the existing bounded
  borrowed preflight, not a codec per product or root-only Nested rewriting.
  Default ObjectJson, aggregate budgets, nominal identity and legacy routes stay.
- The same ordered 18-file roster passes 117 examples per DEBUG/RELEASE mode,
  zero failures/errors/pending. Both helpers, seven-file formatting, Ruby syntax
  and independent root raw audit pass. Four fresh reciprocal stock cells cover
  root Nested+Dynamic+LC(Nullable(String)), Array(Nested), Tuple(Array(Nested)),
  recursive Nested and BASIC Map(UInt64, Nested), six Dynamic sites, empty first
  mark, NULL and shared overflow. P=[2,2,1,EOF0]; two ordinary String profiles.
  Sixteen native and eight helper calls establish ATTACH/CHECK=1/exact schemas,
  literal values/types and stock-part direct/table/window/candidate/offline reads.
  Actual bytes of 208 generated files / 32,021 bytes per mode match exactly.
- Wrong-profile forged preflight, borrowed edits, illegal constructor/key edges,
  exact aggregate limits and extreme inherited depth are tested. Same-lineage
  peer review is correlated, not independent proof. Two initial harness failures
  and one incorrect root audit argv expectation are preserved as diagnostics,
  not qualification; corrected final runs retain the same guard and assertions.
- Source comparison: shallow `fe0f91b6c3de9e1efa33a1bce4ca9bcbfb4c509d`, commit
  time 2026-10-10T09:01:51Z; 15 examined sources unchanged from the pinned earlier
  tree. Separately pinned runtime: CH 26.10.1.1201 / build
  `d9bcb5ab007f0f6299f7f973f2642245bab3d028`. Source snapshot is not runtime source
  identity or a latest-at-completion claim.
- Return pointers: [W249 frontier](docs/DYNAMIC_RECURSIVE_DECLARATION_FRONTIER.md),
  [root-owned evidence index](.landmark/evidence/dynamic-recursive-handoff-w249.json).
  Other layouts, nominal JSON-containing declarations, actual families, general
  keys/partitions and native MV/projection interop remain open. Refresh after
  parser/codec/admission/budget/consumer/compiler/helper/fixture/oracle/runtime
  changes or capture loss. Full goal ACTIVE; performance deferred; no push.

## Recursive static nominal Nested N-column handoff — W248

- Status: VERIFIED / root adversary ROBUST within the finite target over clean
  baseline `8e7693f1e6bcea4fbf395cb6a808a50af984944d`. Three over-broad predicates
  at two admission-owner boundaries were removed. The existing generic static
  BinaryBulk owner and recursive serde are reused; no per-product codec/class
  was needed. Legacy simple root-Nested keeps its specialized carrier. Rich
  Nested and recursively nested static descriptors use nominal `BinaryValue`.
- Final 28-file DEBUG roster: 160 examples, zero failures/errors/pending. The
  combined RELEASE compile was killed by the unchanged 12 GiB guard before
  tests. The same ordered roster split without changing limits passes
  23 + 43 + 44 + 50 = 160 RELEASE examples, zero failures/errors/pending.
  Both helper builds, seven-file formatting, three Ruby syntax checks, final
  10-control auditor self-test and 19-source-pin refresh pass. Same-lineage
  model review is correlated, not independent evidence.
- Four fresh DEBUG/RELEASE x single/sized native cells have independent root
  raw audits: 16 stock calls establish library-write -> stock ATTACH/CHECK=1,
  exact ordered six-column schema/values/inner Variant types, and stock-write ->
  library direct/public-table/offline reads. Per mode, single generated 68 files
  / 10,914 bytes and sized 88 / 14,153; all 156 / 25,067 match exactly across
  modes. Nine semantic controls reject at intended guards; the typed 272-entry
  capture inventory is restored and final baseline audit passed.
- ATTACH added only source-derived `invalidated_system_columns.txt` with exact
  bytes `_block_offset\n_block_number\n`; original generated-file identities
  remain unchanged. This is not blanket extra-file or virtual-column
  compatibility. Native projection interop is untested (only local selected
  projection coverage); `Variant(Nested)` is declaration-only, not a native
  product. Dynamic/JSON-containing Nested, other layouts, MV/projection writes,
  general keys/partitions, and whole-type closure remain open. Retained-value
  limits are logical ownership guards, not transient-allocation/RSS bounds.
- Native pin: ClickHouse `26.10.1.1201`, build
  `d9bcb5ab007f0f6299f7f973f2642245bab3d028`, SHA-256
  `bb321871f53f215d1e9d1b72cc4c92473816a10d3d49b715b1e0db1c832a79e2`.
  October 7/9 source snapshots are separate comparisons, not runtime source
  identity. Return pointers: [W248 frontier](docs/STATIC_NESTED_HANDOFF_FRONTIER.md),
  [root-owned evidence index](.landmark/evidence/static-nested-handoff-w248.json).
  Refresh after source/runtime/compiler/codec/consumer/helper/fixture/oracle
  changes or capture loss. Overall goal ACTIVE; memory/performance deferred.
  No push or history rewrite.

## Static recursive BinaryBulk public consumer handoff — W247

- Status: VERIFIED / root adversary ROBUST within the finite target over clean
  baseline `f0bcff4`. Heavy production/fixture/harness work delegated to Luna
  Max; root executes final gates, raw audits, actual-byte comparisons and
  attacks. Same-lineage review is correlated, not independent evidence.
- Existing recursive serde already composes the selected types. The missing
  surface was generic public consumer dispatch, not leaf codecs. One own-file
  `StaticBinaryBulkColumnDeclaration` composes the existing canonical parser
  and type/physical plans; static table batches, owned offline values and
  declared projection children share that admission. Legacy carriers and
  JSON/Dynamic/Nested/aggregate/QBit/nominal Geo owners are not bypassed.
  `WidePart.open_typed` retains its stricter representation contract.
- Exact root String supports existing profiles 0/1 without widening unknown
  versions. Single-stream payload-byte accounting excludes length prefixes;
  root String roster equality uses unique names and preserves the legacy
  size-first order. Other type rosters remain order-strict. Logical retained
  budgets do not bound transient allocations/RSS; empty selections validate
  complete grids, not every unrequested payload checksum.
- Focused 17 + affected 108 examples pass per DEBUG/RELEASE, no pending cases;
  both helper builds, twelve-file formatting, three Ruby syntax checks and
  twelve auditor self-tests pass. Four reciprocal native cells qualify sixteen
  stock SQL calls, CHECK1, schema/values/actual nested Variant types and stock
  re-emission followed by direct/public/offline library reads. All 108 generated
  files / 16,293 bytes per mode agree by actual bytes. Six raw mutations reject
  with exact typed file/link restoration and successful final baseline audit.
- Refutations: stale W95 unsupported-type expectation must become nominal
  mismatch for admitted Array(String); complete column descriptor is not its
  inner Variant site; escaped Tuple field names and uppercase stock hex matter.
  Re-emission disables default INSERT statistics to keep the exact part roster.
  Atomic catalog has exactly two data aliases plus metadata/default: bind
  contained UUID targets and exact metadata SQL, preserve raw typed link
  inventory, reject all other links and every link in a part tree. Capture and
  native-store-relative alias coordinates must not be conflated.
- Native projection interop and stock-root offline discovery are not tested.
  Physical helper windows are not native SQL pruning; raw replay controls do
  not establish immutable execution provenance or a fully forged-capture audit.
  Recursive admission is generic, but the stock qualification is finite.
- Active goal remains legal types + MV/projections before memory/performance.
  Next: contextual/layout/nominal/state handoffs, general key/partition metadata
  and MV/projection writes; broad facade decomposition remains open.
  Return pointers: [frontier](docs/STATIC_BINARY_BULK_CONSUMER_FRONTIER.md),
  [evidence index](.landmark/evidence/static-binary-bulk-consumer-w247.json).
  Standing authority: safe local implementation/tests and one verified atomic
  feature commit; no push, history rewrite or resource-guard bypass. Refresh
  after relevant source/runtime/compiler/codec/consumer/helper/fixture/oracle
  changes or capture loss; infrastructure failure is inconclusive, not admission.

## Recursive root Tuple Dynamic N-column admission — W246

- Status: VERIFIED / root adversary ROBUST within the finite target over clean
  baseline `6bcf7e0`. Heavy fixture/harness work delegated to Luna Max; root
  executes all gates, native captures, audits, byte comparisons and attacks.
  Same-lineage review is correlated, not independent evidence.
- The user's recursive composition premise is correct: existing serde already
  supports these children. W245's root-Tuple guard was an overbroad adapter
  boundary, not a missing codec. Pinned source `f25eb93` and two legacy stock
  falsifiers establish that omitted Tuple metadata uses declared serializers;
  only a present Tuple entry requires correctly ordered `subcolumns`.
- Remove only that guard. `WidePartColumn.dynamic_bulk` now admits existing
  JSON-free root Tuple plans without duplicating child serde or publication.
  JSON, unqualified Nested, explicit incomplete Tuple metadata, collisions,
  grids, budgets and overwrite refusals remain. Actual bulk Dynamic is BASIC;
  an Object/JSON operation COMPACT argument does not select a COMPACT bulk layout.
- Same 33 affected files / 215 examples per mode pass; both final helper builds,
  five-file formatting and Ruby syntax pass. Four final native cells and raw
  audits qualify sixteen stock calls, CHECK1, named/unnamed Tuple field order,
  four independent Dynamic sites, dedicated/shared/NULL values and six Array
  children after an empty parent mark. P=[2,2,1,EOF0], Q=[0,4,2], frame32.
  Actual bytes of 98 files / 14,083 bytes per mode agree DEBUG/RELEASE.
- Seven root authenticated-raw replay mutations reject with restored acceptance
  and a fresh final audit: same-value wrong-type, missing/swapped child, CHECK0,
  false NULL witness, incomplete source closure and process-record disagreement.
  This is not immutable execution provenance or a complete forged-capture audit.
- Active goal: legal read/write types + MV/projections before memory/performance.
  Next: remaining nominal/layout/state handoffs, general key/partition metadata
  and MV/projection writes; broad facade decomposition remains open.
  Return pointers: [frontier](docs/SCHEMA_WIDE_PART_WRITER_FRONTIER.md),
  [evidence index](.landmark/evidence/multi-column-tuple-dynamic-w246.json).
  Standing authority: safe local implementation/tests and one verified atomic
  feature commit; no push, history rewrite or resource-guard bypass. Refresh
  after source/runtime/compiler/codec/consumer/helper/fixture/oracle changes or
  capture loss; infrastructure failure is inconclusive, not wider admission.

## Schema-aware multi-column Wide publication — W245

- Status: VERIFIED / root adversary ROBUST within the finite four-owner target
  at the hashed source state over baseline `dcb445d`. Heavy implementation and
  harness work delegated to Luna Max; root executes all final gates, fresh
  native captures/raw audits, actual-byte comparison and semantic attacks.
  Same-lineage review remains correlated, not independent evidence.
- `WidePartWriter.write_uint64_columns` uses typed `WidePartColumn` factories
  for static BinaryBulk, Dynamic, root Object and recursive JSON-bearing inputs.
  Existing recursive serde is reused; common roster/grid admission, metadata,
  lane binding and one staged publisher have cohesive own-file owners. The old
  two-column bulk API delegates to the common publisher. This removes an
  envelope seam, not every physical owner/state/layout boundary.
- Same 69 affected files / 414 examples per mode pass; both final helper builds,
  32-file Crystal formatting and Ruby syntax pass. Eight final native cells
  (DEBUG/RELEASE x ordinary String0/1 x Object/JSON operation BASIC/COMPACT) and
  raw audits pass; W246 corrected the former broader Dynamic-mode label because
  the bulk Dynamic owner always emits BASIC. COMPACT is not the part layout.
  Forty stock calls qualify one five-row
  key+four-value Wide part per cell, CHECK1, exact schema/values/recursive child
  types, aggregate1497 and one active four-mark part. P=[2,2,1,EOF0], Q=[0,2,3].
  All 264 generated files / 38,584 bytes per mode agree by actual bytes.
- All 28 auditor controls pass per final capture; root separately rejects ten
  semantic mutations with genuine/restored acceptance. Wrong-type same-value,
  wrong occurrence, missing output, successful-exit CHECK0, swapped active path
  and incomplete owner roster are discriminating, not execution provenance.
- Read budgets aggregate value-lane inspections/decoded-checksum passes/typed
  decoding; fixed envelope/key and per-plan/legacy admission work remain outside
  that claim. Recursive shared-MAP stays String0 while ordinary String0/1 is
  independent. At this checkpoint root Tuple Dynamic and unqualified Nested
  adapters failed closed; W246 removes only the refuted root-Tuple guard.
  Exception stage cleanup is not SIGKILL/crash recovery or fsync durability.
- Refutations: stale W230 refusal also fails on archived baseline (W233 already
  admits it); retain the invalid Nullable(Array) guard. Reserved-field parser
  failure is not Nested-admission evidence. ATTACH moves detached files, whose
  snapshots are historical; actual absence rejects residual symlinks/directories.
  Formatter-spacing source-pin failure happened before stock calls and is
  inconclusive; final captures use the corrected literal32 guard and six new
  controls. Four pre-format positives remain decayed-source diagnostics only.
- Active goal remains all legal read/write types + MV/projections before memory/
  performance. Next: unqualified type/state/layout handoffs, key/partition
  metadata and projection/MV writes; broad facade decomposition remains open.
  Return pointers: [W245 frontier](docs/SCHEMA_WIDE_PART_WRITER_FRONTIER.md),
  [evidence index](.landmark/evidence/schema-wide-part-w245.json).
  Standing authority: safe local implementation/tests and one verified atomic
  feature commit; no push, history rewrite or resource-guard bypass. Refresh
  after source/runtime/compiler/codec/consumer/helper/fixture/oracle changes or
  capture loss; infrastructure failure is inconclusive and cannot widen scope.

## Populated nested Dynamic JSON baseline qualification — W244

- Status: VERIFIED / root adversary ROBUST within the finite prepared target.
  Existing W243 production at `8e11216b9007cd0257cfed71c2dc16b54d6cdfe2`
  already supports the selected composition; no production sources changed.
  Heavy work was delegated to Luna Max; root executed the gates and independent
  raw/filesystem controls. Same-lineage review is not independent evidence.
- Outer actual: `Tuple(JSON(max_dynamic_types=2, max_dynamic_paths=1, v UInt8),
  Array(Dynamic(max_types=1)))`; populated inner actual:
  `Tuple(JSON(max_dynamic_types=0, max_dynamic_paths=0, v Int64), UInt8)`.
  Same local leaf `[0]` / field `v` / value7 remains distinct by site and type.
  Four rows, five nested Dynamic elements, one JSON-bearing inner actual.
- Six focused + 56 affected regression examples pass in both modes, including
  W216 persisted-reader controls; both helper builds pass. Two stock-read Wide
  parts qualify only advanced_s0 / String0 / frame32. Both native coordinators
  and raw audits exit0; fourteen stock calls, CHECK=1, exact types/values,
  eleven mark streams `[2,2,0]`, thirteen self-tests per audit. Thirty generated
  files / 19,475 bytes per mode match by actual bytes. Root raw type/table/path
  and actual symlink/noncanonical-path refusals pass; captures remain unchanged.
- Ordinary registry index0 is canonical arm1 because SharedVariant sorts first.
  Version2's single chunk is per parent mark; prepared but unobserved actuals
  are not registered. Query-column shared-placement flags do not prove the
  persisted roster. Native PK predicates are not helper physical mark windows.
  Nullable extraction, uppercase hex, helper argv-file vs stdin, and a single
  trailing directory separator were corrected in harness oracles only.
- Pre-ATTACH copied digest is historical; current generated/attached bytes are
  checked with only the exact invalidation metadata addition admitted. No
  immutable execution provenance, reciprocal W244, all-layout/type or perf claim.
- Active goal remains types + MV/projections before memory/performance.
  Next real frontier: general schema-aware complete-part publication beyond the
  two-column UInt64-key writer; recursive stream plans and arbitrary admitted
  value columns first, key/partition metadata next, then projection/MV writers.
  Do not keep repeating identical JSON profile matrices without a new seam.
- Return pointer: [W244 frontier](docs/OBJECT_SHARED_JSON_FRONTIER.md),
  [evidence index](.landmark/evidence/object-nested-dynamic-json-w244.json).
  Standing authority: safe local implementation/tests and atomic verified feature
  commits; no push or resource-guard bypass. Refresh after source/runtime,
  compiler/codec/consumer, fixture/helper/oracle changes or capture loss; any
  infrastructure failure is inconclusive and cannot widen admission.

## Recursive child Object ownership — W243

- Status: VERIFIED within the finite prepared shared-path
  `Tuple(JSON, Array(Dynamic(max_types=1)))` child-ownership fixture. Root
  adversary verdict ROBUST within scope. Qualification is library-write ->
  stock-read only; overall types/MV/projections remains ACTIVE, memory/performance
  is deferred, and broad class-facade decomposition remains open.
- The unit fixture includes a deeper legal `next_field` Array(JSON) descendant
  with a String leaf; the native fixture remains shallower (child/grandchild).
  Raw paths remain simple ASCII components; no dotted expansion, full-layout,
  all-types, reverse-write or performance claim is made.
- All 102 selected files pass in DEBUG and RELEASE: 649 examples per mode
  (512 main + 115 isolated + 22 focused), zero failures/errors/pending; the six
  W216 persisted-reader regressions pass both modes and are included. Both
  corrected helper builds exit 0.
- Four DEBUG/RELEASE x frame32/frame64 native capture/coordinator points and
  four separately executed raw-capture audits exit 0; each audit passes
  11 self-test controls.
  Per point: 16 fresh parts, 18 native calls, 128 direct, 96 nested, 64 child
  and 128 full rows, plus 128 physical windows across middle/last/empty-interior/
  zero-count-end positions with four real marks + EOF. Totals: 64 parts, 72
  native calls, 512 direct, 384 nested, 256 child and 512 full rows.
- On the pinned DEBUG/frame32 capture, the exact raw `pk1/item1` child type-only
  UInt8-for-Int64 mutation preserves scalar/JSON values and rejects with exact
  leaf-path type mismatch. Canonical
  table and attached paths are unique; a swapped summary `data_path` rejects
  against exact native `system.tables` binding. The auditor authenticates
  checksum-v4 bytes without decoding their records; the pinned native CHECK
  validates semantics. Atomic UUID paths bind to `system.tables`. DEBUG/RELEASE
  generated files are byte-identical per frame: 456 files / 535,956 bytes at
  frame32 and
  456 files / 427,056 bytes at frame64.
- The universal child-depth `+2` hypothesis was refuted (focused22 passed, but
  W216 persisted6 had one error). Keep persisted bare actual `+1`, typed-scope
  conditional `+2` when child Dynamic paths exist, and synthetic inline seed
  `inferred_actual_root_depth - 1` for the generic Dynamic visitor's nominal
  child edge distinct; resetting at a real nested Dynamic is another origin
  rule. The prepared-writer typed-metadata Dynamic guard is not a global
  persisted-reader refusal. The erroneous helper wrapper around the intended
  bare Tuple was removed without relaxing exact Tuple/full-document or cap254
  selected-carrier assertions.
- Return pointers: [W243 frontier](docs/OBJECT_SHARED_JSON_FRONTIER.md) and
  [evidence index](.landmark/evidence/object-descendant-json-w243.json).
  Next falsifier before widening: same prepared ownership with a non-empty real
  nested Dynamic/another legal wrapper product, or reciprocal stock-authored
  W243, with exact native types. Refresh if source, runtime, helper, fixture,
  auditor, oracle or capture changes or a capture is lost; infrastructure
  failures are inconclusive.

## Recursive Dynamic site ownership — W242

- Active goal: legal ClickHouse-compatible read/write types and MV/projection
  support before memory/performance. Baseline `9ea74d5`; VERIFIED finite
  `Tuple(JSON, Array(Dynamic(max_types=1)))` shared-path fixture in eight
  shared-layout/String profiles and four DEBUG/RELEASE x frame32/frame64 points;
  root adversary verdict ROBUST within scope, not full-goal closure.
- Existing recursive serde remains the design bedrock. New own-file
  `ObjectSharedDynamicSiteCensus` owns site-local caps, canonical registries,
  descriptor-only empty sites, exact JSON leaf bindings and inherited budgets.
  Shared scalar Dynamic siblings are admitted only outside JSON typed/runtime
  payload ancestry. Borrowed APIs and further child Object JSON-bound Dynamic
  guards remain; native cap-zero and arbitrary wrapper products are unqualified.
- Same 99 selected files: 623 examples per mode (512 main, 99 isolated, 12
  focused), zero failures/errors/pending; both final helpers and formatting pass.
  Four native captures each qualify sixteen fresh generated parts, CHECK=1,
  exact schemas/active Wide parts, separate direct/full reads and exact nested
  Dynamic types. All four frozen raw audits and six self-tests per audit pass.
  Actual generated bytes agree across modes: 456 files at each frame size,
  276,449 bytes per mode at frame32 and 227,074 at frame64.
- Root's actual raw witness mutation Int64(7) -> UInt8(7) rejects while logical
  JSON fields stay unchanged. Fresh queries independently qualify all 112
  populated W241 stock/generated Array(JSON) children. This finite oracle closes
  the former question without certifying arbitrary nested type trees. Deeper
  JSON actual controls are native grammar/persistence only, not Crystal admission.
- Retain distinctions: outer library Dynamic(254) versus SQL default-cap32
  wrapper, inner cap1 exact; stored Tuple actual versus Nullable(Tuple) extraction;
  helper physical mark windows versus native PK predicates; row pk6 Nothing NULL
  canonical omission versus preserved explicit null. Detached advanced chunks
  lack authenticated containing-Data coordinates and still reject. Strict
  evidence JSON rejects duplicate keys; native value JSON has a separate grammar.
- Return pointer: [W242 frontier](docs/OBJECT_SHARED_JSON_FRONTIER.md),
  [evidence index](.landmark/evidence/object-recursive-dynamic-w242.json).
  Next falsifier: one further JSON-bound Dynamic actual inside a prepared child
  Object plan, with exact child metadata ownership and independent native
  read/write evidence before widening that guard. MV/projection execution/writing,
  general publication and broad facade decomposition remain open.
- Standing authority: scoped local implementation/tests and one atomic feature
  commit after DoD. No push, history rewrite or resource-guard bypass. Refresh
  after relevant source/runtime/compiler/codec/admission/consumer/helper/oracle
  changes or capture loss/alteration; infrastructure failure is inconclusive.
  Keep sealed captures immutable and the overall goal ACTIVE.

## Historical shared JSON composition — W240/W241

The following checkpoint retains its original scope. W242 above addresses its
finite nested-site and stock child-type-oracle questions, not every product.

- Active goal: legal read/write type compatibility and MV/projection coverage;
  memory/performance remains deferred. Baseline `d217f75`; shared JSON is
  VERIFIED within eight finite shared-layout/String profiles and tested guards,
  root adversary verdict ROBUST within scope; not full-goal closure.
- Confirmed local frontier: the same 98 selected files pass 611 examples per
  DEBUG/RELEASE mode (512 main + 99 isolated). Both current helper builds pass
  under `/private/tmp/crystal-click-w241-carrier-helpers.jL3VSH`. Production
  hashes are unchanged since those gates. The grouped Proc-alias symptom also
  reproduces on clean W239; no whole-suite/compiler-fix claim.
- All four DEBUG/RELEASE x frame32/frame64 seal captures complete eight
  coordinator profiles with both negative effects observed. All four complete
  raw audits and adversarial self-tests pass with final auditor SHA
  `2751fc87f72522e2ec70821c7c8b7bc646fd03a92dc672ab8df2f25b29635a34`.
  All 336 generated part files (eight positive and two negative parts)
  match by actual bytes: 224,893 per mode at frame32, 183,845 at frame64.
- Return pointer: [W240 frontier](docs/OBJECT_SHARED_JSON_FRONTIER.md).
  [Evidence index](.landmark/evidence/object-shared-json-w240.json) records exact
  gates and capture lineage. Next falsifier: qualify a still-guarded prepared
  JSON-bearing actual containing nested Dynamic sites through a physical
  binding/occurrence oracle and independent native direct/full/bounded reads.
  Keep sealed captures immutable; use a fresh empty root for a native rerun.
- Retained contract corrections: four reader marks versus five physical mrk2
  tuples including EOF; table-wide pk/doc metadata versus doc-only roles;
  structural BinaryValue comparison versus ordinary identity; exact
  role/profile pk schemas (retained s1 UInt8, fresh s0/generated UInt64);
  explicit JSON String-key to internal Symbol-key projection; and only fields
  actually emitted by the coordinator's negative inventory. These harness
  errors do not imply a missing leaf codec or a native type refusal.
- Root source/capture checks separate the unhinted low-level Dynamic(254)
  carrier from SQL's default-cap32 wrapper. Project only that outer carrier
  once; exact selected-path actual descriptors/caps and values remain checked.
  Stock nested Dynamic child types inside Array(JSON) lack an independent
  native SQL/descriptor oracle; do not claim complete nested type-tree fidelity.
- The actual empty-array discriminator is registry versus SharedVariant:
  stock registers Array(Nullable(String)), while the prepared generated writer
  leaves that non-JSON actual in SharedVariant. A registered arm can also be
  unused at one mark and still need zero-row callbacks. Registry, occurrence
  and callback domains must be joined, never equated.
- The Copy negative must establish the captured server read exception. Timeout,
  spawn/I-O failure or an unrelated server error is inconclusive, not successful
  corruption discrimination. Both negative effects are required for final
  qualification.
- Recursive child serde is the design bedrock. Remaining physical owners
  compose occurrence domains, prefix/body/suffix state and coordinates.
  The isolated paired-codec `Tuple(JSON, Array(Dynamic))` probe passes, but
  prepared writer/public physical/native admission remain closed; do not remove
  that guard based on scalar recursion alone.
- Standing authority: bounded local implementation/tests and an atomic feature
  commit after DoD. No push, runtime-guard bypass or broad performance rewrite.
  Refresh after source/runtime/codec/helper/oracle changes or capture loss.
  Keep the overall goal ACTIVE.

## Nominal Geometry recursive composition — W239

- Baseline `8e109848d8d7d280ee2234b0c4f4b0d78fb0a6c7`; VERIFIED finite
  descriptor/scalar/bulk/part/native certificate, root hostile verdict ROBUST
  within scope. Closed Geometry owner preserves source-fixed discriminators
  0..6 and intrinsic null 255; ordinary Variant remains sorted. Custom wire is
  name-only. Existing recursive child visitors and publisher are reused; no
  per-product codec or performance rewrite. The new storage owner has its own
  class file; broad facade decomposition is still open.
- Same 93 affected files: 492 examples per mode, zero failures/errors/pending.
  Exact 50-node/49-edge/depth-11 hidden tree and shared bounds hold. Extracted
  fixed-order storage cannot escape via ordinary wrapper/declaration or public
  descriptor/scalar/facade/raw bulk roots. Actual RED exposed constructor,
  declaration, four public serde and two raw serde escapes. A bare metadata RED
  required exact roster validation plus legacy ordering, not new physical files.
  Checksum-valid later sparse-size corruption rejects before early/EOF callbacks.
- Fresh separate shallow source `f25eb93a0b890a3b87df05eb34e2af1f933b4089`
  (October 9, 08:08:30 UTC); runtime `26.10.1.1201`, build
  `d9bcb5ab007f0f6299f7f973f2642245bab3d028`, has separate lineage. Stock:
  seven profiles, 35 native records, 30 successes plus five expected refusals.
  Each final mode adds five native records and a separately captured helper.
  Stock reads, generated ATTACH/CHECK=1, exact schemas and independent full/
  middle/empty RowBinary pass; separate raw audits pass. Six wrapper profiles
  have native public typed scans/windows/EOF; bare Geometry's legacy typed
  coordinates/topology are independently checked on stock and generated parts.
- Independently authored semantic trees reject a coherent codec-round-tripping
  x/y swap. All 446 generated files reconcile by actual bytes: 61,240 bytes per
  mode. Formatting checks for 25 Crystal files and four Ruby syntax checks pass.
  Both auditors reject seven in-memory wrong-byte controls and two isolated
  copied-evidence mutations with passing genuine/clone/restored controls. This
  is not immutable provenance against fully coordinated all-copy/all-witness
  alteration. Fixture overflow and mistaken legacy API expectations were
  plumbing, not type-capability RED. Original archive/evidence roots unchanged.
- Return pointer: [W239 frontier](docs/GEOMETRY_RECURSIVE_FRONTIER.md),
  [evidence index](.landmark/evidence/geometry-recursive-w239.json). Next falsifier:
  one legal JSON/Dynamic/LowCardinality owner intersection with stock bytes,
  prefix/arm/dictionary schedule, writer ATTACH and selected public consumers.
  Generic child serde alone does not qualify the enclosing runtime layout.
  Other state grammars, MV/projection analysis/writing and broad class
  decomposition remain open. Overall goal ACTIVE; local atomic commit only,
  no push authority. Memory/performance follows compatibility, not this slice.
- Decay: refresh after relevant source/runtime/compiler/codec/admission/consumer/
  helper/auditor/oracle changes or loss of temporary captures. Per-mark transport
  still reindexes/redecodes and can conservatively exhaust shared work budgets
  on large parts. No all-layout/version/product, whole-suite, RSS, throughput,
  <=10% slowdown, live-MV freshness or full-goal closure.

## Nominal Custom Geo recursive composition — W238

- Baseline `e33eec811840ce24499c3e6438036134977ff7e6`; VERIFIED finite
  descriptor/scalar/bulk/part/native certificate, root hostile verdict ROBUST
  within scope. Closed seven-name Custom owner carries an implicit exact
  Tuple/Array body. Descriptor wire stays name-only; existing visitors and
  shared publisher are reused without a codec per product. Four new production
  owners have separate files; this is not broad facade decomposition.
- The same 78 files pass 438 examples per mode, zero failures/errors/pending.
  Hidden alias expansion and cumulative codec/transport/result bounds hold.
  Three checksum-valid late Array/String/Variant corruptions reject before
  first/EOF callbacks; restoring exact bytes passes. One-example public gate
  RED and two mixed AF/QBit owner RED failures exposed real admission gaps.
  W109's two now-qualified negative forms moved to W238 positive coverage;
  malformed names and Nullable(Geometry) remain negative.
- Fresh separate depth-one source `f25eb93a0b890a3b87df05eb34e2af1f933b4089`
  (October 9, 08:08:30 UTC); the three relevant source files match the October 7
  snapshot. Native `26.10.1.1201`, build
  `d9bcb5ab007f0f6299f7f973f2642245bab3d028`, has separate lineage.
  Stock: 13 profiles, 60 actual native records, 54 successes plus four expected
  Code 43 and two Code 50 refusals. Each final mode has five fresh native records
  and a separate helper; paired ATTACH/CHECK=1, schema and literal full/middle/
  empty RowBinary plus independent raw audits pass. Direct BinaryBulk covers 13;
  public `.values`, scan/window/EOF cover six recursive forms. Bare typed APIs
  are local controls, not native helper coverage.
- Actual bytes reconcile all 230 generated part files: 27,478 bytes per mode.
  Formatting checks for 41 changed Crystal files and five Ruby syntax checks
  pass. Both auditors reject six in-scope coherent false-success mutations,
  with genuine/restored controls after each. The coordinated all-copy/all-witness
  seventh mutation is accepted: no cryptographic execution provenance claim.
  Copy preflight allows only 14 exact relative root-confined Atomic housekeeping
  links; audited parts and sidecars still reject symlinks. Earlier compiler/call-
  site, missing fixture roster and copy failures are plumbing, not certificates.
- Return pointer: [W238 frontier](docs/CUSTOM_GEO_RECURSIVE_FRONTIER.md),
  [evidence index](.landmark/evidence/custom-geo-recursive-w238.json).
  Next falsifier: qualify one still-legal runtime owner/layout intersection
  against stock descriptors, sparse/dictionary axes and physical prefixes;
  generic child serde alone cannot admit its enclosing owner. Geometry Custom,
  ordinary JSON shared actuals, typed Object/Nested runtime seams, remaining
  state grammars, MV/projection writing and broad class decomposition stay open.
  Overall goal ACTIVE; local atomic commit only, no push authority. Memory/
  performance follows compatibility; no <=10% slowdown claim.
- Decay: refresh after relevant source/runtime/compiler/codec/admission/consumer/
  helper/auditor/oracle changes or loss of temporary captures. Per-mark transport
  reindexes paired streams and may repeat frame decoding; large parts can
  exhaust consumptive budgets conservatively. No all-layout/version/product,
  whole-suite, RSS, throughput, live-MV freshness or full-goal closure.

## Opaque AggregateFunction min/max state leaves — W237

- Baseline `45eda6bc4f687a53d0648b7caab0dd8a6a96b950`; VERIFIED finite
  state/composition/native certificate, root hostile verdict ROBUST within
  scope. Unary parameterless version-zero min/max use original fixed carriers,
  signed Int32/NUL String framing or a Generic recursive child visitor.
  Argument policy/Profile and state layout have separate files. Reuse ordinary
  codecs with exact cursor spans and caller/shared depth/budgets; no product
  codec, finalized value or aggregate execution is added.
- Same 37 files: 208 examples per mode, zero failures/errors/pending. Original
  admission RED had eight errors and two passing earlier-function controls.
  Root public-constructor RED exposed a complete String frame over the default
  byte limit; the final pre-copy bound and exact/one-short controls pass.
  Standalone framed bytes/Generic traversal are bounded, not descriptor-tree
  work, allocator/RSS or transport output allocation.
- Separately pinned source `0ca8150d9b1d0886edb2e3b4ab65eebb768d0357`
  (October 7, not latest October 9) and native `26.10.1.1201`, build
  `d9bcb5ab007f0f6299f7f973f2642245bab3d028`. Both modes read 46 native
  profiles and publish 46 parts accepted by ATTACH/CHECK=1 and literal full/
  middle/zero RowBinary; separate raw audits pass. Stock has 123 actual native
  records (119 successes, four expected Code 43 refusals); each final mode has
  five fresh native records plus a separate helper. Three data marks plus the
  terminal record give native `system.parts.marks=4`.
- All 552 generated files reconcile by actual bytes: 57,234 bytes per mode.
  Final formatting and two Ruby 2.6 syntax checks pass. The auditor rejects
  seven in-memory coherent CHECK/status/signal/timeout/spawn forgeries and
  passes genuine/restored records. Raw captures are unchanged by that probe;
  audit consistency and selected hashes are not cryptographic provenance.
- Refutations: String absence differs from empty; legacy negative/zero/non-NUL
  spellings canonicalize on read. A present empty Tuple has a lawful zero-byte
  body. `ATTACH PART ... FROM` accepts syntax but its source denotes a detached
  directory name, not an absolute import path (Code 79); exact copied detached
  parts repair harness plumbing without relaxing state or oracle checks.
  Four LC String constructor controls and twelve empty-Tuple source controls
  are not persisted native profiles. Dynamic/Variant arguments are upstream
  refusals, while Nothing/SimpleAggregateFunction and other owners remain
  policy-unqualified; do not conflate the two reasons.
- Return pointer: [W237 frontier](docs/AGGREGATE_FUNCTION_MINMAX_FRONTIER.md),
  [evidence index](.landmark/evidence/aggregate-minmax-w237.json).
  Next: remaining legal owner/layout intersections and state leaves,
  MV/projection analysis/writing and large-facade decomposition. Overall goal
  remains ACTIVE; bounded local work/atomic commits only, no push authority.
  Memory/performance follows compatibility; no <=10% slowdown claim.
- Decay: refresh after relevant source/runtime/compiler/profile/codec/policy/
  consumer/helper/auditor/oracle changes or loss of temporary captures. No
  all-product/version/layout, whole-suite, aggregate/MV execution or full-goal
  closure. A generic child codec is reusable but does not prove an enclosing
  owner's dictionary, prefix, sparse axis or physical-version contract.

## Ordinary declared Object/Nested composition — W236

- Baseline `cda3ae3c72e61011293f9c272acc806de880f818`; VERIFIED finite
  declaration/physical certificate, root hostile verdict ROBUST within scope.
  Extend three existing declaration owners to preserve nominal Nested and its
  implicit named Tuple. Reuse leaf/value/bulk visitors and stream plans; no
  product-specific serializer or broad facade refactor is added.
- Source `0ca8150d9b1d0886edb2e3b4ab65eebb768d0357` and native
  `26.10.1.1201` build `d9bcb5ab007f0f6299f7f973f2642245bab3d028` are
  separate pins. Five nominal declared Nested paths (direct/Array/Tuple/Map/
  Variant) persist in stock and decode through both Crystal readers. Both modes
  write parts accepted by native ATTACH/CHECK=1 and independent literal full,
  middle and empty RowBinary: 50 stock processes plus 42 consumer processes
  per mode. Root audits actual argv/SQL/status/schema/file/RowBinary bytes.
- The same 21 files pass 114 examples per mode, zero failures/errors/pending.
  Implicit-Tuple/name budgets, borrowed-source preflight and existing owner
  guards hold. A local all-empty direct Nested part preserves six parent rows
  over three marks while its child payload files are empty. All 146 generated
  part files reconcile by actual names/bytes: 18,859 bytes per mode.
- Refutations: an empty child is not an empty real parent mark; missing source
  typed paths become native defaults, not recoverable absence. Native
  `system.parts.marks=4` includes the terminal record, not four data groups.
  ATTACH's optional invalidated-column file is an unordered exact two-name set,
  not an ordered roster. Selected payload validation is not authentication of
  unselected payloads. Each raw audit rejects eight forged process outcomes
  and six missing fields; compile/helper/auditor failures remain distinct.
- Ordinary typed-Object-Dynamic Nested actuals remain guarded; existing
  qualified QBit/shared-JSON branches are preserved. W235 static declared QBit
  refusal stays closed. A generic child codec does not prove an owner's legal
  grammar, dictionary/stateful-prefix or physical-version context.
- Return pointer: [W236 frontier](docs/OBJECT_DECLARED_NESTED_FRONTIER.md),
  [evidence index](.landmark/evidence/object-declared-nested-w236.json).
  Next: remaining legal owner/layout intersections, MV/projection gaps and
  broad facade decomposition; memory/performance comes afterward. Overall
  goal remains ACTIVE; no push authority and no <=10% performance claim.
- Decay: refresh after relevant source/native/compiler/profile/codec/policy/
  helper/oracle changes or loss of temporary captures. No all-version/product,
  whole-suite, native all-empty sixth profile, RSS/output-allocation bound,
  MV/projection or full-goal closure is claimed.

## Static declared Object/QBit refusal — W235

- Baseline `00cb48cfca26484913a63eb0b5f6e210ea37c8e2`; production unchanged.
  VERIFIED finite refusal/guard certificate, root hostile verdict ROBUST.
  Do not promote generic QBit serde or DataTypeFactory constructor acceptance
  into stock compatibility for static declared JSON paths.
- Native `26.10.1.1201` build `d9bcb5ab007f0f6299f7f973f2642245bab3d028`
  returned exact synchronous Code 43 for all 13 isolated QBit CREATE schemas:
  four element tags, custom stride, Array/Tuple/Map/Nested/Nullable and
  one-/two-arm Variant plus Array(Variant). A six-row ordinary JSON control
  passed exact schema, CHECK=1 and independent full/middle/empty RowBinary.
  Root audited all 23 actual process captures, not witness labels.
- Source pin `0ca8150d9b1d0886edb2e3b4ab65eebb768d0357` is distinct from
  runtime. `DataTypeObject.cpp:180-227` eagerly builds JSONExtractTree;
  `JSONExtractTree.cpp:2655-2833` has no QBit node. Wrapper and every-arm
  Variant recursion reaches the unsupported-type error before ingestion.
- Preserved local schema/parser/plan guards and ordinary/runtime controls:
  25 examples in each mode across 5 files, zero failures/errors/pending.
  Refusal classifier rejects 14 mutated records, a wrong expected leaf and
  4 missing-field records; 2 exact genuine forms pass. The earlier wrapper API
  error and candidate-spec RED are not successful stock type support.
- Return pointer: [W235 frontier](docs/OBJECT_DECLARED_QBIT_FRONTIER.md),
  [evidence index](.landmark/evidence/object-declared-qbit-refusal-w235.json).
  Next candidate: stock ordinary Nested declared paths, not static QBit
  admission without a changed upstream JSON tree or qualified alternate route.
  Overall goal remains active: remaining legal types/layouts, MV/projections,
  broad facade decomposition, then optimization. No push authority.
- Decay: refresh source/native/compiler/profile pins or after relevant guard,
  helper or oracle changes. Raw roots are temporary; replay when absent.
  No all-version/product, paired static-QBit part, whole-suite or performance
  claim. A refused candidate is progress, not an overall-goal blocker.

## Recursive Object-runtime/QBit composition — W234

- Active objective remains CH-compatible read/write types and MV/projection
  inspection before optimization. The overall goal remains active.
- Baseline: `2d28758be4f5dd6ef8935c1a9fb8847f36b0464f`. Scoped result:
  VERIFIED finite quiescent Wide/LZ4/Default/plain-mrk2 Object V3 runtime
  sites; root adversary ROBUST within scope. Reuse QBit leaf serde and existing
  static/Dynamic visitors for recursive non-Variant actuals under inferred
  Dynamic, declared typed Dynamic and advanced Shared Copy. New single-file
  owners adapt Object axes and share per-mark occurrence totals.
- Evidence: the same 69 files pass 430 examples per mode in 19 serial cohorts;
  final focused DEBUG passes 18. Fresh helpers and paired native audits pass
  three fixed profiles, with 29 shared stock and 33 fresh records/mode
  (95 distinct processes in the final pair). All 226 generated files match
  across modes by actual bytes, names, sizes and SHA-256: 34,497 bytes/mode.
  Formatting passes for 16 Crystal paths; three repository harnesses pass
  Ruby 2.6 syntax. Source/runtime differ; compiler and executed build commands
  are pinned, not asserted as cryptographic compilation provenance.
- Refutations: per-visitor caps do not share an Object-wide shape allowance;
  exact 514 size entries pass and 513 rejects. Shape extents alone omit repeated
  typed-Dynamic header reads, including unrelated non-QBit siblings: exact
  metadata+84 bytes passes, +83 rejects before any positive header/shape read.
  Omitted census/common-owner/prefix-charge seeds produce four/two/one precise
  assertion failures; exact source restoration precedes final regressions.
- Native profile fact: Object V3 wire tag is 4, advanced-chunked Shared version
  is 3. Wide bucket target 2 persists actual buckets 1/1/2 for typed/inferred/
  forced-shared profiles; empty Shared statistics are not configured buckets.
  Three data marks and the terminal mark give `system.parts.marks=4`.
- Evidence pressure: each final audit rejects seven coherent CHECK/status/
  invented-stream forgeries and passes after exact restoration. The auditor
  independently parses selected `j` metadata lanes. Extra-profile acceptance
  was a refuted hypothesis: zip failed closed before diagnostic hardening.
  Iterator, bucket-oracle, module-call, alias-schema and summary-field plumbing
  errors are not behavioral RED or successful native evidence.
- Boundary: static declared Object QBit paths, mixed runtime-owned siblings,
  borrowed SharedVariant, LC(QBit), aggregate arguments and unqualified physical
  profiles retain guards. Local recursive composition coverage is not all
  products/depths/parameters/layouts. Shape checks do not authenticate unseen
  payload; logical caps are not allocator/RSS/performance guarantees.
- Return pointer: [W234 frontier](docs/OBJECT_QBIT_RUNTIME_FRONTIER.md),
  [evidence index](.landmark/evidence/object-runtime-qbit-w234.json).
  Next discriminator: stock persistence for static declared Object QBit paths,
  before widening their declaration/parser owner. General MV/projection
  execution/writing, remaining types/layouts and broad facade decomposition
  remain open. Standing authority covers bounded local work/atomic commits,
  not push, production mutation or resumed optimization.
- Decay: refresh after relevant owners/consumers, fixtures/helpers/auditors,
  source/runtime/compiler or profile changes. Replay temporary raw roots when
  absent. Selected hashes do not cover every compiler input; raw audit checks
  consistency, not cryptographic provenance. Luna review is correlated; root
  independently ran native, regression and adversary checks.

## Recursive Dynamic/QBit composition — W233

- Active objective remains CH-compatible read/write types and MV/projection
  inspection before optimization. The overall goal is not complete.
- Baseline: `ae2e97f0f0c77a8b4c847b393eeb0697c1af2c47`. Scoped result:
  VERIFIED finite quiescent Wide/LZ4/Default/plain-mrk2 prepared Dynamic
  V3/BASIC recursive QBit actuals; root adversary ROBUST within this scope.
  Reuse existing static-product leaf serde and scalar/bulk visitors; dedicated
  single-file admission and shape schedule owners bind sparse Dynamic/Variant
  arms and Array/Map sizes. Default Object shared-child policy remains closed.
- Evidence: the same 52 affected files pass 345 examples per mode, including
  67 JSON controls individually. Both paired native modes and separate audits
  qualify three profiles and 43 records/mode (13 shared stock + 30 fresh;
  73 distinct processes across modes). All 206 generated files match by actual
  bytes, names, sizes and SHA-256: 30,770 bytes/mode. Formatting passes for
  18 owned Crystal files, three harnesses pass Ruby 2.6 syntax, selected hashes
  and both helper hashes match. Source and runtime are distinct pins.
- Refuted route: base/site rows cannot replace nested leaf occurrences.
  A checksum-valid hook-omission seed fails six late mark/selector/Variant/Array
  controls; exact source restoration passes. An earlier replacement-block
  fixture omitted frame CityHash, so its Variant/Array failures were not
  semantic evidence and are superseded. Exact retained count workspace passes
  at 5120 bytes and rejects at 5119 before positive shape reads. Unique shape
  lanes share the open-time budget; BASIC deltas preflight before tag reads.
- Harness pressure: each independent audit rejects six coherent CHECK-zero/
  message/status-label forgeries and passes after exact restoration. Exact
  local Atomic directory aliases pass 18 synthetic checks; 162 disallowed
  alias cases reject. Recorder/NamedTuple/equality/module-call plumbing errors
  were corrected before fresh captures, not relabelled into native passes.
- Boundary: neutral descriptors do not admit runtime payload ownership.
  Mixed runtime siblings, JSON/Object QBit paths, LC(QBit), aggregate arguments
  and unqualified serializers remain guarded. Shape validation is not unseen
  payload authentication; logical caps are not RSS/throughput guarantees.
  No all-depth/parameter/layout, whole-suite or performance claim.
- Open compiler branch: the ten-file JSON Proc-alias mismatch reproduces on
  clean W232 and with the new hook omitted. All files pass individually;
  virtual Proc argument interaction is a hypothesis, not a root-cause closure.
- Return pointer: [W233 frontier](docs/DYNAMIC_QBIT_RECURSIVE_FRONTIER.md),
  [evidence index](.landmark/evidence/recursive-qbit-dynamic-w233.json).
  Next: one concrete JSON/dictionary/layout boundary with native persistence.
  General MV/projection execution/writing and broad facade decomposition stay
  open. Standing authority is bounded local work/atomic commits, not push,
  production mutation or resumed optimization.
- Decay: refresh after owners/consumers, fixtures/helpers/auditors, source/
  runtime or profile changes. Temporary raw roots require replay when absent.
  Selected hashes are not all compiler inputs or reproducible-build proof;
  raw audits check consistency, not cryptographic provenance. Luna review is
  correlated; root independently executed native checks and adversary controls.

## Static Variant/QBit composition — W232

- Active objective remains CH-compatible read/write types and MV/projection
  inspection before optimization. The overall goal is not complete.
- Baseline: `c39fe85527e01217df15924510a7aac1efebeb89`. Scoped result:
  VERIFIED finite quiescent Wide/LZ4/Default/plain-mrk2 static Variant/QBit
  composition with BASIC discriminator/Map/Nullable serialization; ROBUST.
  Shared leaf serde and recursive visitors are reused. The existing admission
  owner enumerates canonical arms; the single-file complete schedule adds
  sparse arm axes and unique discriminator/size census. Writer and typed
  full/window/owned-value consumers keep existing owners.
- Evidence: the same 66 affected files pass 470 examples per mode; focused
  DEBUG passes 16. Fresh paired native captures and separate raw audits pass
  three fixed profiles and 54 raw process records per mode (26 stock + 28
  helper/native). All 130 generated files match across modes by actual bytes,
  names, size and SHA-256 (17,808 bytes/mode). Formatting passes for 15 owned
  Crystal paths; both scripts pass Ruby 2.6 syntax. Final selected 88-input
  and helper hashes match. Source and runtime are distinct pins.
- Refuted route: root-row cardinality is not Variant-arm cardinality. A
  schedule-omission seed fails four late discriminator/plane/Array/Map shape
  controls; exact restoration passes. Unique shape lanes share one open-time
  transport budget. Known count vectors are preflighted before shape reads.
  Each raw audit rejects six coherent CHECK-zero/message/status-label attacks
  with green summary metadata; exact restoration passes each time.
- Inconclusive test/harness errors were repaired, not converted into CH
  compatibility claims: invalid zero-row API, stale admission assertion,
  helper JSON iterator/root-prefix/Map-key mismatches and recorder finalization
  reading a path from a status-only record. Final native roots are fresh.
- Boundary: neutral descriptor/scalar acceptance does not grant runtime or
  physical admission. Source-valid mixed JSON/Dynamic siblings remain
  unqualified; existing Dynamic/Object/borrowed/LC(QBit)/aggregate-argument and
  Compact/sparse/custom/version guards remain. Complete shape is not unseen
  payload authentication; logical caps are not allocator/RSS guarantees. No
  whole-suite, all-depth/parameter/layout or performance claim.
- Return pointer: [W232 frontier](docs/RECURSIVE_QBIT_FRONTIER.md),
  [evidence index](.landmark/evidence/recursive-qbit-variant-w232.json).
- Next discriminator: one concrete runtime dictionary/JSON path/version
  boundary, reusing admitted child serde; do not enumerate a codec per product.
  General MV/projection execution/writing and large-facade decomposition stay
  open. Standing authority: bounded local work and atomic local commits; no
  push, production mutation or resumed performance work.
- Decay: refresh after owner/consumer, fixture/helper/auditor, source/runtime or
  profile changes. Temporary raw roots are regenerable caches, not proof when
  absent. Selected hashes are not all transitive compiler inputs. Luna review
  is correlated; root independently executed the checks and adversary controls.

## Recursive QBit static products — W231

- Active objective remains CH-compatible read/write types and MV/projection
  inspection. Performance stays deferred; the overall goal is not complete.
- Baseline: `79fa1b806056fd26c45bc7e1ff2eb028c799ad34`. Scoped result:
  VERIFIED finite quiescent Wide/LZ4/Default/plain-mrk2 Array/Tuple/BASIC Map/
  nominal Nested/eligible Nullable(Tuple) QBit products; adversary ROBUST.
  Shared leaf serde, path-keyed static sites and a complete occurrence schedule
  replace per-product work. New site/schedule owners have separate files.
  Reader/writer, typed full/windows and owned values share exact declarations.
- Evidence: the same 62 affected files pass 448 examples per mode; focused
  DEBUG passes 58. Both fresh native modes and separate raw audits pass eight
  profiles and 139 raw process records per mode. All 572 generated files match
  across modes by actual bytes, names, size and SHA-256 (75,570 bytes/mode).
  Final formatting passes for 24 Crystal files; 80 frozen inputs and both
  helper hashes match. Source and runtime are distinct pins.
- Refuted routes: row/first-sibling binding misses late second-site corruption.
  A schedule-omission seed fails second-sibling and nullable-ancestor controls;
  exact restoration passes. Mixed QBit subtree identity needs ordinary sibling
  values too, not only QBit leaves. Count rescue failures survive fresh cache
  and multi-module probes; lexical rescues and LLVM show a missing inferred
  effect edge. Explicit `@[Raises]` restores catches without widening the guard;
  the exact compiler cause remains unproven. The raw auditor's omitted recorder
  label failed closed; corrected-schema captures were regenerated. Each final
  audit rejects six CHECK/status-label forgeries and passes after restoration.
- Boundary: complete shape checks are not unselected-payload authentication.
  Shared size lanes consume one open-time budget. Known UInt64 schedule vectors
  are preflighted, but logical caps do not bound all allocation/RSS. No
  performance, all-depth/parameter/version/layout or whole-suite claim.
  Runtime Variant/Dynamic/JSON/Object products, LC(QBit), aggregate arguments
  and Nullable(Array/Map/Nested) retain their current guards.
- Return pointer: [W231 frontier](docs/RECURSIVE_QBIT_FRONTIER.md),
  [evidence index](.landmark/evidence/recursive-qbit-static-w231.json).
- Next discriminator: one concrete runtime/dictionary/physical-version boundary
  or genuinely missing aggregate-state leaf. Reuse admitted child codecs; an
  unqualified product is not automatically absent serde. General MV/projection
  execution/writing and large-facade decomposition remain open.
- Standing authority: bounded local implementation and atomic local commits;
  no push, production mutation or resumed performance work.
- Decay: refresh after owner/consumer, fixture/helper/auditor, source/runtime or
  profile changes. Temporary raw roots are regenerable caches, not substantive
  proof when absent. Luna review is correlated, not independent replication.

## Recursive QBit Array storage — W230

- Active objective remains CH-compatible read/write types and MV/projection
  inspection. Performance stays deferred; the overall goal is not complete.
- Baseline: `ac628f8a90c5c50e6ca9bfb204e64f65e9220b8a`. Scoped result:
  VERIFIED finite quiescent Wide/LZ4/Default/plain-mrk2 Array-chain QBit
  storage; adversary verdict ROBUST. Existing QBit leaf serde is reused.
  Admission/site, declaration, schedule and private writer adapter owners have
  separate files. Typed full/window and owned values share exact declarations.
- Evidence: the same 54 affected files pass 353 examples in DEBUG and RELEASE;
  final focused DEBUG passes 92. Each native mode and separate raw audit passes
  eight finite stock/library profiles and 155 raw process records. All 484
  generated files match across modes by actual bytes, names, size and SHA-256.
- Refuted routes: parent-row plane binding is not child-occurrence binding;
  NULL slots need planes. Per-mark complete-index replay fails a two-read
  control. A fresh shape-pass budget accepts an inspection-exhausted cap;
  sharing the open-time budget closes it. Neutral QBit metadata parsing must
  not bypass Count or runtime-container admission. An omitted-schedule seed
  fails late-corruption first-window preflight; exact restoration is verified.
  Raw CHECK-zero/nonempty-message forgeries reject in both final audits;
  original raw bytes restore exactly and audits pass.
- Boundary: complete shape validation is not unselected-payload authentication;
  full size lanes are bounded, but transient copies may overlap. No RSS,
  throughput, all-depth/native-parameter, all-layout or whole-suite claim.
  Tuple/Map/Nested/Variant and runtime-container QBit widening remain guarded.
- Return pointer: [W230 frontier](docs/RECURSIVE_QBIT_FRONTIER.md),
  [evidence index](.landmark/evidence/recursive-qbit-w230.json).
- Next discriminator: a genuinely missing aggregate-state leaf or one concrete
  multi-site/static/runtime physical state boundary. Reuse child codecs; do
  not equate an unqualified product with missing serde. General MV/projection
  writing/execution and large-facade decomposition remain open.
- Standing authority: bounded local implementation and atomic local commits;
  no push, production mutation or resumed performance work.
- Decay: refresh after owner/consumer, fixture/helper/auditor, source or runtime
  changes. Source and runtime pins differ. Temporary raw roots are regenerable
  caches, not proof when absent; Luna review is correlated, not replication.

## Offline projection child windows — W229

- Active objective remains compatible read/write types and MV/projection
  inspection. Performance stays deferred; the overall goal is not complete.
- Baseline: `3eeeb10cda0aabde95cf776b0ff9dc8120a21d45`. Scoped result:
  VERIFIED finite quiescent Atomic/exact-MergeTree offline child windows;
  adversary verdict ROBUST within that scope. The new facade delegates to
  existing child serde/window readers, not a new codec. Full and window
  admission share one private class in its own file.
- Evidence: the same 37 affected files pass 200 examples in DEBUG and RELEASE.
  Both native modes and separate raw audits pass six finite stock profiles,
  30 direct child window queries, 60 library results and 62 native processes.
  Count children have three rows per six-row parent; intra-mark and complete
  later-child preflight controls are included.
- Refuted routes: retaining only the first parent fails three controls and
  errors on a fourth. An auditor that ignores CHECK failure messages accepts a
  coherent forgery. Exact three-column success comparison now rejects that
  forgery in both final modes; exact restoration returns audits to PASS.
- Boundary: no parent substitution, live Active/freshness, general engines,
  new type admission, projection writing/execution, whole-suite or speed claim.
  Native empty past-EOF and library BoundsError are intentional distinct APIs.
- Return pointer: [W229 frontier](docs/PROJECTION_WINDOW_FRONTIER.md) and
  [evidence index](.landmark/evidence/projection-window-w229.json).
- Next concrete type discriminator: a stock Wide `Array(QBit(BFloat16, 16))`
  with empty and uneven arrays across marks. Reuse the QBit leaf; distinguish
  per-occurrence plane binding from a missing codec. The source Memory witness
  alone does not qualify persisted MergeTree support. Numeric min/max aggregate
  states are a genuinely new grammar; wrapped Avg needs separate qualification.
- Standing authority: bounded local implementation, hostile review and atomic
  local commits; no push, production mutation or resumed performance work.
- Decay: refresh after facade/admission/child reader, fixture/helper/auditor,
  source or runtime changes. Temporary raw roots are regenerable evidence
  caches, not proof when absent. Luna review is correlated, not replication.

## Offline materialized-view metadata — W228

- Active objective remains ClickHouse-compatible read/write types and MV/
  projection inspection. Memory/performance is deferred; this slice does not
  complete the overall objective.
- Baseline: `6a8a31ee125188363361d50408159341dbb1318a`.
- Scoped result: VERIFIED offline MV declaration inspection and explicit
  resolution against current local physical-table metadata only (adversary
  verdict: ROBUST). Detached declarations preserve exact SELECT/WITH text,
  optional inner engine and tagged named/explicit-inner/implicit-inner target.
  Direct source-reference completeness is conservative and syntactic; unknown
  query shapes have no partial references. Resolution proves identity, not
  target contents.
- Evidence: same 35 affected specs pass 187 examples in DEBUG and RELEASE,
  zero failures/errors/pending. Paired native runs and separate raw audits each
  qualify 11 views, 26 actual metadata files and 20 process records per mode
  (19 successes and one expected stock table-function refusal). Two refresh/
  security guards, two resolver negative controls and an ordinary projection
  metadata control are included. Both audits reject coherent equal-width
  cross-database target-reference forgery in helper JSON and captured raw
  stdout despite green original statuses; exact restoration returns both
  audits to pass.
- Frozen helper SHA-256: DEBUG
  `c6962ed70ac99ecdd0b91ef2ebd8cf391aab1807f1113d8ddbf1f0d2421588c5`;
  RELEASE `105f1d7fe16b50dcbe6328130ae56817816f4580d0b643fdc4ce26a8da2948a2`.
  Native/evidence roots and run logs are indexed by
  [the W228 evidence packet](.landmark/evidence/materialized-view-metadata-w228.json)
  and [the W228 frontier](docs/MATERIALIZED_VIEW_METADATA_FRONTIER.md).
- Refuted routes: ignoring SAMPLE/comma suffixes falsely completed a partial
  relation inventory; discarding table-as-string-literal tokens manufactured
  `lab.AS`. Both are fixed by conservative unknown classification and have
  source-backed regression coverage. A suggested SharedSet/Join inner-target
  restriction was also rejected: that parser guard belongs to table creation,
  while the MV target parser accepts the measured MergeTree form.
- Scope boundary: not full SQL analysis, source existence/dependency graph,
  INSERT-trigger completeness, query execution, Active/freshness state, general
  MV/projection support, full-repository coverage or performance.
- Return pointer: [W228 frontier](docs/MATERIALIZED_VIEW_METADATA_FRONTIER.md).
  Full goal stays active; performance stays deferred; no push authority.
- Type-roadmap correction: child serde already composes recursively; distinguish
  a new leaf codec from per-occurrence physical state/layout, consumer admission,
  missing native qualification and source-invalid trees. Do not count every
  unmeasured recursive product as an unimplemented serializer.
- Next discriminator: qualify the next source-valid MV/projection inspection
  form or a genuine remaining leaf/layout integration gap before widening it;
  retain unknown-versus-empty and declaration-versus-runtime-state boundaries.
- Decay: refresh after parser/analyzer, descriptor/resolver, fixture/helper,
  source or runtime changes. Temporary raw roots are evidence caches and must
  be regenerated if missing; do not interpret their absence as success.

## Aggregate state boundary — W227

- Active objective: ClickHouse-compatible read/write types and MV/projection
  inspection. Memory/performance optimization remains deferred; the overall
  objective is not complete.
- W226 baseline: `0402a6bbfd8512105589acb8b1500a75780dbadc`.
- W227 pairs opaque AggregateFunction(avg,T) states across 37 source-valid leaf
  kinds and eligible argument shells. The numerator is 8/16/32 bytes; the
  denominator is bounded canonical VarUInt, not a fixed stride or blob length.
  Nullable argument absence is one flag byte. Exact argument descriptors remain
  nominal metadata, not child value lanes. One new Avg layout owner has its own
  file; existing static/Variant/Dynamic routes reuse it.
- Refuted route: the non-Count fixed-width assumption does not hold for Avg.
  Adjacent 127/128/16384/max counts and Nullable/sentinel controls distinguish
  boundaries. Logical role root.data and physical column stream v are different
  namespaces; corrected harness expectations preserve both exact checks.
- Evidence: 346 examples in the same 58 affected spec files in DEBUG/RELEASE;
  148 paired native root profiles (136 base + 12 metadata), 13 computed probes
  and 162 audited raw processes per mode (160 successes + two expected Enum
  refusals). All 1,776 generated files agree by actual bytes and inventory.
  Scope is finite quiescent Wide/LZ4/Default/plain-mrk2, not all products,
  aggregate execution, live-part safety or performance.
- Hostile audit: a coherent retained-file forgery initially passed the auditor.
  Independent actual before/after file equality now rejects it; successful-exit
  CHECK-zero also rejects in both modes. Exact restoration returns audits green.
  Inventory covers files, not empty-directory topology; helper provenance comes
  from the externally pinned, root-recorded builds.
- Return pointer: [Avg frontier](docs/AGGREGATE_FUNCTION_AVG_FRONTIER.md)
  and [scoped evidence index](.landmark/evidence/aggregate-function-avg-w227.json).
- Still closed: JSON aggregate actuals, Object shared aggregate envelopes,
  borrowed persisted Dynamic/aggregate states, the legacy fixed-union Dynamic
  API, unsupported aggregate families/versions and source-invalid wrappers.
- Next discriminator: choose the next aggregate state grammar or MV declaration/
  target/dependency inspection slice. Classify leaf, wrapper context/layout,
  consumer integration and source-invalid gaps separately; obtain independent
  stock-authored evidence before widening persisted support. MV/projection
  metadata/explicit child reading is not general execution or writing.
- Standing authority: bounded local implementation, hostile review and atomic
  local commits. This slice does not authorize push, remote history changes,
  production-data mutation or restarting performance work.
- Decay: refresh after codec/admission/layout/fixture/helper/source/runtime
  changes. Temporary raw roots are an evidence cache; regenerate with the
  recorded commands if unavailable. Do not treat their absence as success.
