# CrystalClick releases

## Unreleased

- Reserve the String output once when all decoded inputs fit a single
  Wide merge mark. On EPYC, [four-part ChEMBL merges](benchmarks/WIDE_MERGE_DATASETS.md#single-mark-string-reservation-on-epyc)
  took 6.04% less time than `aa33b283` and 2.47% less than `7e96cc8c`
  across 144 paired runs. The full process improved against both.
  Subsequent scan times varied by host and part count.

- Shorten the lifetime of one large LZ4 decode buffer during staged
  single-mark String verification. In [180 matched M2 Max runs](benchmarks/WIDE_MERGE_DATASETS.md#staged-string-buffer-lifetime)
  eight GEOROC inserts took 4.15% less time at the paired median.
  The p95 did not improve. The EPYC replay saved 5.55% on eight
  GEOROC inserts. With four ChEMBL parts on EPYC, merging took about
  3.5% longer and the combined time leaned slightly slower with
  uncertainty spanning zero. Public views keep their existing lifetime.

- Avoid per-file output buffers for text metadata in the ordinary
  WidePart key and String pair and the profiles that share its helpers.
  The pair saves 192 KiB of allocations per part in Crystal 1.22.3.
  See the [M2 Max measurements](benchmarks/WIDE_MERGE_DATASETS.md#eight-georoc-parts-on-m2-max)
  for the limits of the timing result.

- Reduce temporary LZ4 frame space for large, compressible WidePart
  String marks. The [four-part GEOROC comparison](benchmarks/WIDE_MERGE_DATASETS.md#large-string-frames-on-epyc)
  recovered the EPYC insert regression after catalog reuse. The worker
  can retry once at full capacity. The file format and all checks stay
  unchanged.

- Keep up to eight active WidePart readers across catalog rechecks.
  Ordinary inserts can verify cached metadata while admitting new parts.
  [Matched measurements](benchmarks/WIDE_MERGE_DATASETS.md#rechecking-active-wide-parts)
  show lower insert times at 8 and 16 parts overall and a small regression
  at 4 parts. File checks and publication rules are unchanged.

- Release oversized WidePart String buffers after the worker finishes
  writing and hashing them. [Matched insert measurements](benchmarks/WIDE_MERGE_DATASETS.md#oversized-widepart-string-buffers)
  show lower GEOROC and ChEMBL medians on three hosts. The file format,
  staged readback and idle buffer limits are unchanged.

- Verify staged WidePart UInt64 keys and String values concurrently
  when the encoder worker is available. Both readers must finish before
  the primary index check and publication. [Three-host results](benchmarks/WIDE_MERGE_DATASETS.md#parallel-verification-of-staged-widepart-streams)
  show faster single-writer inserts with spare cores and slower inserts
  on one EPYC CPU.

- Keep live writer references visible to the garbage collector during
  WidePart worker waits on Apple silicon. Under concurrent inserts a
  lost path or checksum record could misdirect publication or abort
  the writer. The regression test forces collection during a wait.

- Reuse the checked LZ4 prefix bounds when extending a WidePart match
  backward. [Three-host measurements](benchmarks/WIDE_MERGE_DATASETS.md#widepart-lz4-backward-match-extension)
  show lower String encoding time on Linux with identical part bytes.
  Full insert timings remain inconclusive.

- Compress independent key and String streams concurrently for eligible
  WidePart inserts. Reuse one worker per process and keep the serial path
  under contention. [Write measurements](benchmarks/WIDE_MERGE_DATASETS.md#parallel-widepart-stream-compression)
  include two series per host and a separate replay of the original
  ClickHouse 27.1 and bundled LZ4 encoders.

- Filter WidePart LZ4 short-word candidates by tag and history distance
  in one comparison. Keep the exact prefix check and probe order.
  [Insert measurements](benchmarks/WIDE_MERGE_DATASETS.md#widepart-lz4-match-search-and-insert-time)
  cover four public projections on Apple silicon, Graviton and EPYC.

- Reduce WidePart LZ4 probe and match emission costs while preserving
  encoded bytes on the tested inputs. [Write measurements](benchmarks/WIDE_MERGE_DATASETS.md#widepart-string-encoding-and-insert-time)
  show lower String frame time in all twelve cases and lower total
  insertion time in both series on each host. Individual insert times
  varied, especially on the shared Mac.

- Speed up bounded LZ4 literal copies and narrow T64 groups during WidePart
  readback. Keep independent staged comparisons and exact decoding when
  the private intermediate cannot fit padding.
  [Paired write measurements](benchmarks/WIDE_MERGE_DATASETS.md#widepart-decompression-during-staged-readback)
  show lower combined decoder time on three hosts. The full Mac recheck
  was flat and Linux insert savings were below one percent.

- Reduce repeated WidePart catalog checks for ordinary typed columns and
  compare staged split String marks directly with their input slices.
  [Write measurements](benchmarks/WIDE_MERGE_DATASETS.md#catalog-admission-and-staged-string-verification)
  show lower total insert time on three hosts. The complete staged
  recheck improved on the Mac and was nearly flat on Linux.

- Defer the WidePart LZ4 bulk comparison until four more words match.
  [Write profiles](benchmarks/WIDE_MERGE_DATASETS.md#widepart-write-profiles-and-lz4-match-extension)
  show lower frame encoding time on all three hosts. Full writes improved
  slightly on Linux. The macOS measurements were mixed.

- Reduce [WidePart insertion time](benchmarks/WIDE_MERGE_DATASETS.md#physical-streams-and-paired-staged-readback)
  by reusing the key buffer, packing nested T64 directly, filtering LZ4
  misses and validating staged UInt64/String marks together. The retained
  tag never replaces a byte comparison.

- Verify staged split String marks through `ReadOnlyString` and reuse
  [validated part generations](docs/mergetree-wide-merge.md#reusing-an-admitted-catalog-generation)
  across ordinary UInt64/String inserts. The API and disk format are unchanged.

- Decode split WidePart String lengths and build byte offsets in groups of
  eight with SSE2 or NEON. Keep scalar validation for long strings, partial
  groups and exceptional inputs. See the [full-read comparison with
  ClickHouse 27.1](benchmarks/WIDE_MERGE_DATASETS.md#simd-string-lengths-and-offsets).

- Add [streaming inserts and stable multi-part merges](docs/mergetree-wide-merge.md)
  for embedded UInt64/String tables. Readers can hold an older generation
  through publication. Large parts support bounded sequential typed scans.

- Pack repeated data in both UInt64 Wide pair writers with bounded LZ4 matches.
  Keep staged readback, checksums and exclusive publication. See the
  [write and parallel read comparison](docs/mergetree-wide-pack.md)
  against the previous writer and ClickHouse 27.1.

- Add [`WidePart.open_reusable_numeric`](docs/mergetree-wide-reuse.md)
  for repeated reads of one numeric column from an immutable offline
  part on Unix. A block owns the mapping and read access expires on exit.

- Speed up numeric Wide range reads and batch private scalar payloads for
  primitive numeric bulk decoding. See the [paired measurements](docs/mergetree-wide-rowbinary.md)
  and the separate ClickHouse RowBinary formatter and HTTP controls.

- Compare [MergeTree reads by type](docs/mergetree-types.md) with the
  ClickHouse 26.12 and 27.1 testing storage readers on Linux x86-64 and
  macOS arm64. The suite includes reproducible fixtures, corruption
  controls, raw observations and separate read and serialization metrics.

## 0.10.1

### Upgrading

Keep the shard name `crystal-click`, the `CrystalClick` namespace and your
[public imports](docs/sdk-guide.md#choose-an-entry-point). The old checkout file
`src/crystal_click.cr` forwards to `src/crystal-click.cr`. The implementation
now lives in `src/crystal-click/internal/`. Code that reached into the old
`src/crystal_click/` directory should use a public entry point instead.

### Native reads

- Find returned Native receive buffers by availability and share the
  existing idle capacity between 64 and 512 KiB lanes. The
  [Linux receive benchmark](docs/sdd/08-native-read-cost.md#receive-cache-stability)
  can also measure collection count and CPU per query.
- Protect the filled range shown to a Native receive callback even if
  it raises or returns without consuming the prefix. A later dedicated
  read and refill can no longer overwrite an escaped slice.
- Reduce work when decoding equal-width short strings from Native TCP
  and TLS. Sequential string and Map key scans now follow validated
  lengths within a receive buffer. Returned slices keep the same
  read-only lifetime. See the [Linux measurements and limitations](docs/sdd/08-native-read-cost.md#reading-short-strings-in-a-wide-block).

### Documentation and benchmarks

- Build the combined API with `shards install` and `crystal docs`. The optional
  `db` adapter dependency is installed for development. Applications using the
  base client still need no database adapter.
- Resolve generated source links against the revision being documented.
  Unpacked source archives use local source pages with line anchors.
- Exercise all public imports from an independent application in weekly CI.
  The loopback TLS test certificates now support strict Python validation.
- Reproduce the [Compact MergeTree comparison](docs/mergetree-benchmark.md)
  with the [Linux x86-64 scripts and timing data](docs/mergetree-benchmark-linux.md)
  for ClickHouse 26.12 and 27.1.

## 0.10.0

The first tagged release brings the ClickHouse client, binary formats and
MergeTree tools together in one Crystal shard. Start with the
[installation and first query](docs/sdk-guide.md#install-the-shard) or
[read a local data root](docs/library-guide.md#inspect-an-offline-catalog).

### Client

- Stream Native SELECT results over TCP or verified TLS. Use typed parameters,
  records, owned batches or read-only byte views.
- Track progress and cancel with a query handle. Inspect a running query by ID,
  compare EXPLAIN PLAN and PIPELINE, and read recorded execution statistics.
- Batch INSERTs and distinguish a confirmed write from a rejection or an
  unknown outcome. Reconcile ambiguous writes before retrying.
- Use bounded connection pools, pinned sessions, replica routing, HTTP/HTTPS,
  metrics, tracing or the optional crystal-db adapter.

### Formats and storage

- Read and write Native blocks and RowBinary streams on Crystal IO.
  Transfer batches between supported files, clients and storage adapters.
- Inspect offline Atomic catalogs, read selected columns from Wide and Compact
  parts, and create standalone parts for supported schemas.
- Maintain a separate Crystal-owned embedded MergeTree table with local inserts,
  scans, merges and recovery.

### Compatibility and operating limits

Use Crystal 1.21 or later. Storage requires libzstd. The SDK supports an
[explicit set of 22 type shapes](docs/sdd/00-crystal-click-sdk.md#s3-type-profile)
and uncompressed Native payloads. HTTP responses are buffered and bounded.
Storage has [separate format and codec profiles](docs/storage-reference.md).
Only open a quiescent copy of a ClickHouse data root. Keep new parts and
embedded tables outside a running server's directories.

The [qualification report](docs/sdd/07-platform-qualification.md) covers
specific macOS and Linux arm64 environments and local ClickHouse builds
26.9.22.1, 26.11.1.2919 and 27.1.1.2331-testing. The last is a development
build. Hosted ClickHouse Cloud and production clusters need separate validation.
