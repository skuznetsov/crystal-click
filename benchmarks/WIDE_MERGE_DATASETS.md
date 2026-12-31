# Small public Wide parts

These benchmarks compare the embedded CrystalClick table with the native
ClickHouse 27.1 MergeTree implementation. They use small projections of
[public datasets](https://trillionrows.com/) served by the ClickHouse playground.
Each row has a UInt64 key and a binary String. Other columns and original
table engines are outside the comparison.

| Source table | Rows | Key and value | Ingestion order |
| --- | ---: | --- | --- |
| [mta_subway_station_monthly_ridership](https://trillionrows.com/dataset/mta) | 49,512 | ridership, station_complex | month, station_complex_id |
| [musicbrainz_area](https://trillionrows.com/dataset/musicbrainz) | 120,212 | id, name | last_updated, id |
| [georoc_references](https://trillionrows.com/dataset/georoc) | 23,512 | id, reference | year NULLS LAST, id |
| [chembl_docs](https://trillionrows.com/dataset/chembl) | 8,192 | doc_id, abstract | doc_id |

The query converts keys with `toUInt64` and missing abstracts to empty strings.
The limits guarantee four equal runs. Split in ingestion order, then stably
sort each quarter by key. Equal keys preserve source and row order. Each
fixture record contains a little-endian UInt64, a little-endian UInt32 byte
count and exactly that many payload bytes. The bounds are 64 KiB per value
and 64 MiB of aggregate values. Each public RowBinary response is capped at
16 MiB. The manifest records exact SQL and both hashes. A changed snapshot
requires a new measurement.

## Reproduce

Use Bash, Python 3.11+, curl, Crystal 1.22.3 with libzstd, Clang, CMake and
Ninja. Set CH_SRC to a clean ClickHouse checkout with submodules at
`5990dbacadd0f1d4cfbc52e5301140dd274fb90a` and CH_BUILD to a new out-of-tree
directory. Use a case-sensitive volume on macOS. CH_LOCAL points to a separate
official ClickHouse 27.1 executable for the independent check. Run from the
repository root in fresh local directories. The source build is much larger
than the data. Reuse a matching Release build by skipping the configure/build
command for the reference.

```bash
set -euo pipefail
mkdir -p runs/work runs/kept
python3 -B scripts/prepare_wide_merge_datasets.py runs/data --fetch > runs/data.json
python3 -B scripts/prepare_wide_merge_datasets.py runs/data | cmp - runs/data.json
(cd scripts && python3 -B -m unittest test_wide_merge_datasets)
export CRYSTAL_PATH="$PWD/src:$(crystal env CRYSTAL_PATH)"
crystal build --release benchmarks/mergetree_merge.cr -o runs/merge
crystal build --release benchmarks/mergetree_dataset_reader.cr -o runs/reader
opts=()
if [ "$(uname -s)" = Linux ]; then opts=(--jemalloc); fi
python3 -B scripts/build_mergetree_reference.py "$CH_SRC" "$CH_BUILD" --clickhouse-source 27.1 "${opts[@]}"
python3 -B scripts/wide_merge_build.py --clickhouse "$CH_SRC" --build-dir "$CH_BUILD" --output "$PWD/runs/native"
cpp=runs/native/clickhouse-wide-merge
python3 -B scripts/smoke_wide_merge_datasets.py runs/merge "$cpp"
probe=(python3 -B scripts/benchmark_wide_merge_datasets.py --sdk runs/merge --cpp "$cpp" --work runs/work)
fixtures=()
for f in runs/data/*.bin; do fixtures+=(--fixture "$f"); done
"${probe[@]}" "${fixtures[@]}" --rounds 24 --output runs/own.json
"${probe[@]}" "${fixtures[@]}" --rounds 24 --same-input --output runs/same.json
for f in runs/data/*.bin; do
  "${probe[@]}" --fixture "$f" --readers 0 --rounds 1 --retain-pair --output "runs/kept/$(basename "$f").json"
done
python3 -B scripts/verify_wide_merge_datasets.py "$CH_LOCAL" runs/data runs/kept/*.json > runs/verified.jsonl
python3 -B scripts/benchmark_wide_dataset_readers.py --reader runs/reader --cpp "$cpp" --data runs/data \
  --work runs/work --output runs/reader.json runs/kept/*.json
```

Use only your own disposable retained directories. Retained records contain
local paths. Keep them in place until both checks have finished. To replay a
frozen snapshot, put the four original `.rowbinary` files in runs/data and
omit `--fetch`. Compare the resulting manifest with the original.

## What the clocks cover

Each case excludes a warmup pair. Each measured pair runs fresh processes in
balanced randomized order. All cases have four Wide parts and 8,192 rows per
mark, including a short last granule where needed.

* With each engine writing its own inputs, time the sum of four writes through
  publication. Input generation and typed column materialization are outside
  the clock. Workers start after all inserts.
* With `--same-input`, ClickHouse attaches copies of SDK parts before timing.
  The runner checks all four directory digests, including metadata. The SDK
  reproduces those files for each run. There is no writer comparison here.
* Time `merge_parts` through publication, including the SDK's staged readback
  and catalog recheck, versus `StorageMergeTree::optimize(final=true)`.
  Output packing and service guarantees can differ. Both probes independently
  check every ordered key and String outside the clock. The verifier attaches
  separate retained copies, runs `CHECK TABLE` and compares natural row order
  with a stable sort of each original RowBinary projection.
* Both probes emit `scan_scope=retained_columns_v1`. The `scan_ns`
  interval ends when the entire merged key and String output is retained,
  after all concurrent readers have stopped. Shape checks stay inside.
  The SDK opens the table and calls `part_paths` before timing. It then
  runs `scan_typed` with live catalog checks and retains every pair of
  key and value windows. The default build uses typed Strings. With
  `-Dwide_string_view` it retains the original read-only views. Native
  C++ starts from the attached part, creates a reader and columns, and
  calls `readRows` for the whole part. Reader creation, allocation and
  batching costs differ. Neither arm starts from a preserved reader.
* `verify_ns` measures the independent ordered check of all keys and
  binary values from the exact output held above. A mismatch aborts the
  sample before any timing is emitted. There is no reread. A very small
  smoke fixture may verify within one Darwin clock tick. Both intervals
  must be positive in the timed dataset matrix. Older studies below
  include the row oracle in the scan interval unless marked otherwise.
* For a separate equality experiment, build the current SDK harness with
  `-Dwide_string_view -Dwide_compare_probe` against both SDK revisions.
  Add `-Dwide_batch_compare` for the candidate. Both SDK arms independently
  pack the fixture in expected merge order after verification, using the
  retained batch shapes. Only the equality checks are in `comparison_ns`.
  The `row` build compares individual ReadOnlyString values. The `batch`
  build calls `WideStringView#bytes_equal?` once per window. This experiment
  compares equal values. Reference construction, reading, key comparison
  and the required row oracle are outside it. Native C++ has no extra
  equality probe, so whole-process times include different work.
* Two retained readers repeatedly scan the first source part's entire key
  column. They check every key on every scan. Report the sum of worker rates
  over their own idle windows of at least 20 ms. During the merge count only
  complete scans enclosed by that merge, divided by its duration. The idle
  and active numbers measure different intervals. No String or SQL query
  throughput is implied.
* The separate reader control uses each producer's first part in turn. Both
  readers scan identical bytes. Only the pre-merge idle window of the C++
  probe counts. The SDK opens the retained part directly. This does not test
  importing foreign parts into the SDK table.

The initial run used an M2 Max on macOS 26.7.3 and SDK sources at
`8a9f4a71b75e4afe7d4b7b50322d8ea9701c4c13`. ClickHouse won 383 of 384 merge
pairs. On identical SDK inputs without readers, the median paired C++/SDK
merge-time ratios were 0.462 for MTA, 0.422 for MusicBrainz, 0.412 for GEOROC
and 0.396 for ChEMBL. Reader rankings depended on the producer. Recheck when
changing the data, source revision, build, layout, reader count or host.

## Scaling a fixture in the two probes

Set `WIDE_MERGE_REPEAT` only for direct probe invocations. Pass the original
row count per part. Both probes repeat each sorted run, adding one more
`max_key + 1` to the key range for every copy. Each copy preserves ties,
part boundaries and payloads. They reject key overflow, more than 512
copies, more than one million rows per part, more than four million rows
total or more than 240 MiB of expanded String payload per part. The
original size checks still apply before expansion. On Linux the C++ probe
uses ClickHouse's environment accessor because the bundled musl disables
ordinary `getenv`.

For example, after the build above, use a fresh path for each process.

```bash
for engine in runs/merge "$cpp"; do
  root=$(mktemp -d runs/work/scaled-XXXXXXXX)
  WIDE_MERGE_FIXTURE="$PWD/runs/data/georoc_references.bin" WIDE_MERGE_REPEAT=90 \
    "$engine" "$root/output" fixture 4 5878 0 1
done
```

An input containing UInt64::MAX, such as the pinned ChEMBL projection,
needs a separate order-preserving dense key remap before expansion.
Keep the original fixture for the unscaled comparison. Report repeated
data separately from unique source rows. The SDK reuses immutable String
objects during setup and C++ copies their contents. Both setup steps are
outside the timers, but their different memory footprints can affect cache
and allocator behavior. Repeat runs in rotated order and measure physical
file sizes independently of the uncompressed payload.

## Previous LZ4 density comparison at `bb876ba`

Measure the four initial directories together and the merged directory
separately. Sum the file lengths, including marks, indexes and metadata.
Keep the checked directory digests and ordered RowBinary hashes. A smaller
String payload alone cannot establish a smaller part.

At `bb876ba` the UInt64/String writer and merge sink used the same bounded LZ4 paths.
Irregular keys reuse equal high bytes from the preceding word. Positive
fixed strides retain literal frames. Length probes compare aligned words
and pairs, while text probes can select a five-byte match. The encoder
checks the bytes of every match and falls back to the literal bound. Each
writer can reuse a 64 KiB position table. The decoder, checksum and staged
publication checks are unchanged.

The original projections produced the following physical byte counts with
the density encoder, the preceding SDK at `1a0fd69` and the pinned native
build above. The inventories matched on Linux x86-64, Linux ARM64 and macOS
ARM64. Inputs are sums over four parts, outputs are one part each.

| Dataset | SDK inputs | CH inputs | Previous SDK output | SDK output | CH output |
| --- | ---: | ---: | ---: | ---: | ---: |
| MTA | 489,228 | 543,158 | 737,975 | 488,308 | 316,836 |
| MusicBrainz | 1,613,330 | 1,786,510 | 2,428,367 | 1,674,747 | 1,085,267 |
| GEOROC | 3,083,702 | 3,446,127 | 3,930,078 | 3,113,487 | 3,357,945 |
| ChEMBL | 1,482,661 | 1,630,307 | 1,942,487 | 1,468,533 | 1,581,530 |

Inspect the codec byte in every compressed frame, including the nested
codec list for multi-codec blocks. All input streams used plain LZ4.
ClickHouse stored the first ChEMBL input as a sparse String column with
25 nonempty values, 2,023 defaults and a 42-byte offsets stream. Only
the stored lengths can be compared directly. Check all row positions
with the RowBinary oracle. On these outputs ClickHouse used T64
with LZ4 for keys and most String lengths. Some GEOROC length frames used
T64 alone. Both engines used LZ4 on the String payload with different
frame boundaries. The SDK wrote smaller payload streams on all four
projections. Numeric streams accounted for the much larger MTA and
MusicBrainz outputs relative to ClickHouse.

The smaller SDK parts cost time. Without background readers, the density
encoder increased median write and merge times on all twelve host/dataset
pairs versus the previous SDK. ClickHouse also finished all twelve checked
scan, write and merge cases faster. The SDK had higher combined key
throughput during the merge in eleven cases with two readers. ChEMBL on
M2 Max was the exception. These comparisons use medians of twelve paired
rounds per case after warmup. Recompute after changing fixtures, codecs,
builds, host load, reader counts or timed intervals.

## T64 and LZ4 on the same four projections

The UInt64/String writer and merge sink now transpose keys and lengths
independently, per mark. For 64 rows through 4 MiB of aligned words, the
encoder considers the ClickHouse UInt64 byte variant of T64 and its
two-codec T64 followed by LZ4 representation. It keeps T64 alone if the
second stage cannot recover its framing costs. A candidate must beat
the literal bound. Smaller and oversized marks retain the previous LZ4
policy. String contents still use LZ4. Old LZ4 parts remain readable.
Readers predating this change cannot decode the new T64 frames.

The decoder checks the outer size, the nested block sizes, the UInt64
cookie, the number of planes, the recovered extrema and the unused rows
in the last matrix. The mark reader charges the intermediate as decoded
work. Reusable workspaces count both buffers. The merge cursor accepts
T64 only on the key and length lanes. It still checks the frame hash,
mark range, ordered keys, String lengths and stream totals. The optimized
LZ4 copies use initialized history and the existing disjoint output margin.
These paths do not implement signed T64 or the bit variant.

Run the codec oracles and the mixed-mark reader checks from the repo root.

```bash
crystal spec spec/wide_t64_compatibility_spec.cr spec/wide_t64_spec.cr \
  spec/lz4_fast_decode_spec.cr spec/wide_lz4_numeric_packing_spec.cr \
  spec/wide_merge_cursor_spec.cr spec/wide_merge_sink_spec.cr
```

The baseline is `bb876ba`. The native reference uses the pinned ClickHouse
revision above with its own codec choices. Sum the four input directories
and compare the single merged output separately. All counts below are
physical bytes, including the metadata. For each checked part the official
ClickHouse 27.1.1.2425 executable ran `CHECK TABLE` and exported ordered
RowBinary for comparison with the fixture. The comparison includes the
sparse ChEMBL input described above.

| Dataset | Previous inputs | SDK inputs | CH inputs | Previous output | SDK output | CH output |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| MTA | 489,228 | 316,362 | 543,158 | 488,308 | 308,351 | 316,836 |
| MusicBrainz | 1,613,330 | 1,072,059 | 1,786,510 | 1,674,747 | 1,044,475 | 1,085,267 |
| GEOROC | 3,083,702 | 2,971,550 | 3,446,127 | 3,113,487 | 2,996,363 | 3,357,945 |
| ChEMBL | 1,482,661 | 1,440,084 | 1,630,307 | 1,468,533 | 1,428,722 | 1,581,530 |

On the merged parts, SDK String payload streams match the previous SDK
byte for byte. The MTA key stream shrank from 201,252 to 69,813 bytes and
MusicBrainz from 547,801 to 39,193. The SDK used T64 alone on some GEOROC
length frames. Size differences also reflect frame boundaries, codecs and
metadata. They cannot be extrapolated to other schemas or larger parts.

The four-dataset medians below use the SDK time divided by the native
ClickHouse time within each paired round. Take the median of 12 ratios
per case after warmup, then the median of those four case medians per
host. Larger values mean the SDK took longer. The first three columns
use no background readers. The fourth uses two key readers.

| Host | Checked scan | Write four | Merge | Merge with readers |
| --- | ---: | ---: | ---: | ---: |
| Linux x86-64 EPYC | 5.06× | 3.73× | 2.28× | 2.32× |
| Linux ARM64 Graviton5 | 4.67× | 3.20× | 2.22× | 2.16× |
| macOS ARM64 M2 Max | 7.66× | 3.59× | 2.78× | 2.91× |

ClickHouse led all 12 cases for each of the first three intervals. The
two key readers had higher combined throughput in the SDK in 11 of 12
cases during the merge. This dropped to 7 of 12 when ClickHouse read
copies of the SDK parts. The two-reader window depends on merge duration.
The shared Graviton5 job reached its 320 MiB cgroup limit with swap disabled
and no OOM kills. The SDK scan includes catalog checks and typed String
materialization. The native scan checks column views.

Relative to the previous SDK, median paired time decreased by 4.2% for
the checked scan, 0.7% for write and 3.2% for merge across the 12 cases.
A 7.6% longer ChEMBL scan on EPYC and a 2.7% longer MTA merge on EPYC
were among the regressions. Small differences can reflect host noise.

A separate in-memory M2 Max probe used the checked output frames and
12 balanced rounds. Process CPU time for String payload decompression
improved by factors of 1.06 to 1.24 versus the previous SDK. Expanding
eight rows at once beat scalar T64 on seven of eight numeric streams.
Every numeric stream still cost more CPU time to decode than the previous
LZ4 representation. These measurements exclude hashing and I/O. Rerun
the comparison after changing the data, code, builds or timing boundaries.

## Full scans after a four-part merge

Compare the updated SDK to `63ff2d4` and the pinned ClickHouse 27.1
Release build above. Use the same four projections and include the exact
row comparator in every scan. Measure each engine on its own merged
output. The SDK starts at `scan_typed` on a reopened table and returns
owned Strings in batches. The native timer starts with an already
attached part, creates a reader, calls `readRows` once and checks column
views. Neither timer measures a SQL query or a preserved reader.

The following p50 values are milliseconds without background readers.
Each cell shows previous SDK / updated SDK / ClickHouse, with 12
balanced rounds per case after warmup. The uninstrumented programs are
`mergetree_merge.cr` and `clickhouse_read_rows/wide_merge.cpp`.

| Projection | Linux x86-64 EPYC | Linux ARM64 Graviton5 | macOS ARM64 M2 Max |
| --- | ---: | ---: | ---: |
| MTA | 9.188 / 6.302 / 1.619 | 5.642 / 3.786 / 1.094 | 8.499 / 5.290 / 0.978 |
| MusicBrainz | 17.512 / 11.942 / 2.821 | 11.189 / 7.874 / 2.356 | 16.754 / 10.549 / 2.046 |
| GEOROC | 24.338 / 13.316 / 6.264 | 14.867 / 8.664 / 4.009 | 22.534 / 10.975 / 3.319 |
| ChEMBL | 11.287 / 7.057 / 2.831 | 6.763 / 4.267 / 1.274 | 8.514 / 5.295 / 1.732 |

Compute each time ratio within a round, take the median over rounds
and then the median over the four projections. Recompute the previous
SDK in this same run. Do not substitute timings from the earlier study.

| Host | Previous / updated | Previous / CH | Updated / CH |
| --- | ---: | ---: | ---: |
| EPYC | 1.53× | 4.83× | 3.22× |
| Graviton5 | 1.51× | 4.87× | 3.38× |
| M2 Max | 1.67× | 7.24× | 4.19× |

The updated SDK beat the previous SDK and trailed ClickHouse in all
144 paired rounds. All 12 nearest-rank scan p95 values also decreased
versus the previous SDK. With 12 samples each p95 is the observed
maximum. Another 144 rounds with two key readers during the merge gave
the same scan ranking. Both readers stop before the full scan. The
Graviton5 job saw memory pressure at a 320 MiB cgroup limit with swap
disabled and no OOM events. Across the 12 cases without readers the
median paired write time fell 0.5% and merge time rose 0.4% versus the
previous SDK. Individual merge medians changed by up to about 3% in
either direction.

Separate diagnostic builds on M2 Max timed the following stages in
milliseconds. Each entry is an independent p50 over 12 scans. All six
orders of the three builds ran twice, with a fresh process per sample.
SDK read sums keys, lengths, payload and String construction per sample.
The C++ setup includes schema, reader and column preparation. Remaining
checks, batch handling and cleanup fall outside the listed stages.

| Projection | SDK setup before / after | SDK read before / after | CH setup / readRows | Compare updated SDK / CH |
| --- | ---: | ---: | ---: | ---: |
| MTA | 1.965 / 1.180 | 5.574 / 3.733 | 0.012 / 0.601 | 0.626 / 0.381 |
| MusicBrainz | 2.198 / 1.232 | 10.508 / 6.974 | 0.018 / 0.934 | 1.726 / 0.953 |
| GEOROC | 1.939 / 1.141 | 18.702 / 8.032 | 0.017 / 2.666 | 1.177 / 0.629 |
| ChEMBL | 1.986 / 1.175 | 6.113 / 2.665 | 0.012 / 1.322 | 0.386 / 0.212 |

On GEOROC, raw payload time including file access fell from 15.05 to
4.65 ms. On MusicBrainz the length stream went from 30 reads to 15,
while constructing owned Strings still took 3.10 ms. Allocations and
GC can shift between stages. These diagnostics do not isolate codec CPU
time, and the stage proportions need separate measurement on Linux.

The single-part path reuses the reader admitted during the same locked
inventory. A direct UInt64 and split String pair uses one checked length
vector per mark. It preflights the materialization budget and checks the
actual values before delivery. The raw stream may keep one lookahead
LZ4 frame per scan, up to 2 MiB encoded and 4 MiB decoded. It compares
the entire current frame to a private snapshot before reuse. The existing
size, mark, frame, lookahead and optional checksum checks still apply.
Ordinary typed scans do not rehash all data. Both SDK builds produced
identical part files. The independent official 27.1.1.2425 check covered
`CHECK TABLE` and ordered RowBinary on the retained input and output parts.

Run the focused regression checks with
`crystal spec spec/wide_full_scan_spec.cr spec/wide_full_scan_frames_spec.cr`.
The on-disk format is unchanged. The previous reader can consume these
parts. Rerun timings after changing the source, snapshot, build options,
host constraints or scan contract.

## Packed String marks with the existing typed API

The baseline for this comparison is `4fb468a`. The direct
`UInt64, String` scan now holds one private payload and an array of
exclusive Int32 byte ends per split String mark. Empty values repeat the
previous end. Lengths are UInt64 on disk. The decoder checks the 64 MiB
range bound before narrowing, verifies the exact payload size and
checks both row counts before the mark's first callback. These checks
also run when a consumer skips the String accessor. The existing frame,
lookahead, inventory and optional checksum checks remain in force.

The first `strings_for` call materializes the requested batch as ordinary
Crystal Strings. Batch copies share publication of the same array.
The returned `Slice(String)` remains callback-scoped. Retained individual
Strings have their own storage. Full consumers still pay for constructing
a String per nonempty value. A range read returning an array materializes
the entire requested range. Single-stream String decoding is unchanged.

Use the same projections, merge and scan boundaries as above. The primary
comparison takes 12 balanced rounds after warmup, with no background
readers. Every timed scan checks every key and payload. The SDK includes
a fresh locked inventory and typed access. ClickHouse 27.1 starts with an
attached part and constructs a reader for `readRows`. Each engine reads
its own merged part. In the additional shared-input control, ClickHouse
merges the SDK inputs and reads its own output. Two key readers in the
second workload run only during the merge. They stop before the scan.

Full scan p50 in milliseconds, shown as baseline / packed / ClickHouse.

| Projection | Linux x86-64 EPYC | Linux ARM64 Graviton5 | macOS ARM64 M2 Max |
| --- | ---: | ---: | ---: |
| MTA | 6.299 / 5.749 / 1.566 | 3.925 / 3.287 / 1.062 | 5.842 / 5.074 / 1.018 |
| MusicBrainz | 12.003 / 11.196 / 2.527 | 7.719 / 7.125 / 2.272 | 10.631 / 10.093 / 1.988 |
| GEOROC | 13.949 / 12.251 / 6.404 | 9.496 / 8.580 / 4.009 | 10.674 / 9.451 / 3.298 |
| ChEMBL | 6.863 / 6.669 / 2.769 | 4.259 / 4.001 / 1.354 | 4.643 / 4.566 / 1.587 |

For each case, take the median of paired packed / reference times.
Summarize a host by the median of its four case ratios. Scan time fell
8.5% on EPYC, 6.9% on Graviton5 and 7.9% on M2 Max. The packed reader
led the baseline in all 12 cases and 121 of 144 rounds. It still took
3.06, 2.97 and 3.90 times as long as ClickHouse respectively. ClickHouse
led every case, including the shared-input control. These are different
API costs on small, warm, two-column projections.

The nearest-rank p95 is the maximum of 12 observations. It increased on
M2 Max for GEOROC (11.277 to 12.416 ms) and ChEMBL (5.552 to 5.591 ms).
After merges with two readers, the updated SDK led the baseline in 11 of
12 cases. EPYC ChEMBL took 1.3% longer by paired median, with six wins
out of 12. The Graviton5 job reached its 320 MiB cgroup limit with swap
disabled for the job and zero OOM events. The hosts were shared.

A separate M2 Max Release diagnostic sampled the change in
`GC.stats.total_bytes` around each scan. It used one discarded pair and
12 alternating pairs per projection. Each fresh process first verified
both columns, then scanned both again consuming only keys. Compare the
same scan position across builds. Full-scan median allocated bytes fell
4.41% on MTA, 4.74% on MusicBrainz, 0.61% on GEOROC and 0.71% on
ChEMBL. Skipping `strings_for` saved 44.0% to 50.0% against the
corresponding baseline. These are cumulative managed allocations,
including scan setup. They do not measure peak memory.

Recheck decoding and callback behavior with
`crystal spec spec/wide_string_offsets_spec.cr spec/wide_packed_strings_spec.cr spec/wide_full_scan_spec.cr spec/wide_full_scan_frames_spec.cr`.
Both SDKs produced identical part trees, matched to the official
27.1.1.2425 checks of retained parts and ordered RowBinary results.
Rolling back the reader requires no data migration. Refresh the comparison
after a change to the source, build settings, fixtures, resource limits
or scan contract.

## Full scans with read-only String views

A consumer of the direct UInt64 and split String pair can compare binary
values without constructing a Crystal String for each row.

```crystal
table.scan_typed(["pk", "v"]) do |batch|
  values = batch.string_view_for("v")
  batch.values_for("pk", UInt64).each_with_index do |key, row|
    value = values[row]
    puts key if value.bytes_equal?("a\0b")
  end
end
```

For a standalone split String column, use
`part.each_string_view("v") { |values, mark_index| ... }`.
`WideStringView` checks the row index within its window and returns a
`CrystalClick::ReadOnlyString` value. Byte indexes are zero-based.
`bytesize`, `empty?`, `[]`, `each_byte`, `bytes_equal?`, equality and
hashing use binary data, including NUL and invalid UTF-8. A view request
on an unsupported carrier raises `UnsupportedFormatError`. Existing
`strings_for` callers still get a `Slice(String)` on demand. Replacing
a slot in that slice cannot change the decoded bytes seen by a view.

Each returned value keeps the mark's private decoded payload alive,
including after the callback, reader closure and removal of the part.
Keeping one short value may retain a whole mark. Use `to_s` or
`to_bytes` to detach a copy. Even an arbitrary IO receives a copy.
The backing slice is private because protected methods in Crystal can
also be called by unrelated types in the same namespace. This is an API
boundary for SDK-returned values. It assumes trusted library code and
does not protect against unsafe pointer operations or type redefinition.

The mark reader checks all lengths and the exact payload and row counts
before exposing a window. Frame, lookahead, metadata, inventory and
configured checksum checks still run. The normal scan does not recompute
full-file hashes. The representation on disk is unchanged. Switching back
to `strings_for` needs no data migration.

Use SDK revision `70fca03` as the baseline with the same benchmark
source from this revision. Compile the candidate benchmark with
`-Dwide_string_view` and the baseline without that flag. The flag selects
the consumer in the benchmark only. The library API is always available.
The fixture path in both builds compares each key and all payload bytes
to the same ordered expectations. A separate control changing one final
byte after writing the parts must fail with `incorrect merged row`.
The synthetic 16-byte control has different validation code and is
excluded from these timing results.

The primary comparison covers the four projections above, with 12
balanced rounds after warmup and no background readers. Each engine reads
its own merged Wide part. The SDK timer includes locked catalog validation,
decoding and checking both columns. Native ClickHouse 27.1 starts with
the output attached, constructs a reader, calls `readRows` and compares
the results via column views. This measures two API paths on warm data.
It does not isolate decoding, reuse a persistent reader or measure SQL.
In the shared-input control ClickHouse merges copies of the SDK inputs
and reads its own output. The two readers in the secondary workload
scan keys only during the merge and stop before the full scan.

Full scan p50 in milliseconds, shown as previous SDK / read-only view / ClickHouse.

| Projection | Linux x86-64 EPYC | Linux ARM64 Graviton5 | macOS ARM64 M2 Max |
| --- | ---: | ---: | ---: |
| MTA | 5.920 / 5.094 / 1.604 | 3.243 / 2.384 / 1.038 | 5.088 / 4.272 / 1.027 |
| MusicBrainz | 11.271 / 9.270 / 2.570 | 7.068 / 5.781 / 2.220 | 9.894 / 7.544 / 1.926 |
| GEOROC | 12.124 / 9.782 / 6.384 | 8.847 / 6.969 / 4.065 | 9.619 / 7.787 / 3.245 |
| ChEMBL | 6.932 / 4.394 / 2.884 | 3.979 / 2.878 / 1.262 | 4.588 / 3.859 / 1.688 |

For each projection take the median of the 12 within-round view /
reference time ratios. For each host take the median of its four ratios.
Full scan time fell 18.2% on EPYC, 25.9% on Graviton5 and 17.7% on
M2 Max. The view led the previous SDK in 12 of 12 cases and 141 of 144
paired rounds. It took 2.40, 2.30 and 3.15 times as long as ClickHouse
respectively. ClickHouse led every case by the paired median, including
the shared-input control. After merges with two readers the view led the
previous SDK in all 144 rounds. ClickHouse again led every case.

A separate M2 Max Release diagnostic measured the change in
`GC.stats.total_bytes` during each complete scan after one discarded pair
and 12 alternating pairs per projection. Median managed allocations fell
41.34% on MTA, 41.44% on MusicBrainz, 43.55% on GEOROC and 49.83% on
ChEMBL. On a second pass requesting both columns and consuming only keys,
the two builds differed by at most 0.17%. These counts cover scan setup
and validation and do not measure peak memory or RSS.

The hosts were shared. The Graviton5 job reached its 320 MiB cgroup
limit, with swap disabled for the job and zero OOM events. In the primary
matrix MusicBrainz on Graviton5 was the only increase in nearest-rank p95,
from 7.284 to 10.054 ms. With 12 rounds this is the observed maximum.
A separate follow-up selected this case after seeing the results. With
the same binaries, matching part trees and 60 more balanced rounds, the
view led in 58 rounds. The p95 was 6.179 ms for the view, 7.289 ms for
the previous SDK and 2.430 ms for ClickHouse. The follow-up stayed below
the cgroup limit. It does not establish why the original spike occurred
and is excluded from every primary aggregate.

Both SDKs wrote identical part trees. Fingerprints matched retained
parts checked by official ClickHouse 27.1.1.2425 with `CHECK TABLE`
and ordered RowBinary output. Recheck the contract with
`crystal spec spec/wide_string_view_spec.cr spec/wide_string_offsets_spec.cr spec/wide_packed_strings_spec.cr spec/wide_full_scan_spec.cr spec/wide_full_scan_frames_spec.cr`.
Remeasure after changes to the build, fixture, host limits, reader,
validation settings or scan consumer.

## Full scans with per-stream lookahead and checked mappings

The baseline is `a4cabdd`. Both builds use the same
`benchmarks/mergetree_merge.cr`, `--release -Dwide_string_view` and
the full key and byte comparison. The frozen projections contain 49,512
MTA, 120,212 MusicBrainz, 23,512 GEOROC and 8,192 ChEMBL rows. Each
fresh process merges four parts before scanning the result. The primary
case has no additional readers. Two key readers in the secondary case
stop before the scan. Each case excludes one warmup round and balances
the order of the four probes over 12 measured rounds.

A fresh locked catalog inventory still checks every scan. For the
canonical single ordinary part, the reader already admitted by that
inventory determines the small-part route. This avoids repeating the
threshold probes for the primary index, row count and three streams.
Multi-part, large-part and alternate projections keep their existing
dispatch. This assumes cooperating processes and immutable committed
parts as in the [embedded table contract](../docs/mergetree-wide-merge.md).

The direct pair scan keeps separate readers for keys, lengths and
payload. Each stream retains at most one lookahead snapshot per part,
bounded to 2 MiB of encoded input and 4 MiB of decoded output plus
applicable padding. Reuse requires the same offset and exact equality
of the entire encoded frame, including its checksum field. The existing
checksum policy runs before reuse. The default typed scan checks sizes
and structure without hashing every data file. The decoder still visits
the next boundary before publishing the current mark. Writable keys
have their own storage and String views retain private decoded bytes.

Each stream still opens the live file without following a final symlink
and checks the descriptor for every nonempty range. A read-only shared
mapping can be reused only after the source identity, size and
modification time checks. A changed identity disables mapping reuse.
The three mappings close on part exit, including exceptions and early
returns. No mapping or catalog decision is carried across scans.
The shared reader lock prevents cooperating writers from reclaiming
the parts. The catalog lock only covers inventory. The no-follow open checks the leaf
file. It does not pin every parent directory against out-of-band
replacement or make a mapping safe against external truncation.
The change does not alter part bytes or require a data migration.

The SDK includes catalog and reader admission. The native ClickHouse
27.1 probe starts with an attached part, creates a reader and uses
`readRows` with column views. Both compare every key and value to the
fixture. In the shared-input control ClickHouse merges copies of SDK
inputs and scans its own result. These warm API timings include the
consumer and do not measure SQL throughput or isolated codec speed.

Full scan p50 in milliseconds, shown as previous SDK / updated SDK / ClickHouse.

| Projection | Linux x86-64 EPYC | Linux ARM64 Graviton5 | macOS ARM64 M2 Max |
| --- | ---: | ---: | ---: |
| MTA | 5.074 / 4.405 / 1.598 | 2.486 / 2.142 / 1.034 | 4.062 / 3.699 / 0.984 |
| MusicBrainz | 9.200 / 7.848 / 2.750 | 5.692 / 4.899 / 2.207 | 7.431 / 6.380 / 1.861 |
| GEOROC | 9.927 / 9.541 / 6.473 | 6.405 / 6.011 / 3.925 | 7.223 / 7.240 / 3.042 |
| ChEMBL | 4.382 / 4.832 / 2.768 | 2.814 / 2.830 / 1.266 | 3.793 / 3.641 / 1.506 |

For each projection, take the median of 12 within-round updated /
reference time ratios, then take the median of four ratios per host.
Full scan times fell 9.2% on EPYC, 8.8% on Graviton5 and 5.4% on M2 Max.
The updated SDK led the previous SDK in 11 of 12 primary cases by this
measure and 113 of 144 paired rounds. It took 2.26, 2.13 and 2.90 times
as long as ClickHouse respectively. ClickHouse led all 12 cases with
both its own and shared inputs. After merges with two readers the
updated SDK led the previous SDK in 10 cases and 107 rounds. It trailed
on EPYC GEOROC by 1.5% and ChEMBL by 1.1%. ClickHouse led all 12 cases
with each input choice in this condition as well.

The strongest improvement was on MTA and MusicBrainz. The small
differences on other projections need caution. On EPYC ChEMBL, the
updated SDK lost 7 of 12 rounds. Its paired median time rose 1.0%,
while the separate p50 values rose from 4.382 to 4.832 ms. On Graviton5
ChEMBL and M2 Max GEOROC the separate p50 values also rose despite
small paired improvements. Nearest-rank p95 is the maximum of 12
samples. It rose on Graviton5 GEOROC (6.903 to 7.554 ms), Graviton5
ChEMBL (3.000 to 3.088 ms) and Mac ChEMBL (4.008 to 4.057 ms).
All hosts were shared. The Graviton5 job, including tests, reached its
320 MiB limit with swap disabled and zero OOM events.

### Phase measurements

Separate SDK Release builds timed one catalog admission and accumulated
checked frame decodes, data opens, descriptor stats, path size lookups,
mmap and munmap calls within the scan. These runs used one discarded
pair and 12 alternating pairs per projection without background readers.
The catalog interval runs from just before scan timing to entry into
the typed pair scan. Data counters start after that point. They exclude
file closes, later page faults outside the measured operations and
the snapshot comparisons. The uninstrumented comparisons above contain
no diagnostic counters. The two sets of timings are not additive.

Diagnostic phase times in microseconds, previous SDK → updated SDK.
Each cell takes the median of four projection medians. The open
column is included in open + stat. The grouping gives each dataset
equal weight and can hide differences in both directions.

| Host | Catalog admission | Decode | Open | Open + stat | Map + unmap |
| --- | ---: | ---: | ---: | ---: | ---: |
| EPYC | 893.0 → 870.6 | 2,870.2 → 2,249.6 | 70.1 → 41.4 | 127.1 → 96.7 | 171.3 → 58.6 |
| Graviton5 | 400.2 → 389.7 | 1,888.5 → 1,493.5 | 28.2 → 17.0 | 55.4 → 43.0 | 123.0 → 45.2 |
| M2 Max | 1,189.5 → 1,217.5 | 1,782.0 → 1,518.8 | 227.0 → 219.5 | 266.8 → 257.5 | 101.0 → 28.8 |

Catalog effects were small relative to decode time. With the same
within-round calculation as for full scans, the catalog interval fell
2.3% on EPYC, 3.8% on Graviton5 and 0.4% on M2 Max. On the Mac,
the separately aggregated medians in the table rose by 28 µs.
A post-hoc Mac check kept the same instrumented binaries and ran
60 more alternating pairs per projection after one discarded pair.
The paired catalog time fell 2.2% across projections. It improved on
MTA, GEOROC and ChEMBL but rose 2.1% on MusicBrainz (26 wins in 60).
The follow-up is excluded from the primary results. These mixed
observations give little support for a large catalog speedup on macOS.

Each projection had identical operation counts across all three hosts.
MTA went from 33 to 21 checked decodes and from 21 to 3 mappings.
MusicBrainz went from 73 to 45 decodes and 45 to 3 mappings.
GEOROC went from 13 to 9 decodes and 9 to 3 mappings. One-mark ChEMBL
still required 3 of each. Live data opens stayed at 21, 45, 9 and 3
respectively. The change avoids repeated decoder and mapping work.
It uses a scoped descriptor for live opens and leaves the LZ4 kernel
unchanged. These measurements cannot separate all interactions between
the changes.

The two revisions produced identical physical part trees. Official
ClickHouse 27.1.1.2425 verified matching retained parts with
`CHECK TABLE` and ordered RowBinary output. The tests cover final symlink
substitution, same-size inode replacement, T64 mutations with restored
mtime, callback errors, oversized frames and escaped String views.
Run `crystal spec spec/wide_full_scan_spec.cr spec/wide_full_scan_frames_spec.cr spec/wide_string_view_spec.cr spec/embedded_merge_tree_table_spec.cr spec/mmap_data_source_spec.cr`.
Repeat the measurements after changes to the reader, codec, inventory
contract, benchmark consumer, fixtures, toolchain or host limits.

### Reusing checked part generations on the full scan

The baseline is `40bb2ba20287c845d06afe4cf718cf2a149ef938`. Both SDK
builds use Crystal 1.22.3, release optimization, `-Dwide_string_view`
and the same merge harness. ClickHouse 27.1 uses the native release
harness at `5990dbacadd0f1d4cfbc52e5301140dd274fb90a`. The four frozen
projections have a UInt64 key and a binary String. Each fresh process
writes four inputs, merges them and checks every merged row in order.
A discarded warm-up precedes 12 balanced rounds per case. The primary
comparison has no readers during the merge. Two readers during the merge
and the native attachment of copies of SDK inputs are separate controls.

The SDK opens the table and calls `part_paths` before timing the checked
scan. The candidate can reuse the parsed reader from that inventory.
It still validates live marker intervals, file identities and exact
metadata under the existing locks. ClickHouse starts with the output
part attached, creates a reader, executes one `readRows` call and checks
the materialized columns. No MarkCache or uncompressed cache is supplied.
The native harness enables compressed-block checksums. The SDK preserves
its existing size and structural validation policy. The two scopes differ
in setup, output representation, codec mix and verification work.

Full scan p50 in milliseconds, shown as previous SDK / updated SDK / ClickHouse.

| Projection | Linux x86-64 EPYC | Linux ARM64 Graviton5 | macOS ARM64 M2 Max |
| --- | ---: | ---: | ---: |
| MTA | 4.419 / 3.752 / 1.637 | 2.112 / 1.852 / 1.069 | 3.708 / 2.899 / 0.986 |
| MusicBrainz | 7.673 / 7.156 / 2.783 | 4.800 / 4.524 / 2.241 | 7.129 / 6.068 / 2.314 |
| GEOROC | 9.801 / 9.193 / 6.560 | 6.451 / 6.144 / 4.014 | 8.198 / 7.346 / 3.620 |
| ChEMBL | 4.936 / 4.251 / 2.882 | 2.881 / 2.393 / 1.246 | 3.821 / 3.103 / 1.718 |

The host comparison takes the median of the 12 paired time ratios per
projection, then the median across four projections. A lower time ratio
is better. The p95 values in the accompanying report are the maximum of
12 observations. They are weak evidence about tails.

Separate diagnostic binaries use one fresh process per trial and rotate
all six orders of baseline SDK, candidate SDK and ClickHouse twice.
The SDK records open, explicit path inventory, the checked scan and a
second checked scan on the same handle. Its catalog interval includes
locking and inventory through entry to the canonical reader. It measures
frame decoding, data opens, descriptor and path status, map and unmap
calls, and the callback that checks keys and String views. For ClickHouse
the probe measures reader construction, `readRows`, comparison, and the
nested compressed block decode and checksum calls. Thread-local profile
events count file opens, read calls, bytes and compressed blocks. These
diagnostic times carry instrumentation overhead. The headline results
above use the uninstrumented binaries.

| Host | Scan time change vs previous SDK | Updated SDK time / ClickHouse | Updated SDK wins vs previous | Catalog p50 before / after (µs) | Open p50 before / after (µs) |
| --- | ---: | ---: | ---: | ---: | ---: |
| EPYC | −11.2% | 1.88× | 39 / 48 | 867 / 238 | 1,014 / 1,274 |
| Graviton5 | −7.9% | 1.78× | 40 / 48 | 400 / 93 | 496 / 592 |
| M2 Max | −18.3% | 2.37× | 48 / 48 | 1,178 / 366 | 1,488 / 1,861 |

The last two columns take the median of four diagnostic p50s, rounded
to microseconds. Cache population made every initial open slower.
The interval from open through explicit path inventory and the first
scan improved in all 12 cases, as did the second scan on the same
handle. The primary scan won 127 of 144 pairs against the previous
SDK and two against ClickHouse. ClickHouse led by median paired time
in every projection on every host, including the shared-input control.
After merges with two key readers, the updated SDK won 132 of 144
pairs against the previous SDK. Workers had stopped before timing
the scan. These were shared hosts. The M2 Max baseline ChEMBL sample
maximum was 22.53 ms. The Graviton5 job reached its 320 MiB cgroup
limit with no swap allowance and no OOM kills.

Decode time was lower in the updated SDK than in ClickHouse in only
two cases, EPYC GEOROC (4.21 vs 4.73 ms) and EPYC ChEMBL (1.96 vs
2.02 ms). On MusicBrainz the respective SDK and ClickHouse decode
times were 2.58 and 0.99 ms on EPYC, 1.45 and 0.68 ms on Graviton5,
and 1.42 and 0.46 ms on M2 Max. Key and value comparison took longer
in the SDK in all 12 cases. Subtracting the comparison interval within
each trial still left the SDK behind in each case. On EPYC GEOROC,
time outside catalog, frame decode, measured stream calls and comparison
fell from 3.04 to 0.62 ms on the second SDK scan. These residuals include
scheduling and instrumentation. They do not identify the cost of
allocation, page faults or any other single cause.

The native sized String path computes offsets and total length before a
bulk read into the resized character array. The file reader can decode
straight into the destination when the block, seek position and padding
permit it. See `SerializationString.cpp` in
`deserializeBinaryBulkWithSizeStream` and `CompressedReadBufferFromFile.cpp`
in `readBigWithPadding` at the pinned ClickHouse revision. These are code
paths available to the native reader. The timing probes pool decoder
paths and cannot isolate an individual optimization or LZ4 kernel.

Candidate and baseline SDK part files matched byte for byte. Official
ClickHouse 27.1.1.2425 checked matching retained parts with `CHECK TABLE`
and ordered RowBinary. The following specs cover generation
changes, exact metadata invalidation, bounded fallback, live data frames
and overlapping scans.

```sh
crystal spec spec/wide_catalog_generation_spec.cr spec/wide_catalog_reuse_spec.cr spec/wide_catalog_live_spec.cr
```

Remeasure after changes to inventory, validation, codec selection,
projection, consumer, build settings or host limits. The results are specific to these projections
and these hosts.

## Direct output for paired WidePart scans

This comparison starts at `407862bb6539fe4b1c3e05ede2024c317c912c42`.
Both SDK builds use the same `-Dwide_string_view` consumer. The new
reader can transfer an exact, independently owned decoded UInt64 frame
to the key column and adopt the first decoded String length frame.
Both versions can already adopt the raw LZ4 String payload. Building
checked Int32 offsets, storing compressed lookahead and decoding nested
codecs still require memory. Shared and partial frames retain a copy path.
The checksummed numeric reader keeps its existing destination handling.

Use the four projections above, four inputs per merge, one excluded
warm-up and 12 balanced measured rounds. The primary condition below
uses no background readers. The SDK opens the table and calls
`part_paths` before the clock. The scan includes catalog admission and
every key and value comparison. ClickHouse 27.1 constructs a reader over
its attached merged part, calls `readRows` and checks every row. It uses
synchronous pread, compressed block checksum verification and no supplied
MarkCache or uncompressed cache. The SDK uses its existing SizeChecked
policy. The APIs, integrity policies and physical layouts differ.

Full scan p50 in milliseconds, shown as previous SDK / updated SDK / ClickHouse.

| Projection | Linux x86-64 EPYC | Linux ARM64 Graviton5 | macOS ARM64 M2 Max |
| --- | ---: | ---: | ---: |
| MTA | 3.734 / 3.118 / 1.567 | 1.771 / 1.813 / 1.042 | 2.893 / 2.888 / 0.988 |
| MusicBrainz | 7.137 / 6.384 / 2.737 | 4.538 / 4.450 / 2.363 | 5.733 / 5.854 / 2.017 |
| GEOROC | 9.265 / 9.421 / 6.476 | 6.151 / 6.099 / 4.074 | 6.530 / 6.476 / 3.067 |
| ChEMBL | 4.251 / 4.274 / 2.841 | 2.652 / 2.626 / 1.308 | 2.697 / 2.647 / 1.427 |

Within each projection take the median of paired SDK time ratios.
Across the four projections the median change was −3.1% on EPYC,
−0.1% on Graviton5 and −0.8% on M2 Max. The corresponding updated SDK
times relative to ClickHouse were 1.76×, 1.83× and 2.47×. The SDK won
80 of 144 pairs against the previous version and zero against ClickHouse.
ClickHouse also led all 12 projection medians when given copies of the
SDK input parts. With two key readers during merge, stopped before
the scan, the SDK won 83 of 144 pairs against the previous version
and five against ClickHouse. These small shared-host samples give
weak evidence for a general scan speedup. With 12 samples the
nearest-rank p95 is the maximum.

### Allocation and page fault controls

Separate instrumented builds ran all six orders of the three engines
twice per projection after one excluded warm-up each. Each SDK process
also scanned a second time on the same handle. Compare the first scan
of each SDK version, using the median of each set of 12 observations.
The allocation counts cover Crystal GC malloc, malloc_atomic and realloc
requests, charging realloc at its new size. Boehm's allocation totals
provide a second check. Native counters cover selected ClickHouse
Allocator, AllocatorWithMemoryTracking and AlignedBuffer sites on the
scan thread. The boundaries differ and neither measures resident memory.

| Projection | SDK requested bytes change | EPYC minor faults | Graviton5 minor faults | M2 Max minor faults |
| --- | ---: | ---: | ---: | ---: |
| MTA | −18.5% | 645.5 → 593 | 11 → 245.5 | 179 → 170.5 |
| MusicBrainz | −21.0% | 1121.5 → 1118.5 | 1130 → 1118 | 74.5 → 70.5 |
| GEOROC | −2.7% | 714.5 → 714 | 932.5 → 388 | 366 → 365 |
| ChEMBL | −3.9% | 744 → 742 | 761 → 745.5 | 279 → 274 |

Requested bytes fell in all 12 cases, with a median reduction of 11.2%.
Request counts fell by a median of 6.7%. The per-projection change above
is the median across hosts. Across one scan of each projection on one
host the baseline copied 1,611,424 key bytes and 262,144 length bytes
at final frame assembly. The candidate copied zero bytes at those
sites. Both versions adopted every payload byte in these fixtures.
The accounting checks each stream against its expected decoded size.

Of 144 measured first scans, 103 had a GC event before and 75 after
the change. Summed collection time fell from 65.72 to 47.99 ms. Of the
144 second scans, 55 had a collection in each version and summed time
rose from 30.90 to 33.54 ms. On EPYC MTA the first scan went from
12 of 12 with GC to zero, while the second went from four to 12.
The median of the two scan times added within each diagnostic trial
was 5.849 ms before and 5.850 ms after. First-scan gains can move work
to the following scan.

Process getrusage recorded zero major faults during the checked scans.
Minor faults fell in 11 of 12 first-scan comparisons. The Graviton5 MTA
increase persisted on the second scan (11.5 to 190.5). The job reached
its 320 MiB memory limit with no swap allowance and no OOM kills.
Pages were 4 KiB on Linux and 16 KiB on macOS. Fault counts alone
cannot distinguish allocator, mapping and cache effects or exclude
read I/O. The SDK comparison interval was longer in all 12 cases.
Subtracting that interval per trial still left the SDK behind in all 12.

The SDK part trees matched byte for byte. Official ClickHouse
27.1.1.2425 checked retained copies with `CHECK TABLE` and ordered
RowBinary. Exercise both complete and split frames, mutation across
mark boundaries, retained writable windows and GC with the following
command.

```sh
crystal spec --release -Dcrystal_click_test_failpoints spec/wide_direct_scan_spec.cr spec/wide_full_scan_frames_spec.cr spec/wide_string_view_spec.cr
```

Remeasure after changes to frame shapes, checksum mode, consumer,
fixtures, compiler, allocator, host load or memory limits.

## Retained reads and packed String equality

This study uses the SDK at `7de02a5` as a control and the same new
retained-column harness for both SDK trees. The primary condition uses
four parts, no concurrent readers during merge and ClickHouse's own
inputs. The output read follows the merge on a warm host. Each case has
one excluded warm-up and 12 measured rounds. The four arms are the
control SDK, the updated SDK, native ClickHouse 27.1 and native ClickHouse
merging copies of the SDK inputs. Every arm occupies each position three
times and precedes every other arm six times. Both native arms read their
own merged output. The SDK retains SizeChecked mode. C++ uses synchronous
pread with checksums and no supplied MarkCache or uncompressed cache.

Each cell gives full read p50 in milliseconds as SDK / ClickHouse, followed
by the median paired **row / batch equality** speedup on the two SDK arms.
The clocks are separate. The read times exclude the mandatory row oracle
on all arms. Speedups above one apply only to comparing two already packed,
equal String columns. They include comparing boundaries and payloads.
The two SDKs use the same read path.

| Projection | EPYC, Linux x86-64 | Graviton5, Linux ARM64 | M2 Max, macOS ARM64 |
| --- | ---: | ---: | ---: |
| MTA | 2.493 / 1.104 · 4.57× | 1.137 / 0.617 · 7.00× | 2.608 / 1.028 · 10.33× |
| MusicBrainz | 4.959 / 1.430 · 5.19× | 2.881 / 1.227 · 8.49× | 3.602 / 1.027 · 18.37× |
| GEOROC | 7.342 / 5.364 · 1.14× | 4.717 / 3.343 · 1.78× | 5.386 / 2.654 · 1.56× |
| ChEMBL | 3.672 / 2.458 · 1.20× | 2.005 / 1.070 · 1.59× | 2.323 / 1.381 · 1.54× |

Batch equality won 142 of 144 pairs. Average payloads were 17.38 bytes
on MTA and 10.72 on MusicBrainz, versus 291.96 on GEOROC and 358.81 on
ChEMBL. This pattern is consistent with removing per-row overhead. The
test changes both the number of payload comparisons and the offset loop.
It cannot attribute the whole gain to SIMD or predict early exits on
unequal data. The measured EPYC executable uses SSE2 psubd, pxor and por.
The M2 Max executable and the Linux ARM64 object use NEON sub, eor and orr.

For the primary read, the median of the twelve case medians of paired
SDK / native elapsed times was 1.96×, ranging from 1.34× to 3.53×.
ClickHouse led all twelve cases and won 142 of 144 pairs. It also led
all twelve cases after merging SDK inputs. The corresponding median
updated / control SDK time was 0.989×. Small variations between the
two SDK scans cannot be credited to the separately timed equality call.
With two key readers during merge, stopped before reading the output,
batch equality won 140 of 144 pairs and ClickHouse won 141 of 144 full
reads on its own parts. These results describe the four projections.

A full repeat on the same M2 Max followed a high MTA p95. The original
observations remain in the table. With no concurrent readers during merge,
MTA SDK read p95 went from 10.605 to 10.320 ms and C++ p95 from 5.030
to 1.274 ms. Empirical p95 is the maximum of 12 samples. Shared host load
limits tail comparisons. In the repeat, the MusicBrainz equality speedup
was 14.69× and ChEMBL was 1.24×. The read and equality rankings held
for all four projections. The Graviton5 job reached its 320 MiB cgroup
limit with zero swap allowance and no OOM kills.

All runs checked the retained keys and bytes in order. Official ClickHouse
27.1.1.2425 independently checked retained copies with `CHECK TABLE` and
ordered RowBinary. Measured file trees and sizes matched those copies.
Two fault-injection builds changed the last retained MTA key after the
read clock. Both SDK and native probes rejected the run without printing
a sample. Run the boundary suite with the following command.

```sh
crystal spec --release spec/wide_string_batch_spec.cr spec/wide_string_batch_guard_spec.cr
```

Repeat the comparison when the compiler, CPU target, allocator, fixtures,
checksum settings, batching or timer boundaries change.

## SIMD String lengths and offsets

The control is CrystalClick `eb02c12`. Compile the same
`benchmarks/mergetree_merge.cr` against both trees with
`--release -Dwide_string_view -Dwide_compare_probe -Dwide_batch_compare`.
Use the pinned ClickHouse 27.1 source above. Each case starts with four
parts, one excluded warmup and 12 balanced rounds. The primary condition
has zero readers during merge. The read retains the merged UInt64 and
String columns. The exact key and binary String check consumes that same
output after the clock stops on every arm. SDK batch comparison is timed
separately. Table attachment and SDK table reopening precede the clock.
The SDK uses SizeChecked mode. The native probe builds a fresh reader with
synchronous pread and checksums, without a supplied MarkCache or uncompressed
cache. This is a warm post-merge read on small projections.

Each cell gives **new SDK / native ClickHouse p50 in ms**, then the median
of the 12 paired **previous SDK time / new SDK time** ratios. A ratio
above one favors the new SDK. Paired medians can disagree with ratios of
marginal medians. ClickHouse uses its own input and output parts here.

| Projection | EPYC, Linux x86-64 | Graviton5, Linux ARM64 | M2 Max, macOS ARM64 |
| --- | ---: | ---: | ---: |
| MTA | 2.399 / 1.119 · 1.029× | 1.213 / 0.599 · 1.060× | 2.054 / 0.666 · 0.924× |
| MusicBrainz | 4.745 / 1.568 · 1.065× | 2.788 / 1.264 · 1.081× | 3.281 / 0.965 · 1.052× |
| GEOROC | 7.137 / 5.426 · 0.981× | 4.748 / 3.335 · 1.003× | 5.319 / 2.494 · 1.049× |
| ChEMBL | 3.577 / 2.464 · 1.025× | 2.140 / 0.992 · 1.001× | 2.305 / 1.306 · 1.008× |

The updated SDK led the previous one in 97 of 144 rounds and 10 of 12
case medians. The median of those case ratios was 1.027×. MusicBrainz
had the clearest gain across hosts. The M2 Max repeat used the same
binaries and files. Its ratios were 1.048×, 1.083×, 0.978× and 1.004×
in table order. MTA and GEOROC reversed direction. Keep the original
run and repeat separate. The apparent EPYC GEOROC slowdown also warrants
caution, with five of twelve rounds favoring the new SDK.

ClickHouse won 141 of 144 paired full reads and all 12 cases. The median
of the case medians of paired new SDK / native time was 2.10×, with a
range of 1.33–3.45×. When ClickHouse merged SDK inputs and read its own
output it won 143 of 144 pairs. With two key readers during merge, stopped
before the output read, the SDK change won 79 of 144 pairs at a median
case ratio of 1.004×. Native ClickHouse on its own parts won 143 of 144.
The Graviton5 job reached its 320 MiB memory limit without swap or OOM
kills. Host load and the short intervals limit interpretation of small
differences. Nearest-rank p95 is the maximum of 12 observations.

### In-memory control

Prepare sorted split marks of up to 8,192 rows, then time
`PackedStringMark.read` with an existing payload. Include allocation of
the ends and consumption of the last view length per mark. Check all
boundaries and bytes outside the clock. The second control walks every
view and consumes its length. Neither includes disk I/O, decompression
or payload copying. Alternate the previous and new executables in the
order ABBA BAAB, with five observations of at least six million rows per
process and mode. The table gives previous / new median ns per row for
the first control, using 20 observations per variant.

| Projection | EPYC | Graviton5 | M2 Max |
| --- | ---: | ---: | ---: |
| MTA | 3.54× | 3.00× | 1.23× |
| MusicBrainz | 4.33× | 3.39× | 2.31× |
| GEOROC | 4.88× | 3.47× | 4.25× |
| ChEMBL | 5.29× | 3.76× | 5.75× |

The median of the 12 decoder ratios was 3.65×. With every view visited
the range was 1.19–2.24×. These controls isolate the SDK change and
do not measure a ClickHouse decoder. Disassembly showed SSE2 on EPYC
and NEON on both ARM targets. The Linux ARM64 excerpt came from the
object before native linking.

Official ClickHouse 27.1.1.2425 checked retained copies with `CHECK TABLE`
and ordered RowBinary. Physical inventories from the measurements matched
the checked copies. Both SDKs produced identical files. In a throwaway
build, ignoring the high-bit reduction caused two tests to fail. Exercise
input and output guard pages, full-width lengths, scalar fallback, exact
error order and aggregate limits with the following command.

```sh
crystal spec --release spec/wide_string_lengths_simd_spec.cr spec/wide_string_prefix_kernel_spec.cr
```

Repeat the measurements when changing compiler flags, processor target,
allocator, clocks, fixture contents, validation policy or reader lifetime.

## LZ4 on short matches in public String columns

The baseline is `6be56be`. Use the same `mergetree_merge.cr` harness
and release flags in both builds. Use the reference and public projections
above. The new encoder emits a short sequence with a fixed 16-byte copy
only when both slices have room. It advances the checksum boundary by
the actual sequence length. The disjoint decoder handles short literal
runs and a single length extension together. It validates each distance
against the logical output prefix, including the first eight bytes of a
paired match when checking the second. Continued lengths still take the
checked loop. The public exact and ordinary padded decoders are unchanged.

For an isolated control, keep the **baseline** merged String payload files.
Copy each `d6b6b392fd49dc78be23ac29482f718f.bin` from `all_1_4_1`
to `streams/<table>-sdk.bin` or `streams/<table>-cpp.bin` according to its
writer. Compile the same control in both environments. The output uses
one CSV row per observation. A fixed stream hash in both arms is required.

```bash
export CRYSTAL_PATH="$PWD/src:$(crystal env CRYSTAL_PATH)"
flags=(--release -Dwide_string_view -Dwide_compare_probe -Dwide_batch_compare)
crystal build "${flags[@]}" benchmarks/mergetree_merge.cr -o runs/merge
crystal build "${flags[@]}" benchmarks/wide_lz4_codec.cr -o runs/codec
runs/codec new 3 8000000 streams/*-sdk.bin streams/*-cpp.bin
crystal spec --release spec/{lz4,lz4_fast_decode,lz4_wide_fast_path,wide_lz4_guard,wide_lz4_encoding,wide_lz4_density,wide_lz4_variable_records,wide_lz4_numeric_packing}_spec.cr
```

Alternate the two executables in ABBA BAAB order. Each process checks the
source frame checksum and reference output, warms up both paths, and takes
three samples of at least eight million raw bytes per stream and operation.
Divide baseline p50 by candidate p50. Decoding times the payload kernel
with preallocated, disjoint padded buffers. Encoding uses the production
record encoder, a reusable workspace, and includes frame construction and
CityHash. The extra C++ streams probe sensitivity to a different block
layout. Both codec binaries are CrystalClick. Only the whole-part tests
below include native ClickHouse execution.

Use 12 balanced rounds per platform and fixture after a separate warmup.
Each round starts four fresh processes in varying order. The previous SDK,
new SDK and ClickHouse each write four parts, merge them and read the
result. A fourth process runs ClickHouse on the new SDK's four inputs,
then reads its own merged output. This control has no write interval.
Use zero background readers. The scan retains both columns and the
independent row oracle checks the same retained buffers after timing.
Report medians of within-round speed ratios, giving each of the 12
platform/fixture combinations equal weight. A ratio above one favors
the new SDK. The nearest-rank p95 is the maximum of twelve observations.

### Measured speed ratios

The first two columns replay the SDK String streams. The next three
compare whole operations with the previous SDK, the last three with
ClickHouse 27.1 on its own parts. Each whole-operation ratio is
reference time divided by new SDK time. The native reader starts from
an attached part. SDK catalog checks and staged merge readback remain
enabled. The table describes these specific workflows on small parts.

| Processor | Projection | Encode | Decode | Read / SDK | Write / SDK | Merge / SDK | Read / CH | Write / CH | Merge / CH |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| EPYC | MTA | 1.324× | 1.213× | 0.990× | 1.040× | 1.055× | 0.449× | 0.300× | 0.618× |
| EPYC | MusicBrainz | 1.311× | 1.722× | 1.014× | 1.075× | 1.159× | 0.334× | 0.284× | 0.572× |
| EPYC | GEOROC | 1.295× | 1.824× | 1.312× | 1.142× | 1.241× | 0.944× | 0.293× | 0.477× |
| EPYC | ChEMBL | 1.317× | 1.981× | 1.311× | 1.126× | 1.195× | 0.872× | 0.320× | 0.431× |
| Graviton5 | MTA | 1.333× | 1.085× | 1.044× | 1.040× | 1.061× | 0.581× | 0.402× | 0.719× |
| Graviton5 | MusicBrainz | 1.298× | 1.406× | 1.079× | 1.087× | 1.122× | 0.457× | 0.322× | 0.591× |
| Graviton5 | GEOROC | 1.270× | 1.549× | 1.320× | 1.141× | 1.211× | 0.923× | 0.347× | 0.464× |
| Graviton5 | ChEMBL | 1.307× | 1.521× | 1.317× | 1.139× | 1.220× | 0.696× | 0.387× | 0.458× |
| M2 Max | MTA | 1.252× | 1.043× | 0.978× | 1.021× | 1.044× | 0.398× | 0.277× | 0.478× |
| M2 Max | MusicBrainz | 1.377× | 1.370× | 1.054× | 1.002× | 1.097× | 0.302× | 0.255× | 0.405× |
| M2 Max | GEOROC | 1.358× | 1.547× | 1.281× | 1.121× | 1.241× | 0.644× | 0.309× | 0.414× |
| M2 Max | ChEMBL | 1.389× | 1.529× | 1.302× | 1.081× | 1.198× | 0.772× | 0.340× | 0.411× |

The median across 12 cases was 1.314× for encoding and 1.525× for
decoding. On the ClickHouse-produced String streams the same SDK tests
gave 1.321× and 1.539×. For the whole operations the new SDK beat the
previous SDK in 112/144 paired reads, 128/144 writes and 141/144 merges.
The median speeds were 1.180×, 1.084× and 1.177×. Native ClickHouse
was faster in every case by median time ratio.

| Projection | SDK merged bytes | ClickHouse merged bytes | SDK space saved |
| --- | ---: | ---: | ---: |
| MTA | 308,351 | 316,836 | 2.68% |
| MusicBrainz | 1,044,475 | 1,085,267 | 3.76% |
| GEOROC | 2,996,363 | 3,357,945 | 10.77% |
| ChEMBL | 1,428,722 | 1,581,530 | 9.66% |

These are whole directory sizes. Both SDK builds produced identical
files, including metadata, on all three machines. Official ClickHouse
27.1.1.2425 checked 40 retained parts on macOS with `CHECK TABLE`
and exact ordered RowBinary. The measured inventories matched those
copies. All three release builds passed 76 focused tests including
inaccessible guard pages. The macOS differential control used 8,000
liblz4 blocks and 96,000 variations. Results or errors agreed with the
previous decoder. liblz4 decoded 1,049 generated frames per build with
identical aggregate encoded hashes.

The Mac and Graviton5 hosts were shared. The Graviton5 group reached
its 320 MiB limit with no group swap use or OOM kills. An additional
12-round Mac run changed the MTA read ratio from 0.978× to 1.060×.
The GEOROC and ChEMBL repeats measured 1.267× and 1.281×. The table
keeps the first run for each platform. Small differences are inconclusive.
Recheck after changing the compiler, allocator, CPU, block layout,
fixtures, reader lifetime or validation policy.

## Read-only staged strings and insert generations

The previous SDK at `2cfe515` allocated a String for each staged value
and fully admitted six prior parts over four consecutive inserts. The
updated SDK compares each decoded value through `ReadOnlyString` and
fully admits three prior parts when they fit the generation cache.
See [catalog validation](../docs/mergetree-wide-merge.md#reusing-an-admitted-catalog-generation)
for the checks that still run on every insert.

Each observation sums four inserts into a fresh local table without
readers. Both SDK builds used Crystal 1.22.3 with `--release`,
`-Dwide_string_view`, `-Dwide_compare_probe` and `-Dwide_batch_compare`.
The C++ control used the unprofiled ClickHouse 27.1 Release build at
`5990dbac`. All probes executed natively. Input sorting and block
preparation were outside the timers. The SDK included catalog validation,
staged readback and publication. C++ included temporary part writing,
finalization, commit, publication, transaction commit and prewarming.
The workflows perform different internal checks.

After one excluded warmup per binary, each of the six possible orders
ran twice per machine and dataset in fresh processes. The three times
are separate p50s in milliseconds. Time saved is the median of
`100 × (1 − updated / previous)` across paired rounds. The final column
uses **updated time divided by ClickHouse time** for each pair and then
takes the median. Values above one favor ClickHouse.

| Machine | Projection | Previous ms | Updated ms | CH ms | Time saved | Updated / CH |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 26.72 | 22.33 | 7.49 | 15.8% | 3.008× |
| M2 Max | MusicBrainz | 37.70 | 28.46 | 10.02 | 20.1% | 2.913× |
| M2 Max | GEOROC | 53.28 | 44.78 | 16.99 | 15.8% | 2.616× |
| M2 Max | ChEMBL | 34.54 | 27.93 | 12.62 | 17.7% | 2.270× |
| Graviton5 | MTA | 10.25 | 8.54 | 4.24 | 16.6% | 2.004× |
| Graviton5 | MusicBrainz | 20.77 | 16.02 | 6.87 | 23.0% | 2.346× |
| Graviton5 | GEOROC | 38.88 | 31.86 | 13.49 | 18.0% | 2.342× |
| Graviton5 | ChEMBL | 20.68 | 16.86 | 7.95 | 18.1% | 2.117× |
| EPYC | MTA | 19.24 | 14.59 | 5.83 | 24.2% | 2.520× |
| EPYC | MusicBrainz | 31.62 | 24.09 | 9.03 | 24.1% | 2.691× |
| EPYC | GEOROC | 58.36 | 45.46 | 17.01 | 22.3% | 2.671× |
| EPYC | ChEMBL | 32.15 | 25.59 | 10.24 | 19.9% | 2.492× |

The updated SDK won 140 of 144 individual rounds against the previous
build and 0 against ClickHouse. In the first series it saved time in
all twelve cases by paired median. ClickHouse was faster in all twelve.
This does not establish better tail latency. On the Mac the updated MTA
and GEOROC maxima rose. Nearest-rank p95 is the maximum of twelve.

Two supplementary M2 Max experiments tested the previous SDK, each
change alone and both together in twelve balanced orders per dataset.
In the repeat, staged views alone saved 10.8–16.4% and enabling reuse
on top of views saved another 4.0–8.0% by paired median. The isolated
cache effect was small and variable. In the noisier first ChEMBL series,
the updated build won nine pairs despite its higher unpaired p50.
Do not add the individual effects or transfer them to other machines.

The Mac and Graviton5 hosts were shared. The first Graviton5 group
included linking and tests and reached its 320 MiB limit with zero swap
and no OOM kills. A separate group running the same binaries peaked at
220.35 MiB with no limit events. Savings ranged from 15.7% to 21.2%
in that repeat and from 16.1% to 22.9% in a second Mac run. The latter
won one individual pair against ClickHouse. The table keeps the first
complete series per machine.

Every run reproduced its expected part trees and checked the merged
rows after timing. The SDK files were byte-identical across both
versions. Official ClickHouse 27.1.1.2425 on macOS verified 40 retained
parts with `CHECK TABLE` and exact ordered RowBinary. These findings
cover the four small projections above. Recheck after changing the
writer, validators, fixtures, build, storage or host conditions.

## Physical streams and paired staged readback

Compare the previous SDK `0e62d03`, the physical stream changes and
ClickHouse 27.1 `5990dbacadd0` in release builds. The SDK reuses an
owned key buffer, builds nested T64 in one allocation, rejects LZ4 misses
by a short tag and verifies staged keys and split strings in one paired
scan. The changes were measured together.

Each cell in the three time columns is the p50 in milliseconds for four
sorted inserts into a fresh local table with no readers. The projections
and timer boundaries are the same as in the preceding study. Each writer
had one excluded warmup per projection. Twelve paired rounds covered all
six launch orders twice. Saving is the median of `100 × (1 − new / old)`
within rounds. The final column is the median of paired time ratios.
A ratio above one favors ClickHouse.

| Host | Projection | Previous | Updated | ClickHouse | Saving | Updated / CH |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 21.28 | 20.75 | 7.04 | 3.3% | 3.097× |
| M2 Max | MusicBrainz | 32.03 | 29.30 | 11.53 | 5.8% | 2.642× |
| M2 Max | GEOROC | 45.05 | 41.13 | 17.09 | 10.5% | 2.384× |
| M2 Max | ChEMBL | 32.54 | 27.70 | 11.75 | 10.1% | 2.338× |
| Graviton5 | MTA | 8.37 | 7.99 | 4.20 | 5.3% | 1.906× |
| Graviton5 | MusicBrainz | 16.07 | 12.39 | 6.84 | 23.6% | 1.793× |
| Graviton5 | GEOROC | 33.16 | 27.50 | 13.59 | 16.5% | 2.012× |
| Graviton5 | ChEMBL | 17.40 | 14.96 | 7.99 | 13.5% | 1.887× |
| EPYC | MTA | 14.52 | 14.10 | 5.77 | 3.0% | 2.433× |
| EPYC | MusicBrainz | 24.10 | 21.23 | 8.88 | 11.6% | 2.390× |
| EPYC | GEOROC | 45.55 | 39.82 | 17.01 | 12.5% | 2.341× |
| EPYC | ChEMBL | 25.58 | 23.54 | 10.26 | 7.8% | 2.300× |

The updated SDK won 130 of 144 pairs against the previous SDK and one
against ClickHouse. The latter was a Mac MTA round with a 59.99 ms C++
sample. The SDK saved time by paired median in all twelve cases and
ClickHouse led all twelve. The smallest Mac effect, MTA, won only seven
of twelve pairs. Keep the first complete series on each host. Separate
repeats on the shared ARM hosts saved 3.3–11.7% on M2 Max and 4.6–25.0%
on Graviton5. Graviton5 timing ran separately from builds and specs
under a 320 MiB limit with no swap, limit events or OOM kills.

Nearest-rank p95 is the maximum of twelve. Graviton5 ChEMBL rose from
21.96 to 26.66 ms, then fell from 20.99 to 18.23 ms in the repeat.
These data do not establish a general tail latency improvement.

Every SDK part file matched the previous version byte for byte. Each
process checked the merged rows after timing. Official ClickHouse
27.1.1.2425 on macOS checked 40 retained parts with `CHECK TABLE` and
exact ordered RowBinary. A separate codec comparison matched 2,790
records, including all T64 widths and the 4 MiB LZ4 boundary. Run
`crystal spec -Dcrystal_click_test_failpoints spec/wide_staged_streams_spec.cr spec/wide_lz4_density_spec.cr`
to exercise final-frame substitution, short marks and LZ4 collisions.
Recheck after changing the writer, validator, fixtures, build or host.
This comparison covers only these small local UInt64/String projections.

## WidePart write profiles and LZ4 match extension

Measure four sorted inserts on one fresh local table per projection,
without readers. Use the same four frozen UInt64/String projections as
above. Compare CrystalClick `f5cffaa`, the revised LZ4 matcher and native
ClickHouse 27.1 `5990dbacadd0`. Fixture preparation, sorting, typed input
construction and C++ block construction precede the timer. The subsequent
merge and row check are outside it. These are small local writes. These
times do not predict SQL ingestion, large parts or remote storage.

### Where the time went

The baseline profiling run interleaved ordinary and instrumented binaries
of both engines in fresh processes. Each projection had one excluded
warmup and twelve measured rounds covering all even permutations of the
four arms. Each entry below is the sum in ms of the four projection
medians for that clock. Independent medians need not add up.

| Host | SDK total | Frames | Of which String values | Catalog | Staged recheck | CH total | writeTempPart | CH LZ4 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 103.53 | 30.16 | 26.90 | 22.83 | 21.31 | 42.17 | 37.39 | 18.44 |
| Graviton5 | 62.02 | 28.35 | 26.14 | 7.55 | 14.61 | 32.95 | 31.88 | 19.02 |
| EPYC | 97.04 | 41.28 | 37.04 | 16.39 | 21.91 | 41.83 | 40.38 | 23.04 |

SDK frame encoding was the largest individual phase across the suite
on each machine. It includes numeric T64 choices, frame checksums and
assembly. String values accounted for 89–92% of this interval. GEOROC
and ChEMBL spent most time here on every host. Catalog checks or staged
revalidation led on MTA and on two of three MusicBrainz runs. Catalog
work includes two scans per insert and checks of 0, 1, 2 and 3 live parts.
On M2 Max the catalog and recheck together took more time than encoding.
The timed SDK operation also covers input checks, packing, stream hashes,
metadata, I/O, exclusive rename and the publication marker. The residual
includes setup and stream I/O. Each sample reconciles to its outer clock.

ClickHouse spends most of the interval in `writeTempPart`. The outer
clock also covers finalization, storage commit, publication, transaction
commit and cache prewarming. The C++ LZ4 timer measures just the codec.
Nested C++ clocks can overlap and accumulate across finalizer threads.
Subtracting the two encoding intervals cannot isolate the cost of safety.
Over 24 engine and projection comparisons the ratio of instrumented to
ordinary p50 ranged from 0.968 to 1.028. Use separate uninstrumented runs
to evaluate end-to-end time.

### Changing the matcher

The previous matcher could attempt a 256-byte comparison after only
one extra matching word. The revised matcher checks four additional
words before calling the long path. The first unequal chunk still gets
an exact word and byte scan. No validation moved outside the write.

The frame measurements below use twelve alternating, instrumented
baseline and candidate pairs per projection. Full writes use the first
complete, uninstrumented three-engine series per host. Each writer had
one excluded warmup per projection and twelve fresh-process rounds with
all six launch orders twice. Times are sums of four medians in ms.
Saving here is one minus the ratio of the sums.

| Host | Frames before → after | Frame saving | Full write before → after | Full saving | CH full write |
| --- | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 31.907 → 30.353 | 4.87% | 109.477 → 110.734 | -1.15% | 44.455 |
| Graviton5 | 28.944 → 27.565 | 4.76% | 61.523 → 60.067 | 2.37% | 32.286 |
| EPYC | 41.845 → 40.730 | 2.66% | 98.968 → 97.707 | 1.27% | 42.000 |

Per-projection times below are uninstrumented p50 in ms. Paired saving
is the median of `100 × (1 − updated / previous)` across matched rounds.
The last column is the median paired ratio. Values above one favor
ClickHouse. These statistics can differ from a ratio of medians.

| Host | Projection | Previous | Updated | ClickHouse | Paired saving | Updated / CH |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 19.062 | 19.534 | 6.843 | -4.01% | 2.877× |
| M2 Max | MusicBrainz | 24.583 | 25.110 | 9.343 | -3.48% | 2.685× |
| M2 Max | GEOROC | 40.070 | 40.361 | 16.869 | -0.22% | 2.331× |
| M2 Max | ChEMBL | 25.764 | 25.728 | 11.400 | -0.05% | 2.210× |
| Graviton5 | MTA | 7.889 | 7.693 | 4.183 | 2.69% | 1.847× |
| Graviton5 | MusicBrainz | 11.964 | 11.946 | 6.812 | 0.54% | 1.740× |
| Graviton5 | GEOROC | 26.748 | 25.849 | 13.395 | 3.39% | 1.932× |
| Graviton5 | ChEMBL | 14.921 | 14.578 | 7.895 | 2.11% | 1.846× |
| EPYC | MTA | 14.124 | 13.852 | 5.824 | 1.22% | 2.374× |
| EPYC | MusicBrainz | 21.099 | 21.198 | 8.939 | 0.42% | 2.351× |
| EPYC | GEOROC | 40.172 | 39.281 | 16.992 | 2.07% | 2.315× |
| EPYC | ChEMBL | 23.573 | 23.375 | 10.245 | 1.10% | 2.273× |

The updated SDK won 94 of 144 primary pairs against the previous SDK
and zero against ClickHouse. The two Linux hosts each contributed
38 wins out of 48 against the baseline. On EPYC the suite saved 0.84%
in a separate repeat. MusicBrainz reversed to a small loss. Graviton5
repeats saved 2.58% and 2.15%. The longer Graviton5 timing group reached
its 320 MiB cgroup limit with 307 max events and no OOM. The third
series ran separately with no max or OOM events. Swap was disabled
inside each group.

Both ARM hosts were shared. The Mac suite was 0.26% slower on the
second run and 1.16% faster on the third. A Mac-only check excluded
ClickHouse and randomized all six orders of two byte-identical controls
and the update in each of six blocks. The update beat the mean of
the controls in 21, 18, 28 and 24 of 36 rounds for MTA, MusicBrainz,
GEOROC and ChEMBL respectively. The full-write effect on Mac remains
inconclusive. Nearest-rank p95 is the maximum of twelve. Mac GEOROC
rose from 44.73 to 104.13 ms in the primary run. No general tail
improvement is established.

All SDK input and merged part trees matched byte for byte. Official
ClickHouse 27.1.1.2425 on macOS checked 40 retained parts with
`CHECK TABLE` and exact ordered RowBinary. Separate codec runs matched
2,790 size and digest records. Run
`crystal spec -Dcrystal_click_test_failpoints spec/wide_lz4_density_spec.cr spec/wide_staged_streams_spec.cr`
for exact match boundaries, collisions and changed staged streams.
Refresh these observations after changing the writer, checks, inputs,
compiler, storage or host conditions.

## Catalog admission and staged String verification

Compare the previous SDK at `f156ac5`, the update and the native
ClickHouse 27.1 C++ writer at `5990dbac`. The four frozen UInt64/String
projections above contain 49,512 MTA, 120,212 MusicBrainz, 23,512 GEOROC
and 8,192 ChEMBL rows. Each time covers four inserts on a fresh table
with 8,192 rows per mark and no concurrent readers. Input preparation,
the subsequent merge and the independent output checks are outside
the insert clock. CrystalClick still includes catalog admission,
staged readback and publication. The two writers have different
validation and commit procedures.

Each uninstrumented series excludes one warmup per writer and projection.
Twelve rounds in fresh processes cover all six writer orders twice.
Run a separate series with the same binaries after the SDK phase study.
Both series are reported in order of execution. Host totals sum the
four projection medians in ms. The saving is one minus the ratio of
those sums.

| Host | Previous | Updated | ClickHouse | Saving | Repeat saving | Updated / CH |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 118.69 | 111.76 | 47.81 | 5.84% | 3.02% | 2.34× |
| Graviton 5 | 59.60 | 57.02 | 31.74 | 4.33% | 4.20% | 1.80× |
| EPYC | 97.77 | 92.44 | 42.03 | 5.45% | 4.74% | 2.20× |

The table below shows primary p50 in ms and the median of the paired
savings `100 × (1 − updated / previous)` for each series. The last column
is the primary median paired time ratio. A ratio above one favors
ClickHouse. Paired statistics can differ from ratios of medians.

| Host | Projection | Previous | Updated | ClickHouse | Paired saving | Repeat paired saving | Updated / CH |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 25.934 | 23.054 | 8.040 | +15.35% | -2.07% | 2.790× |
| M2 Max | MusicBrainz | 25.461 | 24.353 | 9.959 | +5.76% | +12.45% | 2.440× |
| M2 Max | GEOROC | 40.739 | 39.196 | 17.956 | +4.86% | +6.32% | 2.174× |
| M2 Max | ChEMBL | 26.552 | 25.152 | 11.852 | +5.37% | +4.89% | 2.115× |
| Graviton 5 | MTA | 7.694 | 7.204 | 4.155 | +7.19% | +7.58% | 1.721× |
| Graviton 5 | MusicBrainz | 11.774 | 11.320 | 6.610 | +2.99% | +3.91% | 1.719× |
| Graviton 5 | GEOROC | 25.703 | 24.922 | 13.173 | +2.72% | +2.71% | 1.891× |
| Graviton 5 | ChEMBL | 14.433 | 13.576 | 7.802 | +5.75% | +5.18% | 1.736× |
| EPYC | MTA | 13.962 | 12.146 | 5.811 | +12.63% | +11.53% | 2.089× |
| EPYC | MusicBrainz | 21.187 | 19.753 | 8.939 | +7.28% | +3.93% | 2.221× |
| EPYC | GEOROC | 39.129 | 38.200 | 17.073 | +2.57% | +2.64% | 2.246× |
| EPYC | ChEMBL | 23.489 | 22.338 | 10.204 | +4.44% | +4.26% | 2.193× |

The update beat the previous SDK in 129 of 144 primary rounds and
126 of 144 repeat rounds. It beat ClickHouse in zero primary rounds and
two repeat rounds, both on Mac. ClickHouse had the lowest p50 in every
case in both series. Mac MTA changed direction on repeat. Nearest-rank
p95 is the largest of twelve samples. For example, Mac GEOROC went
from 58.02 to 66.40 ms at p95 despite lower p50. These measurements
do not establish faster tails or predict large-part ingestion.

### Where the time changed

Separate instrumented SDK builds alternated for twelve pairs per case.
The catalog interval covers the four live inventories, including all
eight directory scans and six existing-part checks. Plain String and
ten fixed-width numeric types avoid eight specialized probes after the
selected declaration passes the same metadata checks. Recursive QBit
admission can reject names missing the required canonical spelling.
Each recheck still opens the staged data and compares every key, String
boundary and payload byte, including the final short mark.

Each cell is a sum of four p50 values in ms, previous → updated. Opens
include checksum metadata, both column readers and the primary index.
The remainder includes decoding, comparison and other checks. It is
computed within each sample. Medians of these components need not add
up to the median of the recheck.

| Host | Catalog | Full staged recheck | Opens | Recheck remainder | Instrumented total |
| --- | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 27.89 → 19.52 | 25.37 → 22.80 | 9.32 → 7.96 | 16.15 → 14.49 | 124.39 → 111.14 |
| Graviton 5 | 7.68 → 5.23 | 14.30 → 14.42 | 3.39 → 3.16 | 10.87 → 11.25 | 59.96 → 58.25 |
| EPYC | 16.52 → 12.89 | 21.95 → 21.94 | 7.11 → 6.69 | 14.85 → 15.24 | 96.44 → 91.80 |

Catalog time fell 30.03% on M2 Max, 31.91% on Graviton 5 and 22.01%
on EPYC. Opening staged files got cheaper in all twelve cases. The
full recheck fell 10.12% on Mac, rose 0.84% on Graviton 5 and was nearly
unchanged on EPYC (0.03% lower). The remainder rose 3.53% on Graviton 5
and 2.59% on EPYC. The Linux measurements do not establish a speedup
of the full recheck.

An isolated monotonic wall-clock test compared both loops on identical
predecoded marks. After one warmup, 24 alternating pairs each ran
twelve passes per loop. Median paired savings for MTA, MusicBrainz,
GEOROC and ChEMBL were 4.67%, 4.49%, 3.58% and 7.47% on Mac and
6.82%, 7.17%, 0.03% and 3.40% on Graviton 5. This excludes decompression
and file operations. There was no separate EPYC loop test.

Both ARM hosts were shared. Linux ARM64 used cross-compiled objects
linked and run on Graviton 5. Its link and spec group reached the
320 MiB limit with 305 max events. Each timing group had zero max
events. All groups had swap disabled and zero OOM events. Linux x86-64
used CPUs 8–16 on EPYC. The failpoint-enabled selections passed 355
examples each on Mac and EPYC and a smaller portable selection of 309
on Graviton 5. Another 52 dispatch examples and 30 release examples
passed on Mac.

All SDK input and merged part trees matched the baseline byte for byte.
Official ClickHouse 27.1.1.2425 on Mac checked 40 retained parts using
`CHECK TABLE` and ordered RowBinary. A changed T64 key frame with a
valid checksum, matching size, inode and mtime prevented publication
and left no staging residue. The checks retain the existing checksum
policy and immutable-part assumptions. Run
`crystal spec -Dcrystal_click_test_failpoints spec/wide_part_ordinary_dispatch_spec.cr spec/wide_staged_streams_spec.cr spec/wide_string_batch_guard_spec.cr`
for dispatch, boundary, byte-change and guard-page cases. Repeat the
comparison after changes to the writer, validation, fixtures, compiler,
storage or host conditions.

## WidePart decompression during staged readback

Compared with `dcfaf32`, the disjoint padded LZ4 loop now handles
15–269 literals with a single extension byte when both cursor margins
still fit after the run. The loop checks the match distance against
logical history. Longer extensions and tails retain the checked path.
A private intermediate for T64 + LZ4 can use the same loop if the
seven spare bytes fit the stage limit and Int32 slice size. The workspace
charges the whole allocation. A transferred frame stays independently
owned. Padded numeric readers also use this intermediate.

T64 specializes complete groups of eight UInt64 values with zero to
two whole byte columns and expands up to seven extra bit planes.
The extrema and final padding checks remain in place. Of 402,856 keys
and lengths in the four projections, 400,808 have 1–23 varying bits.
The measurements cover the combined changes. They do not isolate the
contribution of each code change.

### Insert time on the four frozen projections

The control, updated SDK and ClickHouse 27.1 C++ writer at `5990dbac`
ran in fresh processes, with one excluded warmup per writer and all six
orders twice. Each case writes four parts without concurrent readers.
The local UInt64/String data, 8,192-row marks and clock boundaries match
the catalog study above. Each host ran an uninstrumented primary series,
a separate instrumented SDK comparison, then an uninstrumented repeat
with the same binaries. Compare results within a host and series.

Host times in ms sum one p50 per projection. Savings use one minus the
ratio of the updated and previous sums. The last column divides the
updated sum by the ClickHouse sum. Both ratios use unrounded inputs.

| Host | Previous | Updated | ClickHouse | Saving | Repeat saving | Updated / CH |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 102.68 | 100.10 | 43.60 | 2.52% | 2.08% | 2.30× |
| Graviton 5 | 57.72 | 57.29 | 32.52 | 0.74% | 0.31% | 1.76× |
| EPYC | 93.41 | 92.80 | 42.23 | 0.65% | 0.59% | 2.20× |

Per projection, the three times are primary p50 in ms. The last three
columns use medians of matched round savings and ratios. These can
differ in sign from a comparison of the two independent medians.

| Host | Projection | Previous | Updated | ClickHouse | Paired saving | Repeat paired saving | Updated / CH |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 17.837 | 17.823 | 6.450 | -1.07% | +3.22% | 2.745× |
| M2 Max | MusicBrainz | 23.940 | 22.248 | 8.970 | +4.58% | +0.71% | 2.468× |
| M2 Max | GEOROC | 36.885 | 36.062 | 16.835 | +0.67% | +1.98% | 2.175× |
| M2 Max | ChEMBL | 24.023 | 23.967 | 11.341 | +1.48% | +2.21% | 2.106× |
| Graviton 5 | MTA | 7.145 | 7.131 | 4.170 | -0.14% | +0.51% | 1.716× |
| Graviton 5 | MusicBrainz | 11.494 | 11.514 | 6.915 | -2.54% | +1.28% | 1.701× |
| Graviton 5 | GEOROC | 24.938 | 24.853 | 13.359 | +1.19% | -0.60% | 1.866× |
| Graviton 5 | ChEMBL | 14.142 | 13.792 | 8.080 | +1.50% | +0.18% | 1.712× |
| EPYC | MTA | 12.436 | 12.036 | 5.842 | +3.54% | +0.20% | 2.043× |
| EPYC | MusicBrainz | 19.976 | 20.021 | 9.003 | +0.50% | +1.12% | 2.195× |
| EPYC | GEOROC | 38.367 | 38.222 | 17.092 | +0.81% | +0.15% | 2.223× |
| EPYC | ChEMBL | 22.630 | 22.518 | 10.298 | +0.31% | -0.07% | 2.194× |

The update beat the control in 87/144 primary and 90/144 repeat rounds.
ClickHouse won every matched round against the update in both series.
The updated SDK had a lower p50 in 10/12 primary and 9/12 repeat cases.
The Linux differences are small and several paired savings changed sign.
Nearest-rank p95 is the maximum of twelve. On Graviton MusicBrainz it
rose from 12.80 to 17.47 ms in the primary series. On Mac ChEMBL it rose
from 25.13 to 32.28 ms in the repeat. This study makes no claim about
tail latency, full SQL ingestion, concurrent loads or large parts.

### Staged decoder profiles

Separate instrumented SDK builds alternated the starting writer in
twelve pairs per projection after a warmup. The figures sum four
projection medians in ms, previous → updated. The combined decoder
interval adds the inner LZ4 and T64 loops in each sample before taking
medians. It excludes allocation and includes both stages of each
chained frame. The outer recheck includes opening, decoding, comparison
and validation. Nested medians need not sum to their parent.

| Host | LZ4 | T64 | Both | Decoder saving | Full recheck |
| --- | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 4.66 → 4.06 | 0.82 → 0.78 | 5.48 → 4.84 | 11.67% | 21.78 → 21.81 |
| Graviton 5 | 3.92 → 3.74 | 0.65 → 0.60 | 4.60 → 4.35 | 5.30% | 14.24 → 14.13 |
| EPYC | 4.38 → 4.28 | 1.21 → 1.05 | 5.60 → 5.34 | 4.59% | 22.63 → 22.22 |

The physical inventory across all four inputs per projection gave
32 LZ4, 61 T64 + LZ4 and 3 T64 frames. Each profile agreed on call and
byte counts, including 48 lookahead hits requiring an exact match of
the encoded frame. Reuse was excluded from the decoder timers.
The two loops accounted for only 5–8% of baseline instrumented writes.
On EPYC the combined decoder time increased on GEOROC and ChEMBL.
On Graviton the wider key-frame interval for MusicBrainz, including
allocation and snapshots, rose from 0.43 to 0.69 ms. The full Mac recheck
was flat and its instrumented write went from 103.69 to 104.70 ms.
Only the uninstrumented series supports the end-to-end comparison.
It cannot attribute the entire observed difference to decoder savings.

In the updated profiles the String payload encoder took 26.25 ms on
M2 Max, 24.63 ms on Graviton and 36.10 ms on EPYC. These are about
25%, 43% and 39% of instrumented insert time respectively. The interval
includes construction of the LZ4 frame and its checksum. It is a useful
target for a separate study.

### Controls and limits

All SDK part trees matched the control byte for byte. Official ClickHouse
27.1.1.2425 on Mac checked 40 retained parts and reproduced their ordered
RowBinary. The SDK still reopens staged files, checks types and sizes
and compares keys, string boundaries and payloads. It does not rehash
every staged frame. Replacing a lookahead key frame with a different
valid frame of the same size, inode and mtime prevented publication
and left no staging residue.

Run the following focused selection in debug and release modes.

```sh
crystal spec --release -Dcrystal_click_test_failpoints \
  spec/lz4_long_literal_fast_path_spec.cr spec/wide_lz4_guard_spec.cr \
  spec/wide_t64_compatibility_spec.cr spec/wide_staged_streams_spec.cr
```

Selected debug runs passed 363 examples on Mac and EPYC and 317 on
Graviton. The Mac release selection passed 55. One earlier Mac run
raised the thread-identity guard in `wide_catalog_live_spec.cr` before
a second scan. Two subsequent 363-example runs and 30 focused processes
per revision passed. The cause remains unresolved. The Mac and Graviton
were shared. Graviton used native execution in 320 MiB scopes without
swap. EPYC measurements used CPUs 8–16. Remeasure after changing the
codecs, validation policy, compiler, fixture geometry or host conditions.

## WidePart String encoding and insert time

The baseline is `f241c86`. The update keeps the order of all LZ4
probes. It borrows a fixed, bounds-checked slice of the cleared position
table for one encode. The high ten bits of a short-word entry hold its
tag. XOR cancels equal tags. A mismatch leaves a bit above the 22-bit
offset. The empty entry retains all 22 offset bits, beyond the final
probe even at the 4 MiB input cap. An unsigned comparison rejects both.
Distances and the actual bytes are still checked, including on collisions.

The short emitter now accepts a single match extension for lengths
19 through 273. The largest sequence takes 18 bytes with 14 literals,
including the token, distance and extension. The speculative copy needs
16 readable source bytes and writes at most through destination byte 16,
counting from zero. The extension can reach byte 17. A shorter buffer,
a longer match or 15 or more literals uses the exact path. Only the
logical sequence advances the cursor. The shared code also handles
numeric and nested frames. These timings cover the combined change.

### Insertion results

Two separate uninstrumented series used the same binaries on each
host. Each included one excluded warmup and all six launch orders
twice per projection, in fresh processes. The paired SDK profile ran
between them. Every timed operation inserted four parts without readers.
The public UInt64/String projections, 8,192-row marks and boundaries
match the catalog study. The ClickHouse 27.1 comparator is the native
C++ writer at `5990dbac`, including finalize, commit and prewarm.
CrystalClick includes input and catalog checks, staged verification and
publication. Both prepare inputs beforehand and check the merge outside
the insert timer.

The first three times sum four primary p50 values in milliseconds.
Each saving is one minus the updated sum divided by its baseline sum
within that series. The last column divides the updated primary sum
by the ClickHouse sum. Values above one mean CrystalClick took longer.

| Host | Baseline | Updated | C++ | Saving | Repeat saving | Updated / C++ |
|---|---:|---:|---:|---:|---:|---:|
| M2 Max | 100.14 | 99.53 | 45.04 | 0.60% | 4.20% | 2.21× |
| Graviton 5 | 58.43 | 56.72 | 33.05 | 2.93% | 1.86% | 1.72× |
| EPYC | 92.13 | 88.17 | 42.15 | 4.31% | 4.08% | 2.09× |

The per-projection times are primary p50 in milliseconds. Savings and
the last ratio are medians of per-round comparisons. A median of paired
savings can differ in sign from a comparison of two separate p50 values.

| Host | Projection | Baseline | Updated | C++ | Paired saving | Repeat | Updated / C++ |
|---|---|---:|---:|---:|---:|---:|---:|
| M2 Max | MTA | 17.546 | 17.599 | 6.752 | +1.39% | +2.00% | 2.534× |
| M2 Max | MusicBrainz | 22.371 | 21.668 | 9.483 | +3.06% | +7.79% | 2.310× |
| M2 Max | GEOROC | 35.913 | 35.535 | 17.168 | +0.65% | +1.13% | 2.033× |
| M2 Max | ChEMBL | 24.307 | 24.731 | 11.640 | -1.36% | +0.70% | 2.146× |
| Graviton 5 | MTA | 7.183 | 7.014 | 4.314 | +2.22% | +2.14% | 1.655× |
| Graviton 5 | MusicBrainz | 11.361 | 11.392 | 6.852 | +0.18% | +3.66% | 1.640× |
| Graviton 5 | GEOROC | 25.971 | 24.834 | 13.751 | +3.24% | +1.85% | 1.786× |
| Graviton 5 | ChEMBL | 13.914 | 13.477 | 8.137 | +2.62% | +2.46% | 1.669× |
| EPYC | MTA | 12.052 | 12.023 | 5.782 | +0.32% | +0.51% | 2.059× |
| EPYC | MusicBrainz | 19.785 | 17.921 | 9.003 | +9.72% | +8.65% | 1.968× |
| EPYC | GEOROC | 37.979 | 36.426 | 17.115 | +4.32% | +4.08% | 2.128× |
| EPYC | ChEMBL | 22.316 | 21.795 | 10.253 | +2.55% | +2.27% | 2.124× |

The new SDK won 108/144 primary and 110/144 repeat insert rounds against
the baseline. ClickHouse was faster in all 288 comparisons with the new
SDK. The new p50 was lower in 9/12 primary cases and 12/12 repeats.
Primary p50 rose on Mac MTA and ChEMBL and Graviton MusicBrainz.
Mac ChEMBL also lost on paired savings in the primary series. The
Mac totals vary enough to make the size of the effect uncertain.
Nearest-rank p95 is the maximum of twelve. On Graviton MusicBrainz
it rose from 12.03 to 17.30 ms in the primary series. There is no
general tail-latency claim.

### Encoder profiles

The instrumented SDKs alternated for twelve pairs after warmup. Values
sum four per-projection medians in milliseconds. Payload includes the
String frame checksum. All streams include T64 and fallback paths where
applicable. The last column subtracts all frame checksums within each
sample before taking the median. File checksums have a separate clock.

| Host | String payload | Saving | Keys | String lengths | All streams | Frame checksums | All less checksums |
|---|---:|---:|---:|---:|---:|---:|---:|
| M2 Max | 26.19 → 24.55 | 6.27% | 1.69 → 1.62 | 1.49 → 1.47 | 29.48 → 27.65 | 0.33 → 0.33 | 29.15 → 27.32 |
| Graviton 5 | 24.83 → 23.48 | 5.41% | 1.35 → 1.26 | 0.85 → 0.83 | 27.02 → 25.63 | 0.29 → 0.29 | 26.73 → 25.33 |
| EPYC | 36.20 → 32.13 | 11.24% | 1.95 → 1.69 | 1.30 → 1.09 | 39.44 → 34.92 | 0.35 → 0.35 | 39.09 → 34.57 |

String frame time fell in all twelve medians and in 138/144 pairs.
EPYC MusicBrainz had the largest reduction at 34.44%, with all twelve
pairs improving. Excluding it as a sensitivity check leaves 7.72% lower
String frame time on the other three EPYC projections. The unchanged
recheck went from 22.25 to 22.18 ms on Mac, 14.02 to 13.81 ms on
Graviton and 22.22 to 22.02 ms on EPYC. These are diagnostic runs.
Use the uninstrumented comparisons for complete insert times.

### Exact output and checks

All SDK file trees, including merged controls, matched the baseline.
Official ClickHouse 27.1.1.2425 on macOS checked 40 retained parts and
reproduced their ordered RowBinary bytes. The SDK still validates file
types and sizes, reopens streams and compares every key, row boundary
and payload. This staged check does not rehash every frame. Replacing a
cached key frame with a different valid frame of the same length, inode
and mtime prevented publication and left no staging residue.

Run the following focused selection with and without `--release`.

```sh
crystal spec --release -Dcrystal_click_test_failpoints \
  spec/wide_lz4_probe_order_spec.cr spec/wide_lz4_density_spec.cr \
  spec/wide_lz4_encoding_spec.cr spec/wide_lz4_guard_spec.cr \
  spec/wide_lz4_numeric_packing_spec.cr spec/wide_lz4_variable_records_spec.cr
```

The new vectors passed against the baseline and the update. Suppressing
the required zero extension at length 19 in an isolated copy failed
the byte check. The length vectors use the standard output allocation.
They do not force a short workspace. A Mac release differential checked
1,400 exact frames and their decoded bytes across 139 input lengths,
four distributions and the 4 MiB cutoff. Selected debug runs passed
365 examples on Mac and EPYC and 319 on Graviton. The Mac release
selection passed 75. Graviton ran natively in 320 MiB scopes without
swap. The Mac and Graviton were shared. EPYC timing used CPUs 8–16.
The same four projections informed candidate selection. Remeasure for
different data, larger parts, concurrent readers, codecs, compilers or
validation policies.

## WidePart LZ4 match search and insert time

The reference commit is `a225137`. It checked short-word tags with XOR
and tested the 65,535-byte history limit later. A correct tag can
still point too far back. The new test subtracts the two packed
entries after zero-extending them from 32 to 64 bits. It accepts only
distances 1 through 65,535 and still checks all five source bytes.
This includes the short-word search over nested T64 planes. The
eight-byte searches keep their original distance and equality checks.

Three properties keep the combined test valid.

- Every occupied entry was written at a strictly earlier position.
  The end-minus-two seed is also earlier than the resumed search.
  The 4 MiB block cap makes the offset difference at most 2^22 − 1.
- Each tag step contributes a multiple of 2^22. A different tag moves
  the result above the window or below zero. The latter wraps high
  in unsigned 64-bit arithmetic. An empty entry is UInt32::MAX, above
  every legal packed position. Subtracting in 32 bits instead would
  accept the empty slot for a zero tag at positions below 65,535.
- Probe order, the full prefix check, overlapping matches, backward
  extension, tail handling, output bounds and publication are unchanged.
  Revisit the proof if the offset width, block cap, seeding, or order
  of table updates changes.

In an exploratory M2 Max replay, processing groups of four probes
required undoing later table writes after an early match. It was costly
on MusicBrainz and MTA. Comparing sixteen bytes with NEON or a pair
of words gave no consistent gain across projections. The writer
comparison changes only candidate filtering.

An untimed counter in the reference short-word search classified
earlier entries with a matching tag. On GEOROC 87,414 of 648,641
were outside the history window. On ChEMBL it was 35,980 of 354,569.
The corresponding counts were only 675 of 53,773 on MTA and 486 of
108,675 on MusicBrainz. These are probe counts on the 32 input String
frames. They do not measure hardware branch misses.

### Insertion results

Two separate uninstrumented series used the same binaries on each
host. Each included one excluded warmup and all six launch orders
twice per projection, in fresh processes. The paired SDK profile ran
between them. Every timed operation inserted four parts without readers.
The public UInt64/String projections, 8,192-row marks and boundaries
match the catalog study. The ClickHouse 27.1 comparator is the native
C++ writer at `5990dbac`, including finalize, commit and prewarm.
CrystalClick includes input and catalog checks, staged verification and
publication. Both prepare inputs beforehand and check the merge outside
the insert timer.

The first three times sum four primary p50 values in milliseconds.
Each saving is one minus the updated sum divided by its baseline sum
within that series. The last column divides the updated primary sum
by the ClickHouse sum. Values above one mean CrystalClick took longer.
The Mac primary run had a large timing shift across all three writers.
Keep it for audit, but use the three repeats for the magnitude of the
Mac effect. They saved 1.08–2.39%, taking 2.21–2.27× the C++ time.

| Host | Baseline | Updated | C++ | Saving | Repeat saving | Updated / C++ |
|---|---:|---:|---:|---:|---:|---:|
| M2 Max | 186.80 | 171.98 | 88.05 | 7.93% | 1.80% | 1.95× |
| Graviton 5 | 56.30 | 55.14 | 32.58 | 2.07% | 1.82% | 1.69× |
| EPYC | 87.99 | 85.68 | 42.09 | 2.63% | 2.12% | 2.04× |

The per-projection times are primary p50 in milliseconds. Savings and
the last ratio are medians of per-round comparisons. A median of paired
savings can differ in sign from a comparison of two separate p50 values.

| Host | Projection | Baseline | Updated | C++ | Paired saving | Repeat | Updated / C++ |
|---|---|---:|---:|---:|---:|---:|---:|
| M2 Max | MTA | 19.008 | 18.684 | 7.254 | +1.66% | +1.01% | 2.538× |
| M2 Max | MusicBrainz | 42.744 | 37.096 | 18.834 | +3.52% | -3.44% | 2.268× |
| M2 Max | GEOROC | 70.111 | 66.174 | 36.637 | +4.65% | +4.86% | 1.940× |
| M2 Max | ChEMBL | 54.933 | 50.027 | 25.323 | +2.83% | +5.04% | 1.932× |
| Graviton 5 | MTA | 7.320 | 7.228 | 4.342 | +0.09% | -3.69% | 1.676× |
| Graviton 5 | MusicBrainz | 11.413 | 11.457 | 7.006 | -1.28% | -2.64% | 1.646× |
| Graviton 5 | GEOROC | 24.176 | 23.460 | 13.349 | +3.03% | +4.06% | 1.760× |
| Graviton 5 | ChEMBL | 13.395 | 12.993 | 7.880 | +3.26% | +2.76% | 1.651× |
| EPYC | MTA | 12.160 | 11.780 | 5.812 | +1.41% | -0.37% | 2.034× |
| EPYC | MusicBrainz | 17.723 | 17.719 | 8.978 | +0.20% | -0.72% | 1.959× |
| EPYC | GEOROC | 36.401 | 35.006 | 17.060 | +3.88% | +4.34% | 2.048× |
| EPYC | ChEMBL | 21.704 | 21.172 | 10.239 | +2.32% | +2.31% | 2.067× |

The updated SDK won 103/144 primary rounds and 84/144 first repeats
against the baseline. Its p50 fell in 11/12 primary cases and 7/12
first repeats. GEOROC and ChEMBL improved on every host in both
series. MTA and MusicBrainz were mixed. On Graviton, removing GEOROC
changes the first repeat saving from 1.82% to −0.14%.

All three Mac writers took roughly twice as long in the primary series
as in the first repeat. The cause is unresolved. Keep the original
results and use two additional balanced series with the same binaries
to gauge sensitivity. Baseline, updated and C++ totals in milliseconds
were 102.67, 101.57 and 46.04 in the third series, then 101.90, 99.46
and 43.87 in the fourth. The three Mac repeats saved 1.80%, 1.08%
and 2.39%. The primary 7.93% is a poor estimate of a typical gain.

ClickHouse was faster in all 384 paired comparisons with the updated
SDK across all series. Nearest-rank p95 is the maximum of twelve.
In the first repeat, Mac ChEMBL rose from 33.99 to 81.49 ms and
Graviton GEOROC from 25.19 to 41.10 ms. There is no tail-latency claim.

### Encoder profiles

The instrumented SDKs alternated for twelve pairs after warmup. Values
sum four per-projection medians in milliseconds. Payload includes the
String frame checksum. All streams include T64 and fallback paths where
applicable. The last column subtracts all frame checksums within each
sample before taking the median. File checksums have a separate clock.

| Host | String payload | Saving | Keys | String lengths | All streams | Frame checksums | All less checksums |
|---|---:|---:|---:|---:|---:|---:|---:|
| M2 Max | 24.54 → 22.42 | 8.63% | 1.45 → 1.43 | 1.29 → 1.27 | 27.31 → 25.14 | 0.32 → 0.32 | 26.98 → 24.82 |
| Graviton 5 | 23.83 → 22.44 | 5.85% | 1.28 → 1.29 | 0.84 → 0.87 | 26.06 → 24.56 | 0.30 → 0.30 | 25.75 → 24.26 |
| EPYC | 31.97 → 29.72 | 7.04% | 1.73 → 1.69 | 1.10 → 1.09 | 34.84 → 32.53 | 0.35 → 0.35 | 34.48 → 32.18 |

The payload median fell in all twelve profiles. Individual pairs
favored the update in 119/144 cases. For Graviton MusicBrainz the
difference was only 0.10%. Excluding GEOROC leaves payload savings
of 5.86% on Mac, 4.64% on Graviton and 5.20% on EPYC. These diagnostic
timings measure the encoder inside the writer. Use the separate
uninstrumented runs for complete insert times.

### Exact output and checks

All SDK file trees, including merged controls, matched the baseline.
Official ClickHouse 27.1.1.2425 on macOS checked 40 retained parts and
reproduced their ordered RowBinary bytes. The SDK still validates file
types and sizes, reopens streams and compares every key, row boundary
and payload. This staged check does not rehash every frame. Replacing a
cached key frame with a different valid frame of the same length, inode
and mtime prevented publication and left no staging residue.

To repeat the boundary checks, run this selection with and without `--release`.

```sh
crystal spec --release -Dcrystal_click_test_failpoints \
  spec/wide_lz4_probe_order_spec.cr spec/wide_lz4_match_boundaries_spec.cr \
  spec/wide_lz4_encoding_spec.cr spec/wide_lz4_guard_spec.cr \
  spec/wide_lz4_numeric_packing_spec.cr spec/wide_lz4_variable_records_spec.cr
```

The two new examples passed on the baseline and the update. They
exercise zero-tag empty slots, distance one, unaligned input ending
at an inaccessible page, precise match lengths through 257 and the
required final five literals. A separate copy subtracting before
widening failed the bounds check. A release differential compared
1,400 full frames and their decoded bytes across 139 input lengths,
four distributions and the 4 MiB cutoff. The selected debug runs passed 367 examples
on Mac and EPYC and 321 on Graviton. The Mac release selection
passed 77 examples.

The Mac and Graviton hosts were shared. Graviton used a 320 MiB
cgroup limit with swap disabled. EPYC timing used CPUs 8–16.
The same four projections informed candidate selection. Remeasure
for larger parts, different data, concurrent readers, new compilers
or changes to the validation policy.

## Parallel WidePart stream compression

The ordinary UInt64/String writer at `dbcd143` encoded the key column
and then both String streams. They have different admitted physical
names and separate workspaces. The writer can overlap the key stream
and metadata with the String lengths and payload. It keeps dependent
String work together. The rule used throughout the two series admits
parts with at least 8,192 rows or 128 KiB of raw payload when every
raw String mark is at most 4 MiB. Larger marks use the literal-only
path and stay on the caller. The existing validation pass supplies
both sizes. Fifteen of sixteen measured inputs qualified. The first
ChEMBL input stayed serial at 2,048 rows and 21,464 payload bytes.

One process-wide slot is reserved with an atomic compare-and-set.
The worker owns its files, scratch space and checksums. A competing
writer uses its own serial path. Small parts and unsupported runtimes
also stay serial. A context startup failure can fall back before
dispatch. Once accepted, a job must drain, even on a key or metadata
failure. Failure precedence and checksum order follow the serial
writer. Staged readback, exclusive publication and cleanup remain on
the caller after the join. Input slices remain borrowed until return.

A discarded prototype created an isolated context per part. Its macOS
descriptor count grew from 24 to 125 in 100 eligible inserts. With a
reused worker the count reached 27 on warmup and stayed at 27 over the
next 50 eligible and 50 small inserts. A non-yielding wait prevents a
sibling fiber from blocking the same scheduler thread on the table lock.
A two-insert control produced two parts and 8,193 rows. Inserting a
yield before waiting made that control time out. Ten separate tests
with six simultaneous writers each observed one helper and five
serial encoders, with identical contents in all six output directories.

### Worker memory

A prototype with no per-mark ceiling lost a Graviton test process to
the 320 MiB cgroup limit. In a two-example diagnostic, median process
VmHWM after the row and payload limit example was 243,384 KiB for
the baseline and 279,396 KiB for the prototype. This includes two
inserts with one 32 MiB + 1 byte String each. Five baseline and three
prototype readings were available. One further run was interrupted.
The test in isolation cannot identify the precise allocation.

A separate [worker retention probe](wide_worker_retention.cr) uses
64 MiB across 16 marks. It observed all 256 sampled Strings alive on
Linux ARM64 debug after five collections on three fresh runs, despite
the source Array being collected. The serial and release controls on
that Linux ARM64 host did not show this behavior. A separate readiness
flag and a separate completion method each failed to remove the symptom.
After the encoder returns, the worker now clears a 16 KiB local array
with volatile stores before signaling completion. The three Linux ARM64
debug runs with this change retained 1, 0 and 0 sampled Strings.
Collection and stack layout vary by runtime. Correctness does not
depend on reclaiming any particular object.

Run the probe in fresh processes, using the same compiler as the writer.
It checks dispatch, an allocation-only control, a rooted positive control
and unrooted writes. Exit 2 flags a surviving Array or more than 16
surviving Strings out of 256. The allocation-only control can also trip
the alarm. Compare counts across modes before attributing an observation
to a worker. This is a diagnostic outside the correctness suite.

```sh
export CRYSTAL_PATH="$PWD/src:$(crystal env CRYSTAL_PATH)"
crystal build benchmarks/wide_worker_retention.cr -o /tmp/wide-retention
for mode in idle serial parallel held; do
  /tmp/wide-retention "$mode" || test "$?" = 2 || exit 1
done
```

### Full insert results

Each primary and repeat series used the same three binaries per host,
one excluded warmup, then all six launch orders twice per projection.
Each sample times four inserts on a fresh table, including worker startup
in the SDK. The native ClickHouse 27.1 C++ path includes temporary part
creation, finalization, commit and prewarm. The SDK includes admission,
independent staged file readback and publication. It compares staged
keys, row boundaries and payload bytes without recomputing frame
checksums in that comparison. The implementations perform different
checks. Input preparation, the later merge and the independent oracles
are outside the insert timer.

The first three timings are primary medians in milliseconds. Paired
savings are medians of 1 − new / old within rounds. The last column
uses the median paired time ratio, where a value above one favors
ClickHouse. The two series are separate.

| Host | Dataset | Serial | Parallel | CH 27.1 | Paired saving | Repeat saving | Parallel / CH |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 17.983 | 15.509 | 7.049 | +13.29% | +8.97% | 2.232× |
| M2 Max | MusicBrainz | 23.116 | 18.464 | 9.253 | +17.99% | +13.33% | 2.035× |
| M2 Max | GEOROC | 32.280 | 29.540 | 16.248 | +8.42% | +6.24% | 1.826× |
| M2 Max | ChEMBL | 22.063 | 20.517 | 11.050 | +5.97% | +6.52% | 1.868× |
| Graviton 5 | MTA | 6.962 | 6.750 | 4.161 | +3.95% | +6.78% | 1.647× |
| Graviton 5 | MusicBrainz | 11.002 | 10.533 | 6.858 | +5.06% | +4.92% | 1.533× |
| Graviton 5 | GEOROC | 23.327 | 23.452 | 13.534 | -0.04% | +0.49% | 1.741× |
| Graviton 5 | ChEMBL | 13.193 | 13.480 | 7.922 | -2.15% | -3.37% | 1.711× |
| EPYC | MTA | 12.088 | 11.132 | 5.847 | +8.36% | +8.31% | 1.898× |
| EPYC | MusicBrainz | 18.202 | 16.082 | 8.926 | +11.44% | +9.22% | 1.796× |
| EPYC | GEOROC | 34.897 | 34.519 | 17.099 | +2.50% | +6.29% | 1.994× |
| EPYC | ChEMBL | 21.189 | 21.034 | 10.283 | +1.14% | +1.88% | 2.049× |

These totals sum the four p50 times per machine. The saving compares
the two sums. CPU change compares summed median child user and system
times for the whole process, including startup, reads, verification and
merge. It cannot isolate the insert CPU cost.

| Host | Serial ms | Parallel ms | CH ms | Saving | Repeat saving | Process CPU change | Repeat CPU change |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 95.44 | 84.03 | 43.60 | 11.96% | 8.96% | -3.47% | -2.46% |
| Graviton 5 | 54.48 | 54.22 | 32.47 | 0.49% | 0.29% | +1.80% | +2.33% |
| EPYC | 86.38 | 82.77 | 42.15 | 4.18% | 6.30% | -2.21% | -0.56% |

The updated writer beat its baseline in 115 of 144 primary rounds
and 122 of 144 repeat rounds. It lost all 288 comparisons with native
C++. In 10 of twelve cases it improved p50 in both series. On Graviton
the savings in the two sums were below 0.5%. Both MTA and MusicBrainz
improved, while GEOROC p50 rose 0.53% and 0.57% and ChEMBL p50 rose
2.18% and 4.56%. In the repeat, ChEMBL p95 rose from 13.34 to
20.20 ms. With twelve rounds, nearest-rank p95 is the maximum.
The ChEMBL regression extended to all 24 paired Graviton rounds.
The two Graviton cases with fewer than 8,192 rows per input qualify
only by payload size, with one small ChEMBL input staying serial.
Total elapsed time includes allocation and scheduling effects, so it
cannot isolate the time saved by overlap itself.

All measured SDK input and merge-output trees matched the serial
control byte for byte. Official ClickHouse 27.1.1.2425 on macOS
checked the 40 retained parts from both implementations and the ordered
RowBinary output. A changed T64 lookahead frame still failed before
publication. Selected debug tests passed on Mac and EPYC (376 each)
and Graviton (330). The selected Mac release tests passed (86).

The final Graviton memory replay ran baseline, candidate, candidate,
baseline. Process VmHWM after the first example ranged from 242,872
to 255,104 KiB for the baseline and 208,968 to 241,072 KiB for the
candidate. Both large marks now take the serial path. These few
observations do not establish the cause of the earlier increase.
The selected suite still reached the 320 MiB cgroup limit including
file cache. Neither that suite nor either final timing group recorded
an OOM event. This does not establish headroom for other inputs.

The initial retention check used three fresh processes per mode and
build on all three machines. In those debug and release runs the
unrooted Array was collected and at most one of 256 sampled Strings
survived. The strong-reference control retained all 256 every time.
Three runs missed intermittent retention on macOS.

In a separate Mac release series, all 24 launch orders ran four times.
After five collections all 256 sampled Strings survived in 8/96 processes
without an insert, 9/96 with serial writes and 4/96 with parallel writes.
The rooted control retained all 256 in 96/96. An earlier 12-process
series had 1, 1 and 4 full samples, respectively. In a Mac debug control
using the previous SDK without any insert, 3/36 kept the full sample.
In one of five parallel debug processes the first sample remained live
through seven subsequent writes. No second full sample accumulated in
those runs. These observations neither identify the conservative root
nor establish prompt collection or a memory bound for repeated writes.

The Mac and Graviton were shared. Graviton used native Linux ARM64
binaries linked from cross-compiled objects, two visible CPUs and a
320 MiB memory limit with swap disabled for the test scope. EPYC ran
on CPUs 8–16. Recheck with other row widths, block cuts, larger parts,
concurrent readers or different runtime and thread budgets.

### Original ClickHouse LZ4 on matched String blocks

At ClickHouse `5990dbacadd0f1d4cfbc52e5301140dd274fb90a`,
`src/Core/Settings.cpp` defaults `use_lz4_library_compression` to false.
`src/Compression/CompressionCodecLZ4.cpp` selects `LZ4::compress` in
`src/Compression/LZ4_compress_faster.cpp`. Setting the flag selects
the bundled `LZ4_compress_default`. The native writer used the default.

The custom MinLZ-derived search uses a 16 KiB table of UInt16 offsets
with a sliding base. It hashes five bytes, checks a four-byte prefix
and tests three positions from one load. Below 64 KiB it uses a denser
search. Larger blocks can skip positions and the step grows after
misses. It also suppresses isolated matches of at most five bytes
after a gap above 512 bytes since the last match found. CrystalClick
uses a 64 KiB table of tagged positions and verifies five bytes in its
short-word path. Adopting the ClickHouse search would change match
choices. The parallel writer leaves the SDK codec unchanged.

A separate M2 Max experiment linked the original Release object and
the same tree's bundled LZ4 library at
`aa4647fad575d01a874aaaadcdbe8e6a40e072f5`. All three encoders used
the same 32 decoded SDK String payload blocks, output framing and
CityHash. The SDK and upstream safe decoder checked each frame outside
timing. Both series used all six encoder orders twice after warmup.
Times are p50 milliseconds per pass, summed across datasets on the
last line. Byte totals include the frame headers and checksums.

| Dataset | SDK ms | CH custom ms | Bundled ms | SDK bytes | CH custom bytes | Bundled bytes |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| MTA | 0.824 | 0.769 | 0.818 | 192,101 | 190,647 | 191,330 |
| MusicBrainz | 2.306 | 1.737 | 2.153 | 922,023 | 958,719 | 976,860 |
| GEOROC | 10.926 | 9.509 | 10.737 | 2,916,984 | 3,054,363 | 3,266,859 |
| ChEMBL | 5.524 | 5.002 | 5.681 | 1,424,173 | 1,479,610 | 1,576,261 |
| Total | 19.581 | 17.017 | 19.388 | 5,455,281 | 5,683,339 | 6,011,310 |

The repeat totals were 19.752, 17.080 and 19.561 ms. The SDK used
4.01% fewer bytes than the custom compressor and took 15.1% longer in
the first series. The foreign calls include C ABI overhead. This replay
uses SDK block cuts. It excludes file I/O, other streams and validation.
Native part sizes and full insert times require their own measurements.
The replay preceded the final worker changes. The encoder sources and
extracted inputs matched byte for byte after those changes.

## WidePart LZ4 backward match extension

The control is the parallel writer at `23f8174`. Only the two loads
that extend an accepted match backward change. The full prefix check
already establishes an upper bound for both positions. The loop can
only decrease them. It checks that the current position is strictly
above the nonnegative literal anchor and the reference is strictly above
zero before subtracting one from each. Thus both byte loads are inside
the current block, including when the source overlaps the match. The
distance and the end of the match remain fixed. The search order, forward
extension, sequence writer, literal fallback and reader are unchanged.

### Corpus and timing

The four public UInt64/String projections above have 32 String frames
covering 11,953,142 decoded bytes. They contain 1,039,421 matches. Of
these, 611,352 have length 5–7, 623,134 follow zero literals and 2,985
overlap their source.

The first experiment combined a different forward loop with paired
capacity tests and an unconditional short-sequence extension store.
It reduced isolated String time by 2.59% on M2 Max and 1.62% on
Graviton 5. It took 1.72% longer on EPYC and lost 47 of 48 replay
pairs. An exploratory EPYC screen of 30 builds found a 1.10% time
increase for the emission change alone. Two builds of the control
differed by 0.31%. A second implementation used conditional stores on
x86-64. In a balanced three-way replay it took 25.016 ms on EPYC
versus 25.021 ms for backward extension alone, and lost all 12 MTA
pairs against each alternative. On Graviton the corresponding totals
were 18.982 and 18.935 ms. The split won all 12 Graviton MTA pairs
against each alternative. Its mixed results did not justify a second
architecture-specific path. The tables use only backward extension.

All four projections were used during tuning, so the repeats test
measurement stability on this corpus only.

Each host ran two series of fresh processes. Each dataset had one
excluded warmup followed by 12 measured triplets in each series, with
all six launch orders twice. Each value covers four inserts into a
fresh local table without readers. The native C++ writer at ClickHouse
27.1 `5990dbac` includes finalization, commit and prewarm. The SDK
includes worker startup, admission, staged file readback and publication.
It checks staged keys, row boundaries and payload bytes without
recomputing frame checksums in that comparison. Neither clock includes
preparation, the subsequent merge or the independent integrity checks.
Mac and Graviton were shared. Graviton used two visible CPUs under
a 320 MiB limit without swap in the benchmark scopes. EPYC used CPUs
8–16.

The three times are primary medians in milliseconds. Savings are medians
of the paired reductions in SDK time, with positive values indicating
less elapsed time. The last column is the primary median of the paired
updated SDK to ClickHouse time ratios. The two series remain separate.

| Host | Projection | Baseline | Updated | C++ | Saving | Repeat saving | Updated / C++ |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 15.200 | 15.327 | 7.106 | -0.75% | +1.79% | 2.150× |
| M2 Max | MusicBrainz | 21.049 | 21.200 | 10.192 | +0.81% | -4.74% | 2.134× |
| M2 Max | GEOROC | 33.413 | 32.591 | 18.564 | +1.24% | +1.76% | 1.913× |
| M2 Max | ChEMBL | 21.644 | 22.035 | 11.442 | -1.01% | +0.72% | 1.938× |
| Graviton 5 | MTA | 6.499 | 6.575 | 4.142 | -0.99% | -3.06% | 1.580× |
| Graviton 5 | MusicBrainz | 10.312 | 10.095 | 6.713 | +0.03% | +1.28% | 1.497× |
| Graviton 5 | GEOROC | 23.750 | 23.477 | 13.418 | +0.50% | +0.29% | 1.746× |
| Graviton 5 | ChEMBL | 13.301 | 13.289 | 7.932 | +1.03% | +0.88% | 1.675× |
| EPYC | MTA | 11.037 | 11.112 | 5.798 | -0.10% | +0.55% | 1.920× |
| EPYC | MusicBrainz | 16.603 | 16.049 | 8.926 | +1.99% | -1.55% | 1.810× |
| EPYC | GEOROC | 32.711 | 32.864 | 17.104 | -0.61% | +0.98% | 1.919× |
| EPYC | ChEMBL | 20.875 | 20.862 | 10.214 | -0.02% | -0.15% | 2.043× |

Each encoder replay process verifies the original String frames, warms
up, then encodes at least 12 MiB per projection. The time per sweep
includes frame checksums. A second check compares every frame and its
decoded bytes after the timer. Two separately compiled SDK executables
alternate order for 12 pairs. Replays omit the other streams and disk
operations. The full writer can overlap work on two lanes, so replay
times cannot be subtracted from insert times to infer other phase costs.

The following reductions compare sums of the four dataset medians.
Replay wins count the 48 individual pairs on a host. The last two
columns divide updated insert time by ClickHouse insert time.

| Host | String ms, old → new | Replay saving | Replay wins | Insert saving | Repeat saving | Insert / C++ | Repeat / C++ |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 20.191 → 20.122 | +0.34% | 25/48 | +0.17% | -0.62% | 1.93× | 2.06× |
| Graviton 5 | 19.214 → 18.969 | +1.28% | 45/48 | +0.79% | +0.81% | 1.66× | 1.64× |
| EPYC | 25.156 → 24.982 | +0.69% | 43/48 | +0.42% | +0.05% | 1.92× | 1.93× |

The Linux String gains were consistent across all four projections in
the isolated replay. An earlier balanced replay against both the control
and the split saved 0.85% on EPYC and 1.70% on Graviton over the control.
On M2 Max that comparison took 0.10% longer. There is no clear Mac gain.

In two earlier EPYC insert series with other verification work on the
host, insert time rose by 1.02% in one and fell by 3.07% in the other.
An initial debug run reported a thread identity error in the live
catalog spec. A clean build passed all 380 selected cases and 20 separate
repeats of that spec before the fresh +0.42% and +0.05% runs. The
earlier results stay separate.
A forced blocking call on macOS reproduced how the pre-scan thread
could be reused while the callback ran on another thread. There was no
thread trace of the original EPYC error.

Across the six fresh series, 156 of 288 insert rounds took less time
than the previous SDK. Only four of twelve host and projection pairs
had lower p50 in both series. On the Mac repeat, one MusicBrainz write
took 184.799 ms against a baseline maximum of 38.874 ms. With twelve
rounds, nearest-rank p95 is the maximum. Keep the backward change for
the reproducible Linux encoder result. The evidence does not establish
a whole-insert speedup. ClickHouse took less time in all 288 matched
rounds, including finalization and prewarm.

Each size sums four complete input parts with marks, indexes and
metadata. Physical sizes match across hosts. The two SDK revisions
produce identical bytes. The difference from ClickHouse includes the
SDK's T64 wrapping and separate String streams, so these numbers
describe the whole layouts.

| Projection | Both SDKs, bytes | ClickHouse, bytes | SDK reduction |
| --- | ---: | ---: | ---: |
| MTA | 316,362 | 543,158 | 41.76% |
| MusicBrainz | 1,072,059 | 1,786,510 | 39.99% |
| GEOROC | 2,971,550 | 3,446,127 | 13.77% |
| ChEMBL | 1,440,084 | 1,630,307 | 11.67% |
| Total | 5,800,055 | 7,406,102 | 21.69% |

### Byte equality and boundaries

The two SDKs were required to reproduce the same physical part hashes.
Official ClickHouse 27.1.1.2425 checked 32 inputs and eight merge
outputs across the SDK and C++ writers using `CHECK TABLE` and ordered
RowBinary compared to the source projections. Each native host also
decoded both sides of 1,880 byte-identical frame pairs over five input
patterns, including unaligned slices, workspace reuse, irregular repeats,
the history window, literal fallback and the 4 MiB cap.

The sequence tests pin exact tokens, literal bytes, distances and
extensions for lengths 18, 19, 273 and 274, including zero literals,
overlap and a match ending five bytes before an inaccessible page.
A second guard places the beginning of the history immediately after
an inaccessible page. On both macOS and EPYC, 768 additional encodes
per host guarded the ends of both input and output. In separate macOS
scratch builds, changing the extension threshold from 19 to 20 failed
three of four examples. Removing the history lower bound triggered a
memory fault in the guard test.

```sh
crystal spec spec/wide_lz4_{sequence_output,match_boundaries,probe_order,density}_spec.cr
crystal spec --release spec/wide_lz4_{sequence_output,match_boundaries,probe_order,density}_spec.cr
```

## Overlapping WidePart String encoding and catalog checks

The ordinary embedded UInt64 and String insert at `6d94d1e` ran catalog
admission before dispatching its String worker. On the four projections
the largest aggregate exposed wait was the join of that worker. In the
new version one bounded String job can start during the same locked
inventory. Only the caller can make the stage available. See the
[handoff contract](../docs/sdd/09-mergetree-performance.md#overlap-string-encoding-with-ordinary-insert-admission).

Two uninstrumented series per native machine used the same three binaries
on that machine. Each series had one excluded warmup and 12 matched
rounds per projection, with all six engine orders twice. Each engine ran
in a fresh process. Time sums four inserts on one fresh table, after
building inputs and before the subsequent merge and verification scans.
The SDK includes admission, staged readback and publication. The C++
control calls the native MergeTree writer at ClickHouse 27.1
`5990dbacadd0f1d4cfbc52e5301140dd274fb90a`. The engines have different
validation and codec costs. These are local storage operations on the
four frozen sorted two-column projections, with no concurrent readers.

Times below are milliseconds. Pool the two runs before computing the
median and the nearest-rank p95 (observation 23 of 24). Savings use the
ratio of medians. Wins count matched rounds against the previous SDK.

| Native host | Projection | Previous p50 / p95 | New p50 / p95 | CH p50 / p95 | Saved | Wins | New / CH p50 |
|---|---|---:|---:|---:|---:|---:|---:|
| M2 Max | MTA | 15.366 / 17.183 | 14.595 / 16.306 | 6.479 / 7.009 | 5.0% | 21/24 | 2.25× |
| M2 Max | MusicBrainz | 20.075 / 22.341 | 18.675 / 21.787 | 9.326 / 10.556 | 7.0% | 20/24 | 2.00× |
| M2 Max | GEOROC | 30.093 / 32.733 | 24.611 / 28.153 | 16.399 / 18.275 | 18.2% | 24/24 | 1.50× |
| M2 Max | ChEMBL | 20.524 / 23.776 | 15.981 / 17.258 | 10.899 / 12.255 | 22.1% | 24/24 | 1.47× |
| Graviton 5 | MTA | 6.703 / 7.391 | 6.063 / 6.803 | 4.323 / 4.486 | 9.6% | 22/24 | 1.40× |
| Graviton 5 | MusicBrainz | 10.259 / 10.602 | 9.886 / 10.606 | 6.872 / 9.097 | 3.6% | 19/24 | 1.44× |
| Graviton 5 | GEOROC | 23.473 / 30.210 | 22.137 / 24.931 | 13.746 / 14.576 | 5.7% | 21/24 | 1.61× |
| Graviton 5 | ChEMBL | 13.602 / 16.477 | 11.931 / 12.243 | 8.095 / 8.861 | 12.3% | 23/24 | 1.47× |
| EPYC | MTA | 11.139 / 11.366 | 10.715 / 11.057 | 5.771 / 5.841 | 3.8% | 24/24 | 1.86× |
| EPYC | MusicBrainz | 16.075 / 16.833 | 15.764 / 16.073 | 8.916 / 9.097 | 1.9% | 20/24 | 1.77× |
| EPYC | GEOROC | 33.030 / 34.787 | 30.667 / 32.109 | 17.067 / 17.475 | 7.2% | 24/24 | 1.80× |
| EPYC | ChEMBL | 20.796 / 21.090 | 17.681 / 18.111 | 10.246 / 10.428 | 15.0% | 24/24 | 1.73× |

Summing the four projection medians gives 86.06 → 73.86 ms on M2 Max
(−14.2%), 54.04 → 50.02 ms on Graviton 5 (−7.4%) and 81.04 → 74.83 ms
on EPYC (−7.7%). Independently the primary and repeat reductions were
14.9/13.8%, 7.6/7.3% and 8.0/7.4%. ClickHouse took 43.10, 33.04 and
42.00 ms by the same measure. The candidate won 266/288 paired rounds
against the SDK and 2/288 against C++. The sums describe this set of
fixtures only. The small MusicBrainz p95 increase on Graviton (about
4 µs) and the short series do not support a universal tail improvement.

### Where the time went

A separate instrumented series used 12 balanced rounds per projection.
These are sums of medians of phase times for the four-insert batches.
Wait is the caller's time in drain. Payload covers the String payload
encoder. The worker may block awaiting its stage. Catalog and worker
intervals overlap and the C++ LZ4 timer is nested, so adding the columns
would double count time.

| Host | SDK wait, old → new | Inventory | Staged readback | Payload | CH writeTempPart | CH LZ4 |
|---|---:|---:|---:|---:|---:|---:|
| M2 Max | 23.53 → 11.22 | 17.98 → 21.34 | 20.19 → 20.03 | 22.54 → 22.47 | 37.95 | 18.47 |
| Graviton 5 | 24.52 → 20.37 | 5.55 → 9.50 | 13.99 → 14.15 | 21.88 → 22.18 | 31.75 | 19.18 |
| EPYC | 34.74 → 25.40 | 12.13 → 17.80 | 21.02 → 21.52 | 30.20 → 31.25 | 40.69 | 23.11 |

The caller waits less even though inventory takes longer. For example,
Graviton GEOROC inventory rose from 1.35 to 3.58 ms. The cause remains
open. Compare GC pauses and per-thread minor faults during admission
before attributing it to any specific source. Staged readback still costs
more than the remaining wait for MTA and MusicBrainz on all three hosts.
The C++ writer's LZ4 timing covers its own streams and cannot be subtracted
from the SDK payload timing to estimate codec speed.

The subsequent four-part merge is a separate interval in the same
process. Its sum of medians changed by +0.16% on Mac, −0.96% on Graviton
and +0.97% on EPYC. On EPYC, ChEMBL rose from 26.03 to 26.72 ms (slower
in 20/24 rounds), GEOROC rose from 47.88 to 49.01 ms (17/24), while MTA
and MusicBrainz fell by 3.0% and 2.0%. This does not isolate the cause
of the merge regressions. The median of each round's insert plus merge
time fell by 1.6–11.6% across the 12 cases.

### Integrity checks

Both SDK versions produced the same file trees for every input and
merged output. The 16 inserted parts occupied 5,800,055 bytes for either
SDK and 7,406,102 for C++. On Mac, official ClickHouse 27.1.1.2425
repeated CHECK TABLE and ordered RowBinary comparisons on all 40 physical
controls (32 inputs and eight merged parts). Native runs matched those
trees. For every instrumented SDK batch the four inserts still did one
inventory each, 0/1/2/3 prior-part admissions and 0/1/1/1 full prior-part
validations. The readback of each new part remained inside the timer.

The focused rendezvous test fails on the baseline. In a temporary build
without the first length frame copy, changing the length of row 33 with
32 rows per mark caused staged readback to reject the part. Identical
length marks had masked that bug. The exercised suites passed 385 tests
on Mac and EPYC each, 339 on Graviton and 49 focused release tests on
Mac. Serial compatibility builds passed seven cases each. Repeat these
checks after changes to admission, dispatch, worker lifetime or framing.

## Catalog validation during parallel compression

The previous SDK at `f9d883d` starts String compression before catalog
inventory. This comparison keeps that overlap, checks metadata through
bounded descriptor reads and reuses private, cleared worker buffers.
It includes the scheduler-aware lock fix described below. It uses
Crystal 1.22.3 and native ClickHouse 27.1 at `5990dbacadd0` on macOS
ARM64, Linux ARM64 and Linux x86-64. The four frozen projections above
have a UInt64 key and a binary String. These results do not estimate the
cost of ingesting every column of the source tables.

### Release insert times

Each fresh process inserts four parts. Their summed elapsed time includes
startup of the worker, catalog checks, compression, staged readback and
publication in the SDK. The C++ timer covers its native part writer and
publication. Input preparation, the subsequent four-part merge, scans and
external checks are outside these timers. Each of two series per host and
projection discarded one warmup and used every permutation of the three
engines twice. Each cell below shows pooled p50 and nearest-rank p95 in
milliseconds over 24 measured rounds. Change compares SDK medians. Wins
count matched rounds where the new SDK finished sooner than the previous
one. No measured outliers were discarded.

| Native host | Projection | Previous p50 / p95 | New p50 / p95 | CH p50 / p95 | Change | Wins vs SDK |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 15.959 / 17.926 | 15.337 / 18.177 | 7.149 / 8.718 | -3.9% | 17/24 |
| M2 Max | MusicBrainz | 20.463 / 25.821 | 19.079 / 26.228 | 10.268 / 13.838 | -6.8% | 19/24 |
| M2 Max | GEOROC | 26.332 / 27.420 | 26.843 / 28.006 | 16.976 / 17.350 | +1.9% | 7/24 |
| M2 Max | ChEMBL | 16.360 / 17.439 | 16.364 / 17.872 | 10.806 / 11.562 | +0.0% | 14/24 |
| Graviton 5 | MTA | 5.935 / 6.280 | 5.862 / 7.052 | 4.167 / 4.309 | -1.2% | 15/24 |
| Graviton 5 | MusicBrainz | 9.728 / 10.364 | 9.337 / 14.801 | 6.700 / 8.901 | -4.0% | 20/24 |
| Graviton 5 | GEOROC | 22.026 / 22.734 | 22.136 / 22.993 | 13.343 / 13.784 | +0.5% | 10/24 |
| Graviton 5 | ChEMBL | 11.793 / 12.117 | 11.930 / 13.462 | 7.918 / 10.460 | +1.2% | 8/24 |
| EPYC | MTA | 10.709 / 10.984 | 10.065 / 10.274 | 5.775 / 5.854 | -6.0% | 24/24 |
| EPYC | MusicBrainz | 15.813 / 16.254 | 15.060 / 15.332 | 8.977 / 9.344 | -4.8% | 23/24 |
| EPYC | GEOROC | 30.786 / 32.214 | 30.556 / 31.004 | 17.042 / 17.197 | -0.7% | 16/24 |
| EPYC | ChEMBL | 17.690 / 17.957 | 17.679 / 18.302 | 10.231 / 10.343 | -0.1% | 13/24 |

The sum of the four insert medians fell from 79.114 to 77.624 ms on M2
Max (−1.88%), 49.482 to 49.265 on Graviton (−0.44%) and 74.998 to 73.360
on EPYC (−2.18%). Separately the series changed by −1.19/−1.72%,
−0.23/−0.35% and −2.42/−2.15%. The C++ sums were 45.199, 32.129 and
42.024 ms. The new SDK won 186 of 288 matches against the previous SDK
and one against C++. C++ had the lowest median in all 12 cases.

Resampling matched rounds independently within each projection and
series (20,000 bootstrap draws, seed 27147) gave descriptive 95%
percentile intervals of [−3.19%, −0.32%], [−1.22%, +0.44%] and
[−2.85%, −1.60%] for the change in the sum of medians. As a sensitivity
check, sum times across projections at each round index and take the
median paired percentage change instead. The corresponding intervals
were [−2.59%, +0.36%], [−1.47%, +1.86%] and [−2.86%, −1.81%].
Equal indices across projections do not imply simultaneous measurements.
Neither approach accounts for variation between machines or correlated
host load. Only EPYC shows a clear reduction under both summaries.

MTA and MusicBrainz improved on all hosts. GEOROC on Mac regressed in 17
of 24 rounds. On Graviton, MusicBrainz's two slowest candidate rounds in
the repeat lifted pooled p95 by 43%. With 24 rounds this is the second
largest observation. During the same three consecutive rounds, the
baseline reached 13.263 ms and C++ reached 10.825 ms. Shared host
interference is plausible. The tail effect needs more samples.
Summed four-part merge medians changed by −0.03%, −0.02% and −0.25% in
the same host order. The EPYC MusicBrainz merge was slower in 19/24
matches. The sum of medians of paired insert plus merge times
fell by 0.52%, 0.04% and 0.96%. GEOROC and ChEMBL combined times rose
on both ARM hosts.

### Where the time went

Separate diagnostic builds used 12 balanced rounds per projection, or
192 individual inserts per SDK per host. Elapsed times and resource deltas
below sum four projection medians of four-insert batches. Each metric
is reduced independently. Hit checks are part of inventory. GC time is
the intersection of collection intervals with the scope being timed.
Worker time overlaps the caller and a collection can start on the worker
while the caller makes progress. These times cannot be added or treated
as stop-the-world durations.

| Native host | Hit checks, ms | Inventory, ms | GC in inventory, ms | GC in inserts, ms | Allocated in inserts, MiB |
| --- | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 4.077 → 3.432 | 23.994 → 23.763 | 3.015 → 3.699 | 6.184 → 5.951 | 50.23 → 47.35 |
| Graviton 5 | 1.265 → 0.943 | 8.599 → 8.367 | 2.513 → 2.549 | 5.371 → 4.821 | 50.13 → 47.29 |
| EPYC | 2.064 → 1.262 | 18.514 → 17.166 | 5.815 → 5.227 | 9.349 → 9.753 | 50.13 → 47.27 |

| Native host | Inventory minor faults | Insert minor faults | Collections overlapping inventory | Of those, started on worker | Collections overlapping inserts |
| --- | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 532.5 → 607 | 1,790 → 1,913 | 102 → 101 | 99 → 101 | 205 → 188 |
| Graviton 5 | 1,541.5 → 1,537 | 4,298.5 → 4,221 | 103 → 99 | 93 → 79 | 199 → 192 |
| EPYC | 1,572.5 → 1,489 | 4,957.5 → 3,933 | 126 → 108 | 113 → 100 | 198 → 196 |

The last three columns count events over all 192 inserts, without taking
medians. A preallocated Boehm callback was checked against the collector
count. A separate positive control touched 8 MiB and forced collection.
Process counters include both threads. No major faults occurred in the
measured SDK inserts. A minor fault does not imply a disk read. Linux
also supplied per-thread deltas. Caller samples spanning a migration
were excluded from thread-specific estimates. Darwin lacks the fault
split here and its pilot caller CPU deltas were unreliable. The C++ probe
records native write phases only.

Hit checks took 16–39% less time. Full validations still ran, and their
measured time increased on all three hosts. On Mac both inventory GC
time and minor faults increased despite fewer allocated bytes. These
data do not establish GC as the sole cause of the earlier inventory
increase. The worker can still run during inventory. Time waiting for
it after other work measured 11.88, 20.23 and 25.77 ms respectively.

### Alternative explanations and controls

A separate SDK experiment ran all 24 orders of four programs per case.
Two labels used the same baseline binary. Their median paired differences
ranged from −0.94% to +1.47%, so the small Graviton aggregate is within
the scale of control variation. With metadata reads alone, Mac medians
of paired differences against baseline ranged from −4.47% to −0.58%.
Adding the worker buffers and lock change together cost 1.25–4.47%
against that variant on Mac. On EPYC the same contrast saved 3.31%
on MTA and 3.62% on MusicBrainz. Graviton MusicBrainz gained 5.19%
while ChEMBL lost 2.22%. These contrasts cannot separate the effects
of the lock and the buffers. The bounded worker storage trades retained
memory for fewer allocations. Eager allocation and a larger 2 MiB
payload cache regressed individual workloads and were discarded.

A forced yield while holding the table or manifest lock exposed a
scheduler stall. The original lock and a build restoring only the old
manifest lock both exceeded the 10 s child deadline. The corrected
two-writer probe published 8,193 rows in two parts in 32 runs. In a
separate Mac test a process held the lock for at least 2 ms and wrote
12 tiny parts. Another process tried one insert. Across 42 matched
triplets, acquisition p50/p95 was 4.881/5.269 ms with the original
blocking call, 4.896/5.427 with Crystal's file lock and 37.158/70.477
with a rejected polling loop. Polling waited for all 12 parts 14 times.
The other waiters always acquired after one. This test gives no
general bound on wait time or fairness.

### Validation and repeat conditions

Every diagnostic SDK batch retained four inventories, 0/1/2/3 earlier
part admissions, 0/1/1/1 full prior-part validations and staged readback
of every new part. Both SDKs produced identical file trees including
merged parts. Their 16 inserted parts totaled 5,800,055 bytes compared
with 7,406,102 for C++. Official ClickHouse 27.1.1.2425 on Mac repeated
CHECK TABLE and ordered RowBinary comparisons for all 40 controls
(32 inputs and eight merged outputs). All three hosts matched those
physical controls.

Selected suites passed 391 cases on Mac and EPYC each and 345 on
Graviton with a 320 MiB limit and swap disabled. Mac also passed 26
release tests and 12 cases in each serial compatibility build. After
changing only the test watchdog's timeout cleanup, all nine affected
tests passed again on each host. Metadata tests cover replaced leaves,
symlinks, time and length changes, short and trailing data and the size
limit. A probe alternating 1,000 rejections with 1,000 hits left the
descriptor count unchanged. Worker cases check aliasing, initialization,
growth, cleanup after failure, reuse and byte identity with serial output.
Repeat these checks and the matched runs after changes to the runtime,
locks, metadata admission, scratch limits, workload or codec.

## Parallel verification of staged WidePart streams

The SDK can now verify the staged UInt64 and String streams at the
same time. Both readers compare the complete mark grid and decoded
data with the inputs. The caller checks the primary index before
publishing the part. A [new nonblocking lease](../docs/sdd/09-mergetree-performance.md#parallel-verification-of-staged-widepart-streams)
reuses the encoder worker. Busy and ineligible inserts keep the
sequential path.

### One writer

The common ancestor is `85b3bcd`. Both Mac SDK builds include the worker
wait correction in `83f718c`. This isolates the scheduling change there.
The Linux baseline is the common ancestor. Native Graviton and EPYC runs
used earlier candidate source trees (SHA-256 prefixes `f720866f` and
`bdada8ff`). Their active verifier and admission logic match the integrated
version. Differences are confined to inactive Darwin branches, an alias
for the runtime condition and, on EPYC, an explicit nil directory equal
to the default in Crystal 1.22.3. The archive includes the measured
patches and a source comparison. Neither Linux host reran the final
commit. The C++ control uses ClickHouse 27.1 at `5990dbacadd0`.

Each cell shows milliseconds for four local inserts, p50 / nearest-rank
p95 over two series of 12 balanced rounds after one warmup per series.
Each run starts a fresh process. Insert time includes worker startup,
admission, staging, verification and publication. Setup, merge and
external checks are excluded. The frozen UInt64 and String projections
contain 12,378 rows per MTA part, 30,053 for MusicBrainz, 5,878 for
GEOROC and 2,048 for ChEMBL.

| Host | Projection | Previous SDK | New SDK | C++ | SDK p50 change |
| --- | --- | ---: | ---: | ---: | ---: |
| Mac ARM64 | MTA | 14.283 / 15.216 | 13.589 / 14.295 | 6.575 / 7.107 | −4.86% |
| Mac ARM64 | MusicBrainz | 17.956 / 19.285 | 17.260 / 18.508 | 9.026 / 9.943 | −3.88% |
| Mac ARM64 | GEOROC | 25.793 / 30.937 | 25.473 / 30.253 | 16.491 / 19.655 | −1.24% |
| Mac ARM64 | ChEMBL | 16.230 / 17.265 | 15.619 / 16.260 | 10.634 / 10.928 | −3.76% |
| Graviton | MTA | 5.816 / 6.092 | 5.698 / 5.913 | 4.239 / 4.378 | −2.02% |
| Graviton | MusicBrainz | 9.469 / 12.027 | 9.107 / 14.416 | 6.780 / 7.848 | −3.83% |
| Graviton | GEOROC | 22.018 / 22.645 | 21.950 / 22.484 | 13.493 / 13.848 | −0.31% |
| Graviton | ChEMBL | 12.091 / 12.720 | 11.928 / 14.137 | 8.154 / 8.995 | −1.35% |
| EPYC | MTA | 9.985 / 10.181 | 9.274 / 9.460 | 5.831 / 6.070 | −7.12% |
| EPYC | MusicBrainz | 15.135 / 15.457 | 14.002 / 14.199 | 9.049 / 9.485 | −7.49% |
| EPYC | GEOROC | 30.458 / 31.066 | 30.029 / 30.484 | 17.146 / 17.429 | −1.41% |
| EPYC | ChEMBL | 17.776 / 17.994 | 17.280 / 18.469 | 10.330 / 10.441 | −2.79% |

The sum of four projection medians weights one batch per projection.
It is a description of this mix. Ranges below are the 2.5th and 97.5th
percentiles of 20,000 paired resamples within projection and series.
They measure sensitivity to these rounds only.

| Host | Previous ms | New ms | C++ ms | Change | Resampling range | New / C++ |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Mac ARM64 | 74.261 | 71.941 | 42.726 | −3.12% | −4.57% to −1.88% | 1.68× |
| Graviton | 49.394 | 48.683 | 32.666 | −1.44% | −2.61% to −0.62% | 1.49× |
| EPYC | 73.354 | 70.584 | 42.356 | −3.78% | −4.32% to −3.47% | 1.67× |

The new SDK won 73, 70 and 85 of 96 insert pairs against the previous
SDK respectively. C++ won all 288 against the new SDK. The MusicBrainz
and GEOROC changes on Mac and the GEOROC change on Graviton cross zero
under resampling. Insert p95 increased for MusicBrainz and ChEMBL on
Graviton and for ChEMBL on EPYC.

A separate 12-round control pinned all engines to one EPYC CPU.
Four insert medians summed to 86.917 → 88.737 ms (+2.09%), versus
42.270 ms for C++. Admission does not inspect CPU quotas.

### Including the following merge

Each combined measurement adds insert and merge times from the same
round before computing medians. The table shows the change relative
to the previous SDK, with paired resampling as above. Negative values
mean less time. The merge implementation did not change.

| Host | Merge change and range | Insert + merge change and range | Combined ms, previous → new | C++ ms |
| --- | ---: | ---: | ---: | ---: |
| Mac ARM64 | +0.24% (−0.74% to +1.43%) | −1.38% (−2.65% to −0.24%) | 163.609 → 161.357 | 87.250 |
| Graviton | +0.62% (+0.05% to +1.22%) | +0.01% (−0.73% to +0.51%) | 120.090 → 120.103 | 76.998 |
| EPYC | +0.44% (−0.06% to +1.13%) | −1.15% (−1.49% to −0.62%) | 181.051 → 178.960 | 103.557 |
| EPYC, one CPU | +0.79% (−0.87% to +2.22%) | +1.51% (+0.36% to +2.35%) | 195.046 → 197.986 | 102.914 |

Graviton shows no resolved benefit over the full cycle. The small
increase in merge time there remains unexplained. The Mac and multicore
EPYC runs show smaller gains over the full cycle than over inserts alone.

### Overlap and contention

Separate instrumented builds recorded 12 paired rounds per projection.
Readback includes drain. CPU is process time for the inserts. Overlap is
the intersection of the two readers' wall intervals. These quantities
cannot be added. All 180 eligible inserts per host acquired the worker.
The first ChEMBL part in each round fell below both parallel thresholds.

| Host | Readback ms, before → after | Process CPU ms, before → after | Overlap ms | Inserts with overlap |
| --- | ---: | ---: | ---: | ---: |
| Mac ARM64 | 19.212 → 15.550 | 117.886 → 121.840 | 5.156 | 180 / 192 |
| Graviton | 13.506 → 12.089 | 58.608 → 60.296 | 3.395 | 169 / 192 |
| EPYC | 19.051 → 16.213 | 108.584 → 107.818 | 4.631 | 180 / 192 |

An unrestricted verifier could take the encoder slot despite an active
second writer. Two synchronized ChEMBL writers on Mac went from 24.956
to 27.469 ms and encoder grants fell from 45 to 36 per 96 inserts.
The current check prefers serial verification while another pair writer
is active. A later arrival can still contend.

For two tables with simultaneous and 2 ms staggered inserts, the sums
of medians changed by +2.18% and −0.55% on Mac, +0.39% and +1.42% on
EPYC. Seven of eight EPYC medians were slower. Staggered EPYC MTA
encoder grants fell from 72 to 60 as verification took 12 leases.

A separate test used six offsets and two runs of the same baseline
binary. On Graviton two-writer ChEMBL was 10.5% slower than the first
baseline and 0.9% slower than its repeat. The repeat itself was 9.5%
slower than the first. With an insert beside a merge, GEOROC was 4.5%
and 3.1% slower than the two baselines and ChEMBL was 3.8% and 8.9%
slower. The paired resampling ranges for these four mixed comparisons
include zero. For the four-median sums on Graviton, the upper ends of
the ranges reach about +8% for two writers and +5.5% beside a merge.
The mixed test covered Mac and Graviton only. These short probes check
calls and row counts. They establish no general multi-writer speedup.

### Publication, integrity and limits

Concurrent writers exposed an Apple silicon lifetime problem in the
original encoder as well. A complete part appeared under an unintended
directory name. Keeping explicit references to selected inputs passed
an initial stress test but still failed 25 of 600 GEOROC trials,
including 15 process crashes. In one diagnostic binary with no explicit
roots, switching only the condition wait changed the result from 94
failures in 300 MusicBrainz trials to zero. A standalone release control
lost two of sixteen live references in each of ten standard waits and
none with the direct pthread wait. The [wait fix](../docs/sdd/09-mergetree-performance.md#worker-waits-on-apple-silicon)
keeps collection enabled. Keep it when reverting parallel readback.

On Mac the corrected candidate passed 600 GEOROC and 600 MusicBrainz
two-writer trials split between normal and frequent collection. Another
800 processes covered all four projections with two writers or a writer
beside a merge. Under frequent collection 100 insert-and-merge runs
also reproduced the expected physical trees. Both Linux snapshots
passed 300 high-GC MusicBrainz trials each. In 12 retention rounds the
Mac serial and parallel probes each retained one sampled key buffer
at the end with no growth and no sampled Strings. Graviton retained
neither. The intentionally held control retained Strings and keys.

The selected suites passed 407 cases on Mac, 358 on Graviton and 404
on EPYC. Mac also passed 47 release cases and 14 in each of two serial
configurations. Tests force overlap, inject single and simultaneous
faults, replace valid equal-sized frames and require cleanup and retry.
A differential probe matched serial and parallel acceptance on 79 edits
on Mac and EPYC. Both rejected 71 and accepted eight, including changes
to checksum bytes and version metadata. The staging contract checks
listed lengths, decoded keys, boundaries, String bytes and primary index.
It does not recompute every checksum.

One Mac loop went from 11 to 12 descriptor entries and stayed at 12 at
all five checkpoints. The cause of that one change is unresolved.
Three repeats had stable counts. In 12 additional processes `lsof`
found no staged files held at either boundary. Twenty further processes
matched descriptor numbers and types before and after 1,000 bad and
1,000 good validations each, with an open file as a positive control.

All three hosts matched the physical file trees. The 16 input parts
totaled 5,800,055 bytes for either SDK and 7,406,102 for C++ by file
inventory. Official ClickHouse 27.1.1.2425 on Mac passed CHECK TABLE and
ordered RowBinary checks on all 40 controls, including eight merged
outputs. Repeat these checks and the paired runs after changes to the
runtime, scheduling, admission, validator, hardware or workload.

## Oversized WidePart String buffers

The [String worker](../docs/sdd/09-mergetree-performance.md#oversized-widepart-string-buffers)
now returns temporary payload and frame storage to the Crystal allocator
after the last synchronous consumer. The baseline is `15ac191` on all
three hosts. Both SDK builds use Crystal 1.22.3 in release mode. The
third binary is the in-process C++ StorageMergeTree probe at ClickHouse
27.1 revision `5990dbacadd0f1d4cfbc52e5301140dd274fb90a`. This comparison
excludes the server, network, process startup, fixture loading and
subsequent merge. SDK insert time includes staged validation and publication.

The table shows elapsed milliseconds for four inserts, pooled medians
and the number of rounds faster than the old SDK. Each host ran two
series with one warm-up per projection and all six engine orders twice
per series. Negative changes mean lower latency. Mac used macOS ARM64,
Graviton used two Linux ARM64 vCPUs with a 320 MiB process group and
no group swap, and Linux x86-64 used CPUs 8–16 on a c7a.16xlarge.

| Host | Projection | Old SDK | New SDK | Change | CH 27.1 | Wins |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 14.93 | 14.83 | -0.66% | 7.10 | 15/24 |
| M2 Max | MusicBrainz | 18.51 | 18.79 | +1.55% | 9.80 | 13/24 |
| M2 Max | GEOROC | 27.03 | 25.58 | -5.35% | 17.28 | 19/24 |
| M2 Max | ChEMBL | 17.85 | 16.06 | -10.01% | 12.18 | 21/24 |
| Graviton | MTA | 5.67 | 5.75 | +1.49% | 4.27 | 11/24 |
| Graviton | MusicBrainz | 9.02 | 9.07 | +0.56% | 6.93 | 13/24 |
| Graviton | GEOROC | 21.93 | 20.50 | -6.50% | 13.59 | 20/24 |
| Graviton | ChEMBL | 11.96 | 11.31 | -5.46% | 8.07 | 24/24 |
| EPYC | MTA | 9.36 | 9.31 | -0.54% | 5.82 | 14/24 |
| EPYC | MusicBrainz | 14.05 | 13.98 | -0.49% | 9.00 | 17/24 |
| EPYC | GEOROC | 29.97 | 28.81 | -3.85% | 17.11 | 24/24 |
| EPYC | ChEMBL | 17.28 | 16.00 | -7.44% | 10.26 | 24/24 |

The sums of the four insert medians fell by 3.89%, 4.00% and 3.62%
in host order. GEOROC uses four 5,878-row marks with String payloads
of 1,197,371 to 2,561,132 bytes. The 95% bootstrap intervals for its
change were −8.71 to −1.51%, −7.74 to −5.31% and −5.02 to −3.27%.
These are percentiles of 20,000 resamples of matched rounds within each
series. They do not cover host-to-host variation. Mac had background
activity. Its second GEOROC series alone had a slightly higher candidate
median. Nearest-rank GEOROC p95 moved from 31.86 to 29.41 ms on Mac,
26.44 to 27.23 on Graviton and 31.39 to 29.60 on EPYC. No consistent
gain appeared for MTA or MusicBrainz. All twelve new SDK insert medians
remained above ClickHouse. A separate 12-round EPYC control pinned to
CPU 8 measured 36.53 → 34.56 ms for GEOROC, with C++ at 17.14 ms.

### Where the time went

A separate instrumented pair alternated order for 12 rounds per cell.
Each entry is the median of four-insert sums in milliseconds except
the collection count. Subtract frame acquisition from the enclosing
payload interval inside each sample before reduction. The remaining
payload time includes match search, encoding and frame checksum.
The worker overlaps insert admission, key writing and metadata.
Collection time is process-wide and can overlap any of these intervals.

| Host | Payload excluding frame acquisition | Both buffer acquisitions | Wait for worker | Staged readback | Collections | GC time |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 17.09 → 16.96 | 3.50 → 2.22 | 11.48 → 9.99 | 9.08 → 7.54 | 7 → 2 | 3.94 → 1.29 |
| Graviton | 11.28 → 11.28 | 2.85 → 2.45 | 12.48 → 12.57 | 5.32 → 3.82 | 6.5 → 2 | 2.40 → 0.81 |
| EPYC | 13.69 → 13.77 | 5.64 → 6.64 | 15.52 → 18.28 | 7.29 → 4.83 | 8 → 2 | 4.95 → 1.34 |

String payload encoding remains the longest individual operation.
The change reduced collection pressure and readback time without
accelerating the LZ4 match finder. On EPYC worker minor faults rose
from 1,356 to 2,806 and waiting increased. EPYC insert medians changed
from 6.92 / 7.10 / 7.58 / 8.91 to 6.37 / 5.92 / 6.76 / 10.23 ms.
The last insert grew slower even though the batch improved. Graviton's
last insert fell from 7.07 to 6.56 ms. These diagnostics cannot
attribute the entire elapsed difference to one cause. A rejected
`calloc` variant with an explicit wipe also reduced collections but
lost all 24 EPYC GEOROC pairs. Probe reordering did not yield a portable
byte-identical codec improvement.

A separate scratch-only test touched both buffers at the largest
eligible mark (4 MiB raw). After 16 additional large pairs and 32 small
pairs, median resident MiB over four fresh processes changed from
29.76 to 11.97 on Mac, 32.26 to 11.53 on Graviton and 30.28 to 13.45
on EPYC. After just one large pair and 32 small pairs EPYC rose from
12.98 to 13.43 MiB. In the actual instrumented GEOROC batch the
median GC heap after insert four on EPYC grew from 19.06 to 27.86 MiB.
The idle buffer limit does not bound process RSS. The subsequent merge
inherits the changed heap state. Its implementation is unchanged and
its timings cannot establish an independent merge optimization.

A separate GEOROC control used eight matched pairs of long-lived SDK
processes per host, alternating launch order. Each process wrote,
merged, reopened and verified 21 fresh tables. Reduce cycles 2–21 to
one median insert time per process, then compare the eight pairs.
On Mac, the median fell from 24.532 to 22.795 ms (−7.08%). On Graviton
it fell from 20.905 to 19.959 ms (−4.52%). The candidate won every
pair on each host. Four additional instrumented pairs on Graviton
showed median worker minor faults per batch of 1,709 → 1,932.5 on
cycle one and 2 → 6.5 thereafter, with intermittent spikes. The
median heap after the fourth insert in cycles 2–21 grew from 47.11 to
51.33 MiB. No corresponding long-lived EPYC run was made.

Both SDKs matched the same file tree for each of 16 input and four
merged parts in every measured batch. Official ClickHouse 27.1.1.2425
on Mac repeated CHECK TABLE and ordered RowBinary checks for the 20
SDK and 20 C++ controls. A separate native liblz4 decoder recovered
all 31 test inputs. Deliberately erasing a large payload just before
raw hashing made the two-mark retry differ from serial output in the
checksum file. A Mac probe substituted private mappings for the
oversized buffers and protected each retired mapping with PROT_NONE.
It verified permissions on all eight buffers and a control page. The
four inserts, merge and full readback reproduced all 72 table files.
This exercises the observed lifetimes with a different allocator.
Repeat comparisons after changes to GC, scheduling,
scratch ownership, the codec, hardware or the fixtures.

## Rechecking active Wide parts

The previous catalog could evict valid readers as directory order changed.
The revised insert retains up to eight active readers and can recheck them
while the writer validates new and overflow parts. Both paths still compare
the live metadata bytes. See the [scheduling and failure rules](../docs/sdd/09-mergetree-performance.md#rechecking-active-wide-parts).

Compare CrystalClick at `07f04e3`, the revised catalog and native ClickHouse
27.1 at `5990dbacadd0f1d4cfbc52e5301140dd274fb90a`. Use the two offline
probes in this repository, with one writer and no competing scans. The
Crystal 1.22.3 release builds use `-Dwide_string_view -Dwide_compare_probe
-Dwide_batch_compare`. The C++ probe uses StorageMergeTree. Measure the
sum of insert calls, excluding fixture loading, startup, merge, scan and
verification. The probes have different publication contracts. There is
no server, network or power-loss test in these timings.

For each dataset keep four sorted source runs. Trim an equal number of
rows from each run so the total divides by 16. Split each run into one,
two or four contiguous parts. All shapes keep the same ordered bytes and
row counts of 49,504 MTA, 120,208 MusicBrainz, 23,504 GEOROC and 8,192
ChEMBL. Run on macOS M2 Max, Linux Graviton Neoverse-V3 (CPUs 0–1) and
Linux EPYC (CPUs 8–16). Each cell has one excluded warm-up per engine
and 12 fresh-process triplets in randomized cell order. Use each of the
six engine orders twice. Check every key and payload after merge. All
1,296 measured runs matched the reference input and merged file trees
for their own engine, including the Linux ClickHouse runs.

Times are per-engine medians in milliseconds. Time saved is 100 times
one minus the median paired new/baseline ratio. New/CH is the median
paired new/ClickHouse ratio. These can differ from ratios of independent
medians. Positive savings favor the revised catalog. ClickHouse had
lower median insert time in all 36 cells.

| Parts | Median time saved | Faster cells | Faster pairs | Median new/CH |
| ---: | ---: | ---: | ---: | ---: |
| 4 | -0.45% | 5/12 | 61/144 | 1.55× |
| 8 | +5.30% | 10/12 | 103/144 | 1.58× |
| 16 | +17.79% | 11/12 | 135/144 | 2.49× |

Each host and dataset has equal weight in the summary. At 16 parts the
GEOROC result on Graviton split 6/12, despite faster catalog checks.
At four parts on EPYC, GEOROC lost 12/12 in the main comparison. A
separate fresh boot with identical SDK binaries, CPUs and file checks
repeated the four-part comparison in 20 balanced pairs per dataset.
The paired savings and wins were MTA +1.58% (14/20), MusicBrainz
+1.00% (15/20), GEOROC −3.41% (2/20) and ChEMBL −1.39% (3/20).
Keep this replay separate from the three-engine matrix. A one-CPU EPYC
control with six triplets per cell, where catalog overlap stays off, gave
−0.16%, +0.03% and +6.02% for 4, 8 and 16 parts respectively.

| Host | Dataset | Parts | Before | After | CH 27.1 | Time saved | Wins | New/CH |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 4 | 12.79 | 12.29 | 6.61 | +3.51% | 8/12 | 1.84× |
| M2 Max | MTA | 8 | 32.91 | 28.97 | 10.01 | +11.50% | 10/12 | 2.86× |
| M2 Max | MTA | 16 | 88.75 | 74.95 | 18.92 | +17.33% | 12/12 | 3.74× |
| M2 Max | MusicBrainz | 4 | 15.83 | 15.26 | 9.08 | +2.80% | 9/12 | 1.67× |
| M2 Max | MusicBrainz | 8 | 29.00 | 24.69 | 12.63 | +14.10% | 12/12 | 1.99× |
| M2 Max | MusicBrainz | 16 | 90.72 | 73.23 | 20.29 | +19.19% | 12/12 | 3.57× |
| M2 Max | GEOROC | 4 | 22.54 | 22.68 | 15.44 | +0.96% | 8/12 | 1.46× |
| M2 Max | GEOROC | 8 | 28.60 | 26.76 | 19.85 | +9.36% | 11/12 | 1.35× |
| M2 Max | GEOROC | 16 | 77.23 | 61.18 | 27.70 | +20.60% | 12/12 | 2.23× |
| M2 Max | ChEMBL | 4 | 13.83 | 13.95 | 10.38 | -0.16% | 5/12 | 1.35× |
| M2 Max | ChEMBL | 8 | 27.79 | 24.48 | 14.56 | +11.73% | 11/12 | 1.67× |
| M2 Max | ChEMBL | 16 | 79.06 | 68.88 | 22.60 | +13.96% | 11/12 | 3.06× |
| Graviton | MTA | 4 | 5.57 | 5.70 | 4.40 | -2.48% | 3/12 | 1.31× |
| Graviton | MTA | 8 | 11.40 | 11.48 | 6.15 | +1.58% | 8/12 | 1.86× |
| Graviton | MTA | 16 | 27.15 | 25.14 | 9.57 | +7.73% | 12/12 | 2.61× |
| Graviton | MusicBrainz | 4 | 9.01 | 9.07 | 7.02 | -0.83% | 5/12 | 1.29× |
| Graviton | MusicBrainz | 8 | 12.24 | 12.40 | 8.77 | -0.79% | 3/12 | 1.41× |
| Graviton | MusicBrainz | 16 | 31.80 | 29.19 | 12.44 | +7.85% | 12/12 | 2.36× |
| Graviton | GEOROC | 4 | 20.42 | 21.07 | 13.69 | -3.19% | 0/12 | 1.54× |
| Graviton | GEOROC | 8 | 22.75 | 22.48 | 15.78 | +0.62% | 6/12 | 1.42× |
| Graviton | GEOROC | 16 | 29.19 | 28.96 | 19.27 | -1.06% | 6/12 | 1.47× |
| Graviton | ChEMBL | 4 | 11.46 | 11.43 | 8.16 | +1.05% | 8/12 | 1.39× |
| Graviton | ChEMBL | 8 | 13.08 | 13.17 | 10.14 | +1.66% | 8/12 | 1.30× |
| Graviton | ChEMBL | 16 | 24.38 | 23.89 | 13.61 | +4.39% | 10/12 | 1.76× |
| EPYC | MTA | 4 | 9.07 | 9.30 | 5.82 | -0.74% | 6/12 | 1.60× |
| EPYC | MTA | 8 | 22.03 | 20.06 | 8.38 | +9.15% | 12/12 | 2.39× |
| EPYC | MTA | 16 | 60.80 | 48.78 | 13.99 | +19.80% | 12/12 | 3.48× |
| EPYC | MusicBrainz | 4 | 13.94 | 13.86 | 8.96 | +0.68% | 8/12 | 1.55× |
| EPYC | MusicBrainz | 8 | 21.15 | 19.25 | 11.88 | +8.94% | 12/12 | 1.62× |
| EPYC | MusicBrainz | 16 | 65.51 | 53.52 | 17.51 | +18.25% | 12/12 | 3.06× |
| EPYC | GEOROC | 4 | 27.16 | 28.51 | 17.04 | -4.90% | 0/12 | 1.68× |
| EPYC | GEOROC | 8 | 30.85 | 30.94 | 20.13 | +0.22% | 6/12 | 1.53× |
| EPYC | GEOROC | 16 | 54.02 | 43.67 | 25.82 | +20.24% | 12/12 | 1.69× |
| EPYC | ChEMBL | 4 | 15.81 | 15.98 | 10.28 | -1.20% | 1/12 | 1.56× |
| EPYC | ChEMBL | 8 | 19.69 | 19.71 | 13.27 | -0.90% | 4/12 | 1.48× |
| EPYC | ChEMBL | 16 | 55.07 | 42.62 | 18.84 | +23.02% | 12/12 | 2.26× |

### GEOROC catalog time inside insert

Instrument only the locked inventory call on the ordinary insert path.
Count calls to full part validation, excluding later scans. Use a separate
warm-up and 12 balanced SDK pairs per shape. Encoding may overlap this
interval, so adding it to the other phase times would double count work.

| Host | Parts | Before, ms | After, ms | Time saved | Full before | Full after |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 4 | 5.82 | 5.34 | +9.21% | 3 | 3 |
| M2 Max | 8 | 16.52 | 13.04 | +22.25% | 7 | 7 |
| M2 Max | 16 | 59.18 | 45.81 | +23.35% | 40 | 36 |
| Graviton | 4 | 1.87 | 2.03 | -5.88% | 3 | 3 |
| Graviton | 8 | 5.17 | 4.71 | +9.57% | 7 | 7 |
| Graviton | 16 | 16.91 | 15.14 | +10.15% | 39 | 36 |
| EPYC | 4 | 4.96 | 4.19 | +21.41% | 3 | 3 |
| EPYC | 8 | 9.74 | 7.80 | +19.82% | 7 | 7 |
| EPYC | 16 | 36.91 | 25.94 | +29.80% | 42 | 36 |

At 16 parts all 120 visits remain. The revised path makes 36 full
admissions and 84 exact live rechecks on these fixtures. All 24 tested
equal-size edits with restored timestamps failed before publication.
Removing only the metadata equality check in an isolated control let
all 18 cached edits through. Six uncached edits still failed. The
retained-reader limit and the 256 KiB metadata bound are unchanged.

Rerun the catalog regression checks with
`crystal spec -Dcrystal_click_test_failpoints spec/catalog_generation_repeat_spec.cr spec/wide_catalog_parallel_spec.cr spec/wide_insert_generation_spec.cr`.
Repeat the comparison when fixtures, runtime, storage, CPU availability,
cache policy or reader validation change. Fresh processes and one writer
limit extrapolation to long-lived or contended tables.

## Large String frames on EPYC

The [catalog comparison](#rechecking-active-wide-parts) found a repeatable
four-part GEOROC insert regression on EPYC. The earlier and regressed
controls here are the same release binaries, from `07f04e3` and
`a3185b0` respectively. The revision changes the initial LZ4 destination
capacity for eligible String worker marks. It keeps the catalog checks.

### Isolating the fourth insert

The two SDK controls took 27.058 and 28.340 ms in 16 fresh-process pairs.
Shifting the executable code by 16, 32 or 48 bytes retained a slowdown.
Disabling just the catalog helper inside one diagnostic binary changed
paired time by only 0.10% in 24 pairs. It did not recover the lost time.

Instrumenting both controls separately localized the increase to the
last String frame. The following are medians over 16 GEOROC runs per
build. The catalog and worker can overlap. Each duration includes its
own nested work and must not be added to the other rows.

| Diagnostic | Original | Catalog |
| --- | ---: | ---: |
| Four inserts, ms | 27.044 | 28.116 |
| Fourth insert, ms | 8.212 | 9.241 |
| Fourth inventory, ms | 1.818 | 1.730 |
| Fourth worker frame allocation, ms | 0.754 | 1.764 |
| Fourth worker minor page faults | 220 | 855.5 |
| Heap grew by 8 MiB during fourth insert | 0/16 | 10/16 |

The 2,559,963-byte raw mark requested a 2,570,029-byte literal-sized
destination. Relinking the original objects with a wrapper around large
`GC_malloc_atomic` calls showed an 8 MiB heap increase during that request
in 2/12 original and 10/12 regressed processes. Heap size is process-wide.
The wrapper adds overhead and changes layout. These probes identify
sensitivity to allocation size and heap state. They do not isolate which
earlier catalog operation changed the allocator's choice.

A first implementation split the match loop into a separate method.
It avoided growth at the large allocation but still cost 3.38% against
the original in 36 paired trials. Rejecting it matters because a smaller
allocation alone does not establish an insert improvement. Keep the
existing loop and allow one bounded retry. A second sample in the middle
of the block filters out weak inputs with a repetitive prefix. See the
[buffer lifetime and fallback rules](../docs/sdd/09-mergetree-performance.md#compact-string-frame-attempt).

### Matched write comparison

Use the [same fixtures, hosts, CPU limits, build flags and measurement
scope](#rechecking-active-wide-parts). Each of 36 cells has one excluded
warm-up per engine and 12 measured four-engine rounds. Balance all four
positions and every pair's relative order in each cell. The 1,728 measured
fresh processes checked the ordered output and matched their respective
frozen per-part and merged file trees, including native ClickHouse 27.1
at `5990dbacadd0f1d4cfbc52e5301140dd274fb90a`. There is one writer
with no competing readers. INSERT includes the SDK's staged checks and
excludes process startup, fixture loading, subsequent merge, scan and
post-merge verification. The publication contracts differ.

Times are independent medians in milliseconds. Positive savings are
100 × median(1 − revised/control) in matched rounds. Wins compare the
revision against the catalog build. Revised/CH is the median paired
time ratio, with values above one favoring ClickHouse.

The EPYC four-part GEOROC revision saved **4.47%** against the
regressed catalog build and **0.47%** against the original. It won
12/12 and 9/12 pairs respectively. In a separate trace on the final
objects the same large allocation coincided with 8 MiB of heap growth
in 4/12 original and 12/12 catalog processes. The revised 1,285,014-byte
request did so in 0/12. The original's frequency varies across traces.

The median change against the catalog build over all 36 cells was
effectively zero, with 18 cells faster. ClickHouse recorded lower
median write time in all 36 cells. Weighting the 12 host/dataset
combinations equally at each part count gives the following results.

| Parts | vs catalog | vs original | Revised/CH |
| ---: | ---: | ---: | ---: |
| 4 | +0.31% | +1.34% | 1.51× |
| 8 | +0.51% | +5.95% | 1.55× |
| 16 | −0.20% | +17.30% | 2.60× |

| Host | Dataset | Parts | Original | Catalog | Revised | CH 27.1 | vs catalog | Wins | vs original | Revised/CH |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 4 | 12.02 | 11.82 | 11.75 | 6.06 | -0.17% | 6/12 | +2.42% | 1.94× |
| M2 Max | MTA | 8 | 31.74 | 28.98 | 29.27 | 9.75 | -0.82% | 5/12 | +8.29% | 2.98× |
| M2 Max | MTA | 16 | 86.85 | 70.32 | 72.03 | 17.61 | -3.01% | 4/12 | +16.56% | 4.06× |
| M2 Max | MusicBrainz | 4 | 15.19 | 14.86 | 14.94 | 8.40 | -1.09% | 4/12 | +1.64% | 1.76× |
| M2 Max | MusicBrainz | 8 | 28.70 | 25.81 | 26.04 | 12.06 | +2.82% | 7/12 | +10.18% | 2.17× |
| M2 Max | MusicBrainz | 16 | 87.63 | 70.94 | 71.93 | 19.05 | -1.86% | 4/12 | +17.78% | 3.75× |
| M2 Max | GEOROC | 4 | 22.09 | 22.06 | 21.38 | 15.07 | +3.01% | 12/12 | +3.77% | 1.41× |
| M2 Max | GEOROC | 8 | 28.30 | 25.63 | 26.07 | 19.15 | -1.71% | 3/12 | +7.79% | 1.38× |
| M2 Max | GEOROC | 16 | 75.72 | 60.25 | 60.73 | 26.20 | +0.39% | 7/12 | +19.92% | 2.31× |
| M2 Max | ChEMBL | 4 | 13.51 | 13.60 | 13.66 | 10.01 | -0.59% | 5/12 | -1.85% | 1.36× |
| M2 Max | ChEMBL | 8 | 25.90 | 23.16 | 23.24 | 13.70 | +0.47% | 7/12 | +11.36% | 1.68× |
| M2 Max | ChEMBL | 16 | 78.63 | 62.87 | 61.63 | 21.15 | +0.07% | 7/12 | +21.49% | 2.93× |
| Graviton | MTA | 4 | 5.69 | 5.78 | 5.69 | 4.36 | -1.58% | 4/12 | +2.28% | 1.33× |
| Graviton | MTA | 8 | 11.60 | 11.70 | 11.92 | 5.99 | -0.09% | 5/12 | -0.85% | 1.96× |
| Graviton | MTA | 16 | 27.29 | 25.13 | 25.12 | 9.29 | -0.18% | 6/12 | +7.46% | 2.72× |
| Graviton | MusicBrainz | 4 | 8.99 | 9.06 | 9.05 | 6.87 | +0.49% | 7/12 | -0.24% | 1.32× |
| Graviton | MusicBrainz | 8 | 12.44 | 12.32 | 12.48 | 8.65 | -1.00% | 4/12 | +0.91% | 1.44× |
| Graviton | MusicBrainz | 16 | 31.63 | 29.34 | 29.85 | 12.20 | -1.56% | 1/12 | +5.77% | 2.48× |
| Graviton | GEOROC | 4 | 20.65 | 21.11 | 20.46 | 13.56 | +2.93% | 11/12 | +0.64% | 1.51× |
| Graviton | GEOROC | 8 | 22.77 | 22.48 | 21.84 | 15.66 | +2.79% | 10/12 | +3.48% | 1.39× |
| Graviton | GEOROC | 16 | 29.49 | 29.38 | 28.95 | 19.17 | +3.59% | 8/12 | +2.12% | 1.50× |
| Graviton | ChEMBL | 4 | 11.45 | 11.37 | 11.31 | 8.03 | +1.76% | 9/12 | +2.69% | 1.39× |
| Graviton | ChEMBL | 8 | 13.08 | 13.41 | 13.13 | 9.93 | +2.83% | 8/12 | +0.00% | 1.34× |
| Graviton | ChEMBL | 16 | 24.46 | 24.15 | 23.87 | 13.23 | -0.11% | 6/12 | +2.18% | 1.82× |
| EPYC | MTA | 4 | 9.50 | 9.30 | 9.16 | 5.86 | +0.13% | 6/12 | +3.14% | 1.57× |
| EPYC | MTA | 8 | 22.43 | 20.73 | 20.71 | 8.45 | +0.55% | 6/12 | +7.88% | 2.45× |
| EPYC | MTA | 16 | 62.06 | 49.57 | 49.69 | 14.04 | -0.22% | 5/12 | +19.97% | 3.53× |
| EPYC | MusicBrainz | 4 | 14.13 | 13.88 | 14.03 | 8.97 | -0.33% | 6/12 | +0.42% | 1.57× |
| EPYC | MusicBrainz | 8 | 21.42 | 19.45 | 19.42 | 11.96 | +0.07% | 7/12 | +8.86% | 1.62× |
| EPYC | MusicBrainz | 16 | 66.52 | 54.40 | 54.58 | 17.52 | -0.07% | 4/12 | +18.06% | 3.12× |
| EPYC | GEOROC | 4 | 27.27 | 28.37 | 27.14 | 17.04 | +4.47% | 12/12 | +0.47% | 1.59× |
| EPYC | GEOROC | 8 | 30.73 | 31.26 | 29.51 | 20.21 | +5.47% | 12/12 | +4.11% | 1.46× |
| EPYC | GEOROC | 16 | 54.70 | 44.27 | 45.25 | 26.01 | -3.58% | 2/12 | +16.81% | 1.74× |
| EPYC | ChEMBL | 4 | 15.84 | 15.93 | 15.62 | 10.30 | +1.46% | 9/12 | +1.03% | 1.52× |
| EPYC | ChEMBL | 8 | 19.64 | 20.04 | 19.76 | 13.31 | +1.16% | 9/12 | -0.44% | 1.48× |
| EPYC | ChEMBL | 16 | 55.46 | 42.91 | 43.26 | 19.06 | -1.78% | 4/12 | +22.07% | 2.26× |

### Replays and limits

Keep the following SDK comparisons separate from the four-engine matrix.
In 36 further EPYC GEOROC four-part triplets with the same binaries, the
revision saved 4.58% against the catalog build (34/36) and 0.90% against
the original (27/36). The three medians were 27.67 ms original, 28.75 ms
catalog and 27.50 ms revised.

A fresh EPYC boot and an additional M2 Max run each covered GEOROC at
four and eight parts and all four datasets at sixteen parts. Use six
blocks of the six SDK permutations per cell. Check all rows and files
again. The largest EPYC loss in the main series, GEOROC at sixteen
parts, split evenly on replay. The M2 Max loss on GEOROC at eight parts
persisted. Neither result supports a uniform speedup.

| Host | Dataset | Parts | Original | Catalog | Revised | vs catalog | Wins | vs original |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| EPYC | GEOROC | 4 | 27.21 | 28.42 | 27.00 | +4.84% | 36/36 | +0.75% |
| EPYC | GEOROC | 8 | 30.64 | 31.00 | 29.57 | +4.73% | 36/36 | +3.54% |
| EPYC | MTA | 16 | 60.96 | 48.90 | 48.76 | +0.30% | 23/36 | +20.01% |
| EPYC | MusicBrainz | 16 | 64.95 | 52.91 | 52.96 | -0.16% | 15/36 | +18.60% |
| EPYC | GEOROC | 16 | 53.53 | 44.62 | 44.62 | +0.01% | 18/36 | +17.50% |
| EPYC | ChEMBL | 16 | 54.34 | 42.62 | 42.53 | +0.37% | 20/36 | +21.62% |
| M2 Max | GEOROC | 4 | 21.78 | 22.00 | 21.22 | +2.35% | 32/36 | +1.67% |
| M2 Max | GEOROC | 8 | 28.01 | 25.64 | 25.96 | -1.41% | 9/36 | +7.08% |
| M2 Max | MTA | 16 | 84.99 | 69.84 | 69.06 | +0.41% | 21/36 | +18.12% |
| M2 Max | MusicBrainz | 16 | 85.76 | 69.70 | 70.24 | -0.20% | 16/36 | +18.75% |
| M2 Max | GEOROC | 16 | 75.15 | 59.77 | 60.13 | -0.76% | 16/36 | +20.16% |
| M2 Max | ChEMBL | 16 | 76.93 | 61.46 | 61.36 | -0.27% | 16/36 | +19.90% |

The extra sample is a heuristic. In 50 matched release pairs on M2 Max,
a 1 MiB mark with a repetitive first eighth and a random suffix took
1.03× the full-buffer encoder time. Adding just 1 KiB of repeated
bytes at the midpoint fooled both samples and forced a retry, taking
1.93×. These are isolated encode and cleanup times. The full writer
includes additional work. Random data without the prefix took 1.00×.
The 64-mark differential check covered the threshold, reuse and the
4 MiB maximum with identical frame bytes, decoded bytes and unchanged
inputs. A separate release probe checked every byte after wiping and
before freeing the abandoned temporary, raw payload and replacement
frame on the retry path.

Run the focused checks from the repository root.

```sh
crystal spec -Dcrystal_click_test_failpoints \
  spec/wide_parallel_compression_spec.cr \
  spec/wide_parallel_readback_spec.cr \
  spec/wide_worker_wait_spec.cr \
  spec/catalog_generation_repeat_spec.cr \
  spec/wide_catalog_parallel_spec.cr \
  spec/wide_insert_generation_spec.cr
```

Recheck both controls and the native probe after changes to the compiler,
allocator, compression, catalog, storage, CPU allocation or input shape.
These tests cover local cooperating writers and immutable published
parts. They do not simulate power loss or sustained contention.

## Eight GEOROC parts on M2 Max

One writer inserted 23,504 rows in eight parts of 2,938 rows each.
The catalog control was `a3185b0e`, the compact frame control was
`89dc7496`, and the candidate changed two metadata writes. All three
used the same Crystal 1.22.3 release probe. ClickHouse 27.1 used the
native StorageMergeTree probe at `5990dba`. Positive savings below mean
less time in the candidate. All savings are medians of matched
`100 × (1 − after / before)` observations unless stated otherwise.

### What changed in the eighth insert

The two frozen SDK binaries reproduced a 1.49% loss in 60 fresh pairs
on the M2 Max. Catalog took 27.52 ms and compact took 27.88 ms by
separate medians. Compact won 16 pairs. In a separate single-binary
comparison, switching from full capacity to the compact attempt cost
2.09% in 36 matched runs. Keeping the midpoint sample with a full
frame gave a 0.52% saving over full without the sample. All eight
ordinary String marks fit the compact attempt in the profile. No
second compression pass occurred.

The largest mark was last, about 1.69 MB of raw Strings. In 24
instrumented pairs, total insert allocations fell from 26.29 to
22.85 MB, yet the median number of collections during the inserts
rose from two to three. In this series a collection overlapped the
last insert in
3 of 24 catalog runs and 17 of 24 compact runs. That insert took
4.94 and 5.24 ms respectively. Time in collections increased by
0.42 ms by paired median. Phase timings overlap across threads.
The profile changed the measured loss to 0.34%.

Two process-local diagnostics moved collections out of the timed
window. In 48 pairs per condition the compact change went from
−1.05% under normal settings to −0.20% with collection disabled and
+0.19% with a 256 MiB initial heap. Instrumented controls confirmed
zero collections during both diagnostic windows. These probes support
a change in collection timing on this Mac. They do not isolate every
allocator or scheduling effect. The shipped writer leaves GC settings,
compression, bounds, wipes and catalog checks unchanged.

### Removing single-write buffers

The ordinary writer holds the complete contents of six text files
per part. Passing each string's byte view to `File.write` skips Crystal's
32 KiB output buffer for small strings. This avoids 192 KiB per part
or 1.5 MiB across eight parts. The two [shared helpers](../src/crystal-click/internal/wide_part_writer.cr)
still close each file and hash the same bytes when required. No new
cache or helper thread is needed. The seventh metadata file,
`checksums.txt`, keeps its streaming writer. A separate probe observed
the output buffers on eight one-row parts. All 48 writes allocated
32 KiB each with the compact control and none did after the change.

In a separate 24-pair profile, the paired median reduction was 1.57 MB
of allocation, 0.11 ms in metadata and 0.33 ms in collections. The
median count fell from four to three. In this series the same compact
binary saw collections in the last insert in 23 of 24 runs, and the
revised writer in all 24. The change does not prevent that overlap.
Collections during inserts two and seven occurred in five and eight
compact runs respectively, and in zero revised runs for either insert.
The difference between series also cautions against treating the
collection schedule as deterministic. The exploratory
48-triplet screen gave +1.46% against compact and −0.06% against
catalog. That screen, the initial reproduction and all instrumented
runs are excluded from the primary comparison.

### Primary comparison and counterchecks

Before reading the validation results, we specified 180 fresh matched
triples in sequences of 60 and 120. Each six-round block included all
launch orders of the three SDKs. The 95% intervals below use 20,000
percentile bootstrap resamples of the 30 complete blocks. No measured
rounds were removed. These intervals describe variation across the
observed blocks. They cannot correct for changes in the background
workload or establish a population result for other Macs.

| Comparison | Paired saving | 95% interval | Wins |
| --- | ---: | ---: | ---: |
| Compact vs catalog | −2.37% | −4.29% to −0.12% | 75/180 |
| Revised vs compact | +1.64% | −0.24% to +4.26% | 102/180 |
| Revised vs catalog | −0.36% | −3.35% to +2.53% | 89/180 |

The two sequences gave +1.06% and +2.31% against compact. The ratio
of summed durations implied +5.34% with an interval from −2.53% to
+12.35%. In the second sequence 142 of 360 measurements exceeded
45 ms, versus 10 of 180 in the first sequence and none of 120 during
the initial reproduction. The last ten blocks included a block with a
137 ms median. The primary comparison failed both precision targets.
The lower bound against compact did not clear zero and the lower
bound against catalog did not clear −1.49%, the initial loss.

After that result, a separate load-controlled follow-up targeted
240 new triples within 15 minutes. Before each block of six triples,
six fresh compact-only probes had to have a median no higher than
30.5 ms, a median absolute deviation no greater than 4% of the median,
and at least five times no higher than 32 ms. No candidate time entered
this decision. We retained all started blocks even if load increased.
40 of 133 preflights admitted blocks. The original
180-triplet 97.5% intervals were −0.42% to +4.87% against compact
and −3.60% to +2.87% against catalog. The wider intervals account
for looking at a second sample. They do not adjust for every other
comparison in the study.

Across the 240 additional triples, revised vs compact was +0.83%
(−1.01% to +1.98%), revised vs catalog was −0.01%
(−0.69% to +0.67%) and compact vs catalog was −0.55%
(−1.32% to +0.73%). Intervals here use the 97.5% block bootstrap.
The compact-only preflight could warm one executable. In each block's
first round, savings against compact were +0.67% by median,
versus +0.83% in the remaining rounds. The corresponding
revised vs catalog figures were +0.81% and −0.16%.
Compact vs catalog gave −0.49% and −0.55%.

Of the 720 individual times, 23 still exceeded 45 ms and the maximum
was 140.47 ms. The two halves gave +0.23% and +1.46% against compact.
The saving by summed duration was +0.13%.

In the follow-up, both the revised writer and the unchanged compact
build exclude a loss as large as the initial 1.49% against catalog.
That result cannot be attributed to the metadata change. Neither
series establishes a cold speedup over compact. The reason to keep
the change is the directly observed reduction in allocations.

Separate p95 insert times for catalog, compact and revised were
113.14, 117.57 and 111.60 ms in the primary comparison and 42.12,
39.76 and 36.59 ms in the follow-up. These use linear interpolation
at 95% of the distance between the first and last ranks. The large
shift across series limits conclusions about tail latency.

A separate 18-triplet comparison kept each process alive for 12
complete insert, merge and verification cycles. Discard the first
cycle, take the median of the remaining 11 in each process and pair
those medians. Against compact, the change was −0.12% with 9 of 18
wins and a process-triplet bootstrap interval from −8.95% to +6.69%.
There is no demonstrated sustained gain.

### Matched four-engine comparison

The four frozen projections used 49,504 MTA, 120,208 MusicBrainz,
23,504 GEOROC and 8,192 ChEMBL rows. Split the same four stably
sorted runs into 4, 8 or 16 parts. Each cell excludes one warmup
per engine and retains 12 fresh-process rounds balanced for launch
order and precedence. Times are separate medians in milliseconds.
Wins and ratios use paired rounds. Insert includes native checks and
excludes startup, fixture loading, merge, scan and final verification.
The SDK and ClickHouse have different publication contracts.

Hosts were macOS M2 Max without process pinning, Linux Graviton
Neoverse-V3 on CPUs 0–1 and Linux EPYC on CPUs 8–16. All 1,728
measured runs and 144 warmups passed the ordered row oracle and the
engine-specific reference tree checks. Every SDK tree matched the
other SDKs. The ClickHouse trees also matched their own reference on
all hosts. No files are required to match across the two formats.

| Host | Dataset | Parts | Catalog | Compact | Revised | ClickHouse 27.1 | vs compact | Wins | vs catalog | Revised/CH |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 4 | 12.13 | 12.53 | 12.17 | 6.50 | +0.03% | 6/12 | +1.15% | 1.90× |
| M2 Max | MTA | 8 | 29.70 | 30.31 | 29.43 | 10.16 | +0.01% | 6/12 | +1.66% | 2.88× |
| M2 Max | MTA | 16 | 75.53 | 77.63 | 75.15 | 18.76 | +2.88% | 8/12 | +2.49% | 3.91× |
| M2 Max | MusicBrainz | 4 | 15.39 | 15.33 | 15.66 | 9.19 | -0.47% | 6/12 | -3.06% | 1.77× |
| M2 Max | MusicBrainz | 8 | 25.71 | 26.22 | 25.45 | 12.60 | +3.09% | 9/12 | -0.05% | 2.04× |
| M2 Max | MusicBrainz | 16 | 72.16 | 73.58 | 71.56 | 19.80 | +1.23% | 8/12 | -0.50% | 3.70× |
| M2 Max | GEOROC | 4 | 23.20 | 22.33 | 22.32 | 15.65 | +0.16% | 6/12 | +4.04% | 1.45× |
| M2 Max | GEOROC | 8 | 26.66 | 27.28 | 27.71 | 19.90 | -1.64% | 4/12 | -2.28% | 1.37× |
| M2 Max | GEOROC | 16 | 64.09 | 66.87 | 64.67 | 27.54 | -1.22% | 5/12 | -4.55% | 2.36× |
| M2 Max | ChEMBL | 4 | 14.11 | 14.32 | 13.85 | 10.74 | +2.42% | 10/12 | +2.23% | 1.33× |
| M2 Max | ChEMBL | 8 | 23.58 | 23.48 | 23.75 | 14.02 | -0.78% | 5/12 | +0.63% | 1.67× |
| M2 Max | ChEMBL | 16 | 64.24 | 64.53 | 64.88 | 22.42 | +0.93% | 7/12 | +2.10% | 2.85× |
| Graviton | MTA | 4 | 5.65 | 5.61 | 5.44 | 4.27 | +3.07% | 8/12 | +3.73% | 1.28× |
| Graviton | MTA | 8 | 11.36 | 11.52 | 11.02 | 5.99 | +4.74% | 11/12 | +4.44% | 1.82× |
| Graviton | MTA | 16 | 25.03 | 24.77 | 23.60 | 9.59 | +5.36% | 12/12 | +6.32% | 2.47× |
| Graviton | MusicBrainz | 4 | 9.14 | 9.16 | 8.49 | 6.85 | +7.05% | 11/12 | +6.46% | 1.24× |
| Graviton | MusicBrainz | 8 | 12.28 | 12.37 | 11.83 | 8.50 | +3.51% | 10/12 | +3.20% | 1.39× |
| Graviton | MusicBrainz | 16 | 29.14 | 29.09 | 28.66 | 12.27 | +2.38% | 8/12 | +2.67% | 2.35× |
| Graviton | GEOROC | 4 | 21.18 | 20.55 | 20.56 | 13.38 | -0.34% | 5/12 | +2.72% | 1.52× |
| Graviton | GEOROC | 8 | 22.46 | 22.17 | 21.77 | 15.44 | +1.27% | 10/12 | +3.12% | 1.41× |
| Graviton | GEOROC | 16 | 28.79 | 28.72 | 29.27 | 19.19 | +0.44% | 6/12 | +0.53% | 1.50× |
| Graviton | ChEMBL | 4 | 11.30 | 11.13 | 10.95 | 7.98 | +1.28% | 9/12 | +3.40% | 1.40× |
| Graviton | ChEMBL | 8 | 13.13 | 13.02 | 12.92 | 9.87 | +1.38% | 7/12 | +1.63% | 1.32× |
| Graviton | ChEMBL | 16 | 23.70 | 23.77 | 23.55 | 13.40 | -0.52% | 6/12 | -0.27% | 1.75× |
| EPYC | MTA | 4 | 9.06 | 8.94 | 8.94 | 5.75 | +0.81% | 7/12 | +0.54% | 1.55× |
| EPYC | MTA | 8 | 20.26 | 20.13 | 19.40 | 8.31 | +4.31% | 12/12 | +4.70% | 2.33× |
| EPYC | MTA | 16 | 48.68 | 48.60 | 45.84 | 13.92 | +6.23% | 12/12 | +5.47% | 3.30× |
| EPYC | MusicBrainz | 4 | 13.85 | 13.74 | 13.67 | 8.92 | +0.94% | 10/12 | +2.72% | 1.49× |
| EPYC | MusicBrainz | 8 | 19.14 | 19.26 | 18.65 | 11.80 | +3.34% | 12/12 | +2.46% | 1.58× |
| EPYC | MusicBrainz | 16 | 53.56 | 53.33 | 52.46 | 17.39 | +1.67% | 10/12 | +1.95% | 3.02× |
| EPYC | GEOROC | 4 | 28.35 | 26.83 | 26.83 | 16.95 | -0.21% | 5/12 | +5.04% | 1.58× |
| EPYC | GEOROC | 8 | 30.85 | 29.45 | 29.44 | 19.98 | +0.41% | 8/12 | +4.28% | 1.48× |
| EPYC | GEOROC | 16 | 44.67 | 44.45 | 43.39 | 25.62 | +1.78% | 9/12 | +2.41% | 1.69× |
| EPYC | ChEMBL | 4 | 15.88 | 15.51 | 15.17 | 10.18 | +2.08% | 10/12 | +4.71% | 1.49× |
| EPYC | ChEMBL | 8 | 19.66 | 19.37 | 19.14 | 13.25 | +1.15% | 10/12 | +2.95% | 1.44× |
| EPYC | ChEMBL | 16 | 42.35 | 42.72 | 41.85 | 18.85 | +0.95% | 9/12 | +0.89% | 2.23× |

The candidate won 29 of 36 cells against compact and 297 of 432
paired rounds. The equally weighted median saving was 1.25% overall,
0.88% at 4 parts, 1.32% at 8 and 1.45% at 16. The host medians
were 0.10% on M2 Max, 1.88% on Graviton and 1.41% on EPYC. Native
ClickHouse had a lower median in every cell. The median of the 36
paired candidate/ClickHouse ratios was 1.63×. These are small offline
writes by a single writer. They do not measure server ingestion,
concurrent clients or power-loss durability.

### Safety checks and scope

The focused suite exercises exact bytes, sizes, hashes and truncation
across the buffer boundary, failures during parallel writes and
readback, worker drain and recovery, catalog replacement, stale
metadata and retry cleanup. A separate Mac subprocess limited file
sizes to 96, 160 and 300 bytes. The old and revised writers raised
the same write error in `serialization.json`, `columns.txt` and
`columns_substreams.txt` respectively. No stage or destination was
left behind. Unrestricted writes with short and long column names
matched file for file. These real partial writes used a serial pair.
The parallel case used injected faults.

```sh
crystal spec -Dcrystal_click_test_failpoints \
  spec/wide_parallel_compression_spec.cr \
  spec/wide_parallel_readback_spec.cr \
  spec/wide_worker_wait_spec.cr \
  spec/catalog_generation_repeat_spec.cr \
  spec/wide_catalog_parallel_spec.cr \
  spec/wide_insert_generation_spec.cr \
  spec/writer_infrastructure_refactor_root_spec.cr
```

Recheck on changes to Crystal buffering or GC, file layout, storage,
CPU allocation, input distribution, compression or worker scheduling.
See the [writer contract](../docs/sdd/09-mergetree-performance.md#single-write-metadata-files)
for the rollback boundary.

### Separate SDK replays

The table below covers five cases selected before the main run,
with 36 additional triples each on M2 Max and EPYC. Each six-round
block used every SDK launch order. Intervals resample six complete
blocks, so small differences remain uncertain. The EPYC four-part
comparison stayed within the 2% practical loss margin against
compact and retained a 5.28% saving against catalog. The 12-round Mac
GEOROC eight-part comparison and the separate 36-round replay have
opposite signs. Neither should replace the larger comparison.
The weakest replay was ChEMBL with eight parts on M2 Max, at −0.89%
against compact and −2.91% against catalog. Graviton was measured
only in the four-engine matrix.

| Host | Dataset | Parts | vs compact | 95% interval | Wins | vs catalog |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| M2 Max | GEOROC | 4 | -0.11% | -1.98% to +2.66% | 18/36 | +2.02% |
| M2 Max | GEOROC | 8 | +2.74% | -3.51% to +7.53% | 22/36 | +3.02% |
| M2 Max | GEOROC | 16 | +1.17% | +0.01% to +3.56% | 22/36 | +3.53% |
| M2 Max | ChEMBL | 4 | +0.94% | -0.54% to +3.83% | 23/36 | +0.12% |
| M2 Max | ChEMBL | 8 | -0.89% | -4.97% to +1.05% | 16/36 | -2.91% |
| EPYC | GEOROC | 4 | +0.05% | -0.48% to +1.00% | 18/36 | +5.28% |
| EPYC | GEOROC | 8 | +0.31% | +0.12% to +0.97% | 27/36 | +5.25% |
| EPYC | GEOROC | 16 | +0.33% | -2.05% to +1.51% | 19/36 | +0.83% |
| EPYC | ChEMBL | 4 | +2.23% | +1.38% to +3.53% | 33/36 | +4.16% |
| EPYC | ChEMBL | 8 | +2.67% | +1.93% to +2.93% | 34/36 | +3.47% |

## Staged String buffer lifetime

Eight GEOROC inserts on M2 Max saved **4.15%** at the median of
180 paired comparisons against `7e96cc8c`. The 95% interval was
**3.46% to 4.36%**. This is a single writer in a fresh process.
The p95 did not improve. Native ClickHouse 27.1 remained faster
in all 36 matrix cells.

### Which lifetime mattered

The previous [metadata experiment](#eight-georoc-parts-on-m2-max)
reduced allocations without establishing a timing improvement. To
separate lifetime from byte volume, two diagnostic binaries each ran
36 balanced triples after one warmup. Within a triple the executable
and inputs were identical. Only the selected policy changed. We did
not pool diagnostic times with the release measurements.

The worker requested the same 10.31 MB of temporary payload and
compressed-frame buffers per eight inserts. Deferring the release of
already wiped buffers from worker completion to the return from each
insert raised the median number of collections in the eight timed
windows from two to four. The worker retains its existing
owner and cleanup in the production change.

The second experiment varied ownership of **6,861,951 bytes** of
padded LZ4 output decoded during closed-stage verification. Every
run compared the original ordered values and checked the part trees.

| Decoded buffer policy | Collections in 36 × 8 inserts | Runs with a collection at insert 8 |
| --- | ---: | ---: |
| Normal GC ownership | 95 | 36/36 |
| Keep all eight allocations reachable | 76 | 33/36 |
| Wipe and release after the comparison | 36 | 0/36 |

All 36 collections in the last row fell on insert three or four.
This discriminates an explicit release from simply changing how long
a reference remains reachable. Allocator reuse and GC accounting can
also change. The counters do not isolate a single cause inside the
collector or show that later phases cannot pay some of the cost.

The [ownership contract](../docs/sdd/09-mergetree-performance.md#staged-string-decode-storage)
allows one fresh whole allocation over 256 KiB, only in a synchronous
single-mark staged comparison after all checks and both mapping
closes succeed. A separate M2 Max counter build matched the expected
size including seven padding bytes for each release. It observed
4/4, 8/8 and 16/16 eligible parts on GEOROC, 3/4, 5/8 and 3/16 on
ChEMBL, and zero on MTA and MusicBrainz. Changes on those last two
datasets cannot be attributed to a release. The threshold limits the
scope of the change. These runs do not establish an optimal threshold.

### Primary comparison on M2 Max

The independent 48-pair pilot was excluded. The locked comparison
used 23,504 rows, eight parts of 2,938 rows each, one warmup and
180 fresh process pairs. Each consecutive pair of rounds used both
launch orders with seed 541849. Before each six-pair block only the
older compact control (`89dc7496`) was run six times. Its median had
to be at most 30.5 ms with median absolute deviation at most 4% of
that median and at least five runs within 32 ms. Thirty of 35 checks
qualified. All admitted pairs were retained.

| Insert time | Prior writer | New writer |
| --- | ---: | ---: |
| p50 | 26.560 ms | 25.538 ms |
| p95 | 32.040 ms | 32.134 ms |

The new version won 149/180 pairs. The median absolute saving was
1.078 ms. Median paired savings were 3.51% with the prior version
first and 4.29% in reverse order. Intervals use 20,000 bootstrap
resamples of complete six-pair blocks. For merge alone the estimate
was +0.15% (−0.45% to +0.70%). For the sum of insert and merge times
it was +1.68% (+1.02% to +2.26%). A separate 36-round replay gave
+0.15% (−2.06% to +2.58%) for the same sum. These intervals describe
variation within each run. They cannot account for different host loads.

### Repeated use of one process

A separate 18-pair experiment ran 12 complete write and merge
cycles in each process, discarding only the first by position. The
planned comparison of per-process median insert times gave +3.59%
(−2.17% to +5.68%). A secondary comparison of per-process sums gave
+3.58% (+0.49% to +5.80%) when resampling two-pair blocks. The
aggregate time across all retained inserts moved in the opposite
direction (−0.25%). These results alone are inconclusive.

A counter build over ten more pairs of 12 cycles reduced collections
per eight inserts in all ten pairs. The median of process means was
3.86 before and 1.59 after. For GC heap size after the eighth
insert, the median of process means over cycles 2–12 increased from
50.5 to 57.0 MB. Resident memory was measured separately.

To check for collections moving to later work, two release builds
with counters in the benchmark measured ten balanced process pairs
on M2 Max per case. The SDK sources were unchanged. Each process
ran twelve cycles. The table separates the first cycle from the next
eleven and gives collection counts summed over the indicated cycles,
prior → new. The cycle spans table creation through the final ordered
comparison. It includes reopen and validation, excludes reporting and
directory cleanup, and is wider than the three measured operations.

| Case | Cycles | Insert | Merge probe | Scan | Cycle | Pairs with fewer / equal / more per cycle group |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| GEOROC8 first | 10 | 29 → 10 | 56 → 49 | 27 → 16 | 143 → 88 | 8 / 1 / 1 |
| GEOROC8 repeated | 110 | 281 → 170 | 756 → 658 | 224 → 237 | 1,647 → 1,460 | 7 / 0 / 3 |
| ChEMBL4 first | 10 | 21 → 15 | 39 → 57 | 0 → 0 | 68 → 87 | 0 / 0 / 10 |
| ChEMBL4 repeated | 110 | 174 → 152 | 449 → 424 | 51 → 33 | 870 → 802 | 8 / 0 / 2 |

Repeated GEOROC8 insert counts fell in nine pairs and tied in one.
The wider window also showed fewer collections in this run despite
more during scans. With only seven of ten pairs favoring the new
version, variation between processes could explain the wider result.

For ChEMBL4, every pair had more collections around the first merge
and more overall in that first cycle. An exploratory look at just
cycle two gave 38 → 13. Across the first two cycles together the
counts were 106 → 100, lower in only four pairs. The first-cycle
increase is consistent with the slower merge on this Mac. Collection
counts cannot measure pause duration or explain EPYC timings.

A further test planned 48 pairs of six-cycle processes. The compact
control qualified only eight of 24 blocks before the 900 s deadline.
No timing estimate uses that incomplete run.

A separate stability test verified all 23,504 output rows in each of
800 cycles, four pairs of processes running 100 cycles apiece. Peak
resident size across the four processes per version ranged from
78.81 to 81.84 MB before and 79.28 to 80.61 MB after. This includes
input data, merging and verification. Four pairs cannot establish a
memory bound or a timing result. Insert wins split two apiece.
Over cycles 2–100, aggregate insert time leaned slightly slower
(0.47% more elapsed time).

A final check under ambient load used 48 pairs of twelve-cycle
processes with the primary release binaries. Seed 546518 randomized
the order in each of 24 balanced two-pair blocks. There was no load
filter. We kept every process, excluded its first cycle by position
and summed the other eleven windows per process. Intervals resample
intact blocks. The check looked for harm in either inserts or the
sum of inserts and merges. Neither showed a loss in this run.

| Window | Median paired saving [95%] | Wins | Grand total in ms, prior → new | Grand saving |
| --- | ---: | ---: | ---: | ---: |
| Insert | +3.46% [+2.68, +4.97] | 35/48 | 14,597 → 14,180 | +2.86% |
| Merge | +1.84% [+0.47, +3.27] | 32/48 | 20,299 → 19,867 | +2.13% |
| Sum | +2.19% [+1.29, +3.57] | 34/48 | 34,897 → 34,046 | +2.44% |

Median peak resident size was 79.52 → 79.77 MB and the highest
observed peak was 96.55 → 96.34 MB. The ambient result is encouraging
for twelve cycles. Keep it separate from the earlier 18-pair result
and the incomplete gated run. It cannot establish the effect on a
long-running service.

### Native four-engine matrix

The matrix used the same frozen fixtures, trimming, layout and row
oracle as the [previous study](#eight-georoc-parts-on-m2-max). Native
hosts were macOS ARM64 M2 Max (unpinned), Linux ARM64 Graviton
Neoverse-V3 (CPUs 0–1) and Linux x86-64 EPYC (CPUs 8–16). SDK
controls were `89dc7496` and `7e96cc8c`. The new writer used source
diff SHA-256 `ad848b0a14e78cec4301ed128c9f44ce7b177e1d1108649fc7fff50aa7bc2efa`
against the latter. ClickHouse 27.1 was built from
`5990dbacadd0f1d4cfbc52e5301140dd274fb90a`. Each combination used
one separate warmup and twelve fresh balanced rounds of four engines.
Position and pairwise precedence were balanced. All 1,728 timed
processes passed the ordered key and byte checks and matched the
engine-specific reference file trees before and after merging. All
three SDKs produced identical files across hosts. Native ClickHouse
had separate physical references. Nine altered records or controls
were rejected by the verifier.

The table reports p50 times in milliseconds, summing calls to insert
after input materialization. The SDK includes closed-stage readback.
ClickHouse writes a temporary part, finalizes, commits, publishes
and prewarms. This is a local storage comparison with one writer and
no concurrent clients. It does not measure server throughput or
power-loss durability. Positive savings mean less time, calculated
as the median of `100 × (1 − new / prior)` within rounds. The last
column is the median paired time ratio to ClickHouse. Neither is a
ratio of the two displayed medians. With 12 rounds, the interpolated
p95 depends on the two slowest observations.

| Host | Dataset | Parts | 89dc7496 | 7e96cc8c | New | ClickHouse 27.1 | vs 7e96 | Wins | vs 89dc | New/CH |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 4 | 13.13 | 13.05 | 13.23 | 6.58 | +2.28% | 7/12 | +0.55% | 1.96× |
| M2 Max | MTA | 8 | 31.34 | 30.55 | 29.98 | 11.12 | +2.97% | 9/12 | +4.13% | 2.82× |
| M2 Max | MTA | 16 | 77.26 | 76.68 | 78.74 | 19.02 | -3.56% | 5/12 | +0.37% | 4.18× |
| M2 Max | MusicBrainz | 4 | 17.12 | 16.29 | 16.00 | 9.04 | +3.16% | 7/12 | +4.00% | 1.74× |
| M2 Max | MusicBrainz | 8 | 27.74 | 26.52 | 26.84 | 12.75 | -0.80% | 5/12 | +2.59% | 2.14× |
| M2 Max | MusicBrainz | 16 | 77.23 | 80.02 | 77.70 | 21.74 | +1.79% | 7/12 | -1.82% | 3.80× |
| M2 Max | GEOROC | 4 | 22.88 | 23.10 | 22.05 | 16.10 | +4.11% | 11/12 | +4.06% | 1.37× |
| M2 Max | GEOROC | 8 | 27.43 | 27.87 | 26.32 | 20.11 | +6.98% | 10/12 | +6.00% | 1.33× |
| M2 Max | GEOROC | 16 | 64.84 | 63.88 | 65.14 | 28.33 | -0.15% | 6/12 | -0.13% | 2.36× |
| M2 Max | ChEMBL | 4 | 14.62 | 14.16 | 13.87 | 10.64 | +1.05% | 9/12 | +3.58% | 1.31× |
| M2 Max | ChEMBL | 8 | 24.48 | 24.61 | 24.98 | 14.72 | -1.02% | 6/12 | -3.24% | 1.66× |
| M2 Max | ChEMBL | 16 | 68.02 | 67.99 | 66.06 | 23.29 | +2.69% | 8/12 | -0.10% | 2.93× |
| Graviton | MTA | 4 | 5.66 | 5.49 | 5.54 | 4.43 | -2.13% | 5/12 | +3.00% | 1.24× |
| Graviton | MTA | 8 | 11.62 | 11.24 | 11.47 | 6.08 | -2.15% | 4/12 | +3.32% | 1.89× |
| Graviton | MTA | 16 | 25.55 | 24.26 | 24.21 | 9.61 | -1.44% | 3/12 | +3.39% | 2.55× |
| Graviton | MusicBrainz | 4 | 9.37 | 8.74 | 8.81 | 6.87 | -0.65% | 5/12 | +6.07% | 1.27× |
| Graviton | MusicBrainz | 8 | 12.41 | 11.89 | 11.87 | 8.86 | +0.08% | 7/12 | +4.06% | 1.35× |
| Graviton | MusicBrainz | 16 | 29.92 | 29.11 | 29.05 | 12.60 | +0.48% | 6/12 | +2.81% | 2.32× |
| Graviton | GEOROC | 4 | 20.71 | 20.45 | 20.07 | 13.54 | +2.28% | 9/12 | +4.11% | 1.47× |
| Graviton | GEOROC | 8 | 22.32 | 21.96 | 20.93 | 15.47 | +5.60% | 10/12 | +6.07% | 1.34× |
| Graviton | GEOROC | 16 | 29.02 | 28.61 | 27.37 | 19.41 | +5.04% | 11/12 | +6.69% | 1.43× |
| Graviton | ChEMBL | 4 | 11.25 | 11.41 | 10.53 | 8.03 | +6.36% | 11/12 | +5.98% | 1.32× |
| Graviton | ChEMBL | 8 | 13.18 | 12.87 | 12.64 | 10.03 | +2.57% | 9/12 | +4.61% | 1.26× |
| Graviton | ChEMBL | 16 | 24.07 | 23.66 | 23.98 | 13.69 | -0.44% | 3/12 | +1.44% | 1.78× |
| EPYC | MTA | 4 | 8.99 | 8.84 | 8.85 | 5.81 | +0.04% | 6/12 | +0.07% | 1.54× |
| EPYC | MTA | 8 | 20.08 | 19.39 | 19.57 | 8.35 | -1.10% | 3/12 | +3.62% | 2.35× |
| EPYC | MTA | 16 | 48.89 | 45.97 | 46.27 | 13.94 | -0.64% | 3/12 | +5.36% | 3.33× |
| EPYC | MusicBrainz | 4 | 13.76 | 13.61 | 13.60 | 8.92 | -0.94% | 4/12 | +0.99% | 1.53× |
| EPYC | MusicBrainz | 8 | 19.20 | 18.60 | 18.69 | 11.79 | -0.38% | 6/12 | +2.92% | 1.59× |
| EPYC | MusicBrainz | 16 | 53.35 | 52.39 | 52.52 | 17.42 | -0.11% | 5/12 | +1.70% | 3.01× |
| EPYC | GEOROC | 4 | 26.88 | 27.06 | 25.79 | 16.95 | +4.51% | 12/12 | +4.38% | 1.52× |
| EPYC | GEOROC | 8 | 29.40 | 29.44 | 27.76 | 20.04 | +6.10% | 12/12 | +6.51% | 1.38× |
| EPYC | GEOROC | 16 | 44.88 | 43.98 | 41.84 | 25.74 | +4.75% | 12/12 | +6.84% | 1.63× |
| EPYC | ChEMBL | 4 | 15.53 | 15.23 | 14.45 | 10.24 | +4.72% | 11/12 | +7.37% | 1.41× |
| EPYC | ChEMBL | 8 | 19.60 | 19.12 | 18.57 | 13.21 | +2.85% | 10/12 | +5.30% | 1.41× |
| EPYC | ChEMBL | 16 | 42.98 | 42.09 | 42.11 | 18.94 | -0.19% | 5/12 | +2.17% | 2.23× |

Across all 36 cells the new writer won 21 cells and 262 of 432
paired rounds against `7e96cc8c`. The median of the 36 cell medians
was a 0.76% saving. The median time ratio to ClickHouse was 1.61×.
Savings at 4, 8 and 16 parts were +2.28%, +1.32% and −0.13%.
The largest loss was MTA16 on M2 Max (−3.56%), a case with no
observed releases. On the main M2 Max GEOROC8 cell p95 went from
30.88 to 35.45 ms in the small matrix, with 21.26 ms for ClickHouse.
Keep the 180-pair measurement separate. Neither supports a tail gain.

### Independent SDK replays

Each cell below has a separate warmup and 36 measured SDK triples.
Every six-round block uses all six launch orders. Intervals resample
six such blocks. The third metric sums the insert and merge windows
within each process before pairing. It excludes scan and verification.
The M2 Max replay passed its own compact-engine preflight (eight
observations, median at most 36 ms, median absolute deviation at most
6% of median, at least five within 36 ms). Later host load can
still change results. A small interval inside one run cannot rule
out a shift between runs.

| Host | Dataset | Parts | Insert saving [95%] | Merge saving [95%] | Sum saving [95%] |
| --- | --- | ---: | ---: | ---: | ---: |
| M2 Max | GEOROC | 4 | +2.88% [+1.99, +5.09] | -0.23% [-0.76, +0.31] | +1.03% [+0.44, +2.65] |
| M2 Max | GEOROC | 8 | +3.24% [+0.97, +4.16] | -2.23% [-3.88, +0.66] | +0.15% [-2.06, +2.58] |
| M2 Max | GEOROC | 16 | +1.45% [-0.07, +2.81] | +2.13% [+0.35, +2.94] | +1.32% [+0.75, +2.23] |
| M2 Max | ChEMBL | 4 | +1.58% [-0.37, +3.64] | -2.86% [-4.52, +0.55] | -0.70% [-2.23, +0.38] |
| M2 Max | ChEMBL | 8 | +1.07% [-2.17, +2.27] | -0.11% [-3.23, +1.20] | +0.05% [-4.14, +1.57] |
| M2 Max | MTA | 4 | -2.31% [-4.13, +0.87] | -0.54% [-0.88, -0.54] | -1.55% [-2.05, -0.29] |
| M2 Max | ChEMBL | 16 | -2.52% [-3.92, +0.23] | +1.27% [+0.90, +3.23] | -0.98% [-1.17, +2.40] |
| Graviton | GEOROC | 4 | +3.53% [+1.58, +4.93] | -0.11% [-0.24, +0.13] | +0.93% [-1.13, +1.76] |
| Graviton | GEOROC | 8 | +3.95% [+2.48, +5.12] | -1.02% [-3.12, +0.69] | +1.50% [-0.19, +2.70] |
| Graviton | GEOROC | 16 | +4.84% [+3.63, +7.28] | +2.32% [+0.39, +5.51] | +4.30% [+3.62, +5.92] |
| Graviton | ChEMBL | 4 | +4.25% [+3.80, +4.97] | -0.29% [-1.47, +0.40] | +1.79% [+1.16, +2.11] |
| Graviton | ChEMBL | 8 | +4.29% [+2.93, +5.74] | -1.41% [-2.69, -0.30] | +0.67% [+0.03, +1.69] |
| Graviton | MTA | 4 | +2.81% [+0.99, +5.14] | +0.23% [-0.41, +2.60] | +1.11% [+0.43, +3.94] |
| Graviton | ChEMBL | 16 | +0.41% [-4.16, +4.18] | +0.79% [-1.01, +5.48] | +0.71% [-1.64, +3.15] |
| EPYC | GEOROC | 4 | +4.89% [+4.73, +5.50] | -1.62% [-1.96, -1.02] | +1.07% [+0.13, +1.32] |
| EPYC | GEOROC | 8 | +5.55% [+4.82, +5.71] | +0.53% [-0.39, +1.28] | +2.35% [+1.85, +3.08] |
| EPYC | GEOROC | 16 | +4.81% [+4.38, +5.08] | -0.38% [-1.25, +1.56] | +1.84% [+1.25, +2.85] |
| EPYC | ChEMBL | 4 | +4.34% [+3.21, +5.22] | -3.44% [-4.46, -3.00] | -0.50% [-1.33, +0.01] |
| EPYC | ChEMBL | 8 | +2.28% [+1.18, +3.17] | +0.37% [-0.71, +2.04] | +1.20% [+0.16, +2.26] |
| EPYC | MTA | 4 | +0.85% [-0.29, +1.21] | +0.42% [-0.57, +1.07] | +0.38% [-0.59, +1.08] |
| EPYC | ChEMBL | 16 | -0.22% [-0.46, +0.14] | -0.10% [-4.70, +2.64] | -0.19% [-2.23, +1.22] |

On M2 Max, GEOROC8 insert saved 3.24% at the paired median
and won 25 of 36 pairs, consistent with the primary result.
The combined estimate was +0.15% (−2.06% to +2.58%), compared with
+1.68% in the primary run. The MTA4 control moved −1.55% on M2 Max
and +1.11% on Graviton for the sum. Both intervals excluded zero.
Six blocks give limited resolution. The M2 Max results support the
insert saving but leave the combined benefit open.

GEOROC8 insert and merge together saved 2.35% on EPYC. The
Graviton point estimate was +1.50% with an interval crossing zero.
GEOROC4 merge alone cost 1.62% more on EPYC. For Graviton ChEMBL8,
merge cost 1.41% more even though insert and merge together saved
0.67%. A +2.81% MTA4 insert estimate on Graviton contrasts with
−2.13% in the matrix despite zero observed releases in the Mac
counter build. Treat small cross-cell shifts with caution.

### Adverse case on EPYC

ChEMBL with four parts consistently traded faster inserts for slower
merges. The 12-round matrix put merge at −3.54%. In the 36-round
replay, insert improved 4.34%, merge regressed 3.44% and their sum
moved −0.50% (−1.33% to +0.01%). An independent start on the same
EPYC configuration used 144 more triples for each of ChEMBL4 and
MTA4 with seed 548849. It retained the exact three SDK binary hashes
and resampled 24 blocks of six. No run was discarded or pooled.

| Dataset | Insert saving [95%] | Merge saving [95%] | Sum saving [95%] |
| --- | ---: | ---: | ---: |
| ChEMBL | +5.56% [+4.65, +5.96] | -3.67% [-4.14, -3.22] | -0.35% [-0.66, +0.02] |
| MTA | +0.40% [-0.44, +1.06] | -0.72% [-1.37, -0.31] | -0.25% [-0.94, +0.26] |

ChEMBL4 merge took longer in 130/144 pairs. The median paired
changes were 0.851 ms saved on inserts, 0.953 ms spent on merge
and 0.146 ms spent on their sum. The median of sums need not equal
the sum of medians. The MTA4 control also showed a smaller merge
shift. Both ChEMBL4 combined estimates lean slightly negative and
their intervals barely include zero. The combined effect remains
unresolved. Do not interpret it as proof of no loss or subtract the
null control. The EPYC timing alone cannot locate a collection.

Across separate ChEMBL4 runs, the sum leaned negative on M2 Max
(−1.65% in the matrix and −0.70% in the replay) and EPYC (−0.40%,
−0.50% and −0.35%). Both Graviton estimates leaned positive (+1.37%
and +1.79%). In the 144 EPYC triples, changing the reference to
`89dc7496` gave +0.01% (−0.29% to +0.35%) for the new writer and
+0.43% (+0.08% to +0.66%) for `7e96cc8c`. The comparison against
the immediate predecessor remains the primary one.

### Ownership and failure checks

The Mac selection passed 422 examples in 57 spec files, 36 release
examples, 25 each with `-Dwithout_mt` and `-Dpreview_mt`, and 21
focused examples in the working tree. Graviton passed 57 guard
examples. EPYC passed 57 on CPUs 8–16, 56 on CPU 8 alone and 57
on CPUs 8–9. The parallel catalog fallback example is conditional on
at least two Linux CPUs. The guard includes cached metadata corruption,
worker drain, recovery, failed readback and the new String tests.

```sh
crystal spec -Dcrystal_click_test_failpoints \
  spec/wide_staged_string_buffer_spec.cr \
  spec/wide_parallel_readback_spec.cr \
  spec/staged_typed_string_validator_readonly_spec.cr \
  spec/staged_typed_string_validator_w165_spec.cr \
  spec/wide_string_view_spec.cr spec/wide_packed_strings_spec.cr
```

The tests cover invalid LZ4 after allocation with a valid outer
checksum, restoration and retry, mismatched input and totals,
multi-mark lookahead and views retained across GC. Four separate
release-build probes observed the zeroed allocation immediately before free with
a forced collection, rejected poisoning before comparison, accepted
poisoning after comparison and rejected moving the wipe before the
comparison. The early-wipe mutant omitted the actual free to avoid
reading freed storage. A 64-mark differential checked encoder bytes
and round trips. Real file-size limits of 96, 160 and 300 bytes
produced matching failure and cleanup in both writers.

An initial Mac stress check failed when total descriptor count changed
from ten to eleven. Its original descriptor types are unknown. Barrier
samples on four more 500-inventory runs per writer showed an occasional
eleven to twelve change entirely in POSIX semaphores on both builds.
In a separate test process with collection disabled, the detector
found an intentionally open part file and then zero after close,
100 successful inventories, 50 rejected damaged column files and a
restored retry. These tiny parts check catalog cleanup. The staged
buffer is exercised by the large-string cases above.

Recheck on runtime, GC, allocator, compiler, decoder, layout, host,
compression, scheduling or workload changes. Preserve both the
independent input oracle and the engine-specific physical references.

## Single-mark String reservation on EPYC

Four-part ChEMBL merge time fell **6.04%** from `aa33b283` and
**2.47%** from `7e96cc8c`, the revision before the [staged buffer
change](#staged-string-buffer-lifetime). The new code retains that
change. Full fresh-process time fell 5.97% and 5.19%, respectively.
ClickHouse 27.1 remained faster at both merge and insert in all 36
cells. The first scan after merging sometimes got slower.

### Primary comparison

On December 30, 2026, we ran a separate EPYC series of 144 matched
triples on ChEMBL and 144 on MTA, each after one warmup triple. Every
six rounds contain all six SDK execution orders. Each sample uses a
new process and directory. Baseline is `7e96cc8c`, current is
`aa33b283` and candidate adds only the reservation to current.
The source diff SHA-256 with eight-digit Git object abbreviations is
`81aff94cafe2e8439ab1e4589d6983f3993cd8de95232f621151562405a7ddf5`.

Times are p50/p95 in ms. Savings are the median of
`100 * (1 - candidate / reference)` within rounds. Positive means less
time. Brackets show percentile 95% intervals from 20,000 bootstrap
draws of entire six-order blocks. We required positive lower bounds
for both merge and process wall time against **both** references.
The phase sums are formed within each process. Wall time also covers
startup, fixture loading, the inventory gap between insert and merge,
reopen, verification, the comparison probe and exit. External tree
hashing is outside wall time.

| Phase | Baseline | Current | Candidate | vs current | vs baseline |
| --- | ---: | ---: | ---: | ---: | ---: |
| merge | 26.104/26.782 | 27.128/28.108 | 25.512/25.935 | +6.04% [+5.62, +6.66] | +2.47% [+2.11, +2.68] |
| insert | 15.239/15.487 | 14.298/15.391 | 14.284/15.360 | -0.13% [-0.43, +0.28] | +6.00% [+5.30, +6.38] |
| insert+merge | 41.388/42.168 | 41.550/42.640 | 39.934/40.630 | +3.98% [+3.66, +4.19] | +3.65% [+3.42, +3.88] |
| insert+merge+scan | 44.257/45.002 | 44.410/45.531 | 42.045/42.917 | +5.31% [+5.08, +5.59] | +5.12% [+4.85, +5.32] |
| wall | 62.283/63.577 | 62.894/64.560 | 59.097/60.639 | +5.97% [+5.67, +6.31] | +5.19% [+4.91, +5.45] |
| scan | 2.909/3.108 | 2.883/3.001 | 2.140/2.346 | +26.03% [+25.34, +26.61] | +26.50% [+25.90, +27.19] |

The incoming regression reproduced in this series. Current took
3.95% longer than baseline to merge, a paired median cost of 1.028 ms.
The candidate beat current in 144/144 merges and baseline in 137/144.
It won 144/144 wall comparisons against each reference. Savings held
in every third of the run and in each candidate position. When current
ran first relative to the candidate, merge saved 6.11%. In the opposite
order it saved 5.83%. Wall time outside the four measured phases and
extra comparison fell by 1.27 ms against current and 0.95 ms against
baseline. The improvement survived the time outside the merge timer.

### What changed between insert and merge

In the separate EPYC diagnostic, a single instrumented executable
crossed two staged verification lifetimes with two merge growth
policies. It ran 36 matched rounds on ChEMBL/4 and 12 on each of
MTA/4 and GEOROC/8 after warmup. The keep arm left the temporary to
GC. It isolated the lifetime decision inside this binary, with different
code generation from the historical executable. Original release
binaries ran alongside the diagnostic. Pilot samples are excluded from
all release estimates.

With incremental growth, clearing and releasing 2,917,890 bytes of
private decode storage saved 0.980 ms and 292 minor faults in insert.
Median GC heap size at the end of the gap fell from 13.103 to 8.774 MB.
The gap gained 0.479 ms, including 0.461 ms in GC. A collection occurred
there in 35/36 runs after release and 0/36 with keep. Merge itself
took 0.893 ms longer [0.745, 1.095], including one extra collection
and 0.300 ms more GC time. It also incurred 291.5 more minor faults.
Opening inputs cost an extra 0.547 ms before any output was produced.
These observations support a change in heap and page reuse. The
counters cannot price each fault or assign the entire regression to GC.

Forcing a collection immediately before the inner merge interval left
a 1.296 ms difference and two extra collections. This rules out the
simple explanation that one pending collection accounts for the loss.
Only inner snapshots 2 through 8 exclude that forced collection.
Diagnostic intervals use 6,000 draws of four-round blocks.

### Bounded change

ChEMBL has 8,192 rows and 2,939,333 decoded String bytes in the
fixture. In the four-part case the first source ends at `UInt64::MAX`,
so copying its whole first mark as a winning prefix would violate
order. The former sink grew seven times from 65,536 to 4,194,304
bytes. All first marks already contain their complete sources.
Reserving their total once avoids 5,383,739 bytes of allocation
requests and 4,127,837 bytes of copying. Only ChEMBL fits this
one-output-mark condition in the matrix.

Inside the release-lifetime diagnostic arm the merge loop saved
2.541 ms, staged checking cost 1.065 ms more and the net merge saved
1.561 ms. A lifetime cost of 0.646 ms remained when both arms reserved
capacity. The change compensates for that cost by doing less work.
The [capacity proof](../docs/sdd/09-mergetree-performance.md#single-mark-merge-capacity)
requires complete inputs and both existing output limits. There is
no new GC operation, shared buffer, lookahead or metadata shortcut.

### Transfer and counterexamples

Each host also ran a separate 36-triple series for eight cells after
one warmup per role. These six-block intervals are exploratory and
are not adjusted for multiple comparisons. All percentages in the
next table are against current. Scan is the first retained-column
scan after reopen. IMS sums insert, merge and scan.

| Host | Parts | ChEMBL merge | Wins of 36 | Scan | IMS | Wall |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 4 | +6.03% [+4.22, +6.81] | 33 | -11.43% | +2.41% | +4.22% [+4.03, +5.21] |
| M2 Max | 8 | +2.71% [+1.64, +3.49] | 29 | +5.10% | +1.41% | +1.47% [+0.56, +1.95] |
| M2 Max | 16 | +1.63% [+0.24, +2.19] | 25 | +10.33% | +0.80% | +0.65% [-0.06, +1.50] |
| Graviton | 4 | +5.25% [+4.33, +5.50] | 34 | +19.58% | +4.10% | +5.06% [+4.68, +5.23] |
| Graviton | 8 | +3.50% [+2.52, +4.10] | 32 | -9.53% | +1.77% | +0.67% [+0.28, +1.34] |
| Graviton | 16 | +4.63% [+2.59, +6.80] | 25 | -9.30% | +3.10% | +2.46% [+0.76, +3.96] |
| EPYC | 4 | +5.86% [+4.86, +6.43] | 35 | +26.60% | +5.23% | +5.72% [+5.05, +6.11] |
| EPYC | 8 | +7.68% [+6.96, +8.30] | 36 | -22.52% | +4.01% | +2.59% [+1.36, +3.49] |
| EPYC | 16 | +6.91% [+5.89, +8.72] | 30 | +1.33% | +3.43% | +2.11% [+1.61, +2.88] |

The EPYC eight-part scan rose from 2.238 to 2.809 ms. Scans over
2.5 ms occurred in 12, 6 and 23 of 36 baseline, current and candidate
runs. The four-part M2 Max scan rose from 1.663 to 1.895 ms. Both
Graviton scans at 8 and 16 parts also slowed. The sums and wall times
give the costs in context. The M2 Max 16-part wall interval includes
zero. Against baseline the Graviton 16-part wall result was +0.10%
[-0.60, +0.74].

Among 216 instrumented ChEMBL/4 observations on EPYC, 71 with at
most 400 minor faults during scan plus checking had a median scan of
1.958 ms. The 144 above 900 faults had a median of 2.712 ms. One
observation fell between the cutoffs. This exploratory association
does not establish a cause on other workloads. The reader is unchanged.

The 144-triple MTA/4 negative control gave -0.09% [-0.44, +0.09]
for wall and -0.35% [-0.68, -0.07] for merge, about 0.05 ms slower.
In the shorter series the Graviton MTA/4 wall result crossed the
prespecified 0.5% warning threshold at -0.86% [-2.28, -0.29].
Splitting by relative order gave +1.21% and -2.34%. M2 Max GEOROC/8
wall was -0.84% [-1.94, -0.13]. EPYC GEOROC/16 merge was +2.17%
and GEOROC/8 wall +1.78% despite ineligible shapes. We do not credit
these gains, subtract a control or interpret isolated small changes
as general improvements.

GEOROC/8 insert differences against current were +0.01% on M2 Max,
+0.16% on Graviton and -0.22% on EPYC, all spanning zero. Against
baseline the corresponding savings were 4.43%, 4.42% and 6.58%.

### Native four-engine comparison

The same frozen UInt64/String inputs contain 49,504 MTA, 120,208
MusicBrainz, 23,504 GEOROC and 8,192 ChEMBL rows. Split each into
4, 8 and 16 sources with unchanged total rows and payload. Hosts
were M2 Max on macOS ARM64, Graviton on Linux ARM64 with two visible
CPUs and EPYC on Linux x86-64 with CPUs 8 through 16. The Graviton
timing group peaked at 289,112,064 bytes within 320 MiB with swap
disabled and no OOM. This is a group peak, not per-operation RSS.

Native ClickHouse 27.1 at `5990dbacadd0f1d4cfbc52e5301140dd274fb90a`
completed `StorageMergeTree::optimize(final=true)` with no concurrent
readers. The SDK timer includes its stage checks and publication.
These are end-to-end engine operations with different formats and
validation work. The 12 balanced rounds per cell followed one warmup
per engine, with 1,728 measured processes across the matrix. Report
their p95 as descriptive. The median across cells of paired candidate
time divided by ClickHouse time was 2.03 for merge and 1.60 for insert.

All four probes checked ordered keys and exact retained String bytes.
All SDK trees matched their frozen input and output references. The
ClickHouse trees matched across hosts independently. Nine altered
records or controls were rejected, including wrong timing, missing
ordered-row verification, wrong physical trees and changed source
identity. The matrix, 36-triple series, 144-triple series and pilot
are separate. Parentheses count candidate wins among paired rounds.

### Merge

| Host | Dataset | Parts | Baseline p50/p95 ms | Current p50/p95 ms | Candidate p50/p95 ms | CH 27.1 p50/p95 ms | Candidate vs baseline | Candidate vs current | Candidate vs CH |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 4 | 12.88/13.50 | 12.85/13.72 | 12.99/14.04 | 6.28/6.58 | -1.81% (3/12) | -1.60% (3/12) | -107.75% (0/12) |
| M2 Max | MTA | 8 | 17.63/18.70 | 17.44/18.66 | 17.63/18.93 | 6.80/7.29 | +0.03% (6/12) | -0.25% (6/12) | -158.95% (0/12) |
| M2 Max | MTA | 16 | 25.50/27.49 | 25.16/26.13 | 25.53/26.82 | 7.73/8.13 | +1.16% (7/12) | -2.74% (5/12) | -229.27% (0/12) |
| M2 Max | MusicBrainz | 4 | 18.88/19.84 | 18.90/19.77 | 19.11/20.41 | 8.98/9.52 | -0.50% (4/12) | -0.97% (4/12) | -112.15% (0/12) |
| M2 Max | MusicBrainz | 8 | 24.24/25.89 | 24.21/33.77 | 24.74/26.55 | 9.71/10.23 | -3.50% (5/12) | -0.83% (4/12) | -150.83% (0/12) |
| M2 Max | MusicBrainz | 16 | 32.03/33.06 | 31.91/33.49 | 32.36/34.61 | 10.24/10.86 | -2.07% (4/12) | -0.87% (5/12) | -213.64% (0/12) |
| M2 Max | GEOROC | 4 | 33.06/34.13 | 32.55/33.28 | 32.76/33.87 | 17.37/18.79 | +1.21% (9/12) | -0.43% (2/12) | -87.31% (0/12) |
| M2 Max | GEOROC | 8 | 37.83/39.19 | 37.53/43.61 | 37.72/40.49 | 17.88/19.48 | +0.80% (7/12) | +0.78% (7/12) | -108.85% (0/12) |
| M2 Max | GEOROC | 16 | 43.74/47.87 | 44.09/46.17 | 43.97/46.14 | 18.65/19.68 | -0.71% (5/12) | +0.07% (6/12) | -136.78% (0/12) |
| M2 Max | ChEMBL | 4 | 19.06/19.97 | 19.39/19.74 | 18.50/19.39 | 9.25/10.80 | +3.14% (10/12) | +4.79% (11/12) | -99.66% (0/12) |
| M2 Max | ChEMBL | 8 | 23.21/24.49 | 22.80/23.99 | 22.07/24.23 | 9.74/10.12 | +5.07% (10/12) | +3.09% (10/12) | -124.02% (0/12) |
| M2 Max | ChEMBL | 16 | 31.12/32.87 | 30.44/31.74 | 30.15/31.49 | 10.93/11.48 | +1.59% (8/12) | +1.21% (7/12) | -173.43% (0/12) |
| Graviton | MTA | 4 | 8.30/8.48 | 8.20/8.56 | 8.27/8.54 | 6.39/6.74 | +0.68% (9/12) | +1.14% (7/12) | -27.93% (0/12) |
| Graviton | MTA | 8 | 10.36/10.67 | 10.40/10.97 | 10.31/10.77 | 6.66/7.12 | -0.36% (6/12) | -0.02% (6/12) | -56.40% (0/12) |
| Graviton | MTA | 16 | 16.07/19.29 | 16.21/16.75 | 16.73/17.98 | 7.37/10.40 | -2.77% (5/12) | -3.32% (3/12) | -119.45% (0/12) |
| Graviton | MusicBrainz | 4 | 13.31/14.57 | 13.57/13.98 | 13.53/14.09 | 9.71/10.17 | -0.70% (2/12) | -1.29% (5/12) | -38.61% (0/12) |
| Graviton | MusicBrainz | 8 | 15.61/18.50 | 15.98/17.55 | 15.69/18.64 | 10.64/11.27 | -0.62% (4/12) | +0.79% (7/12) | -48.61% (0/12) |
| Graviton | MusicBrainz | 16 | 22.15/25.20 | 22.54/26.90 | 21.46/23.06 | 10.64/11.69 | +4.58% (8/12) | +4.31% (8/12) | -93.03% (0/12) |
| Graviton | GEOROC | 4 | 32.31/33.93 | 32.51/34.08 | 32.52/33.82 | 18.71/19.47 | -0.57% (5/12) | +1.03% (7/12) | -72.62% (0/12) |
| Graviton | GEOROC | 8 | 34.31/37.43 | 34.48/36.90 | 34.22/34.72 | 19.18/19.90 | +0.28% (7/12) | +1.06% (10/12) | -76.90% (0/12) |
| Graviton | GEOROC | 16 | 39.96/43.53 | 39.83/44.18 | 38.90/40.79 | 20.10/23.50 | +3.42% (9/12) | +3.12% (9/12) | -89.42% (0/12) |
| Graviton | ChEMBL | 4 | 16.99/17.45 | 17.41/18.26 | 16.36/18.00 | 8.80/9.53 | +3.09% (9/12) | +5.98% (11/12) | -83.15% (0/12) |
| Graviton | ChEMBL | 8 | 18.34/18.76 | 18.12/18.89 | 17.50/18.52 | 9.19/9.94 | +3.99% (11/12) | +3.75% (10/12) | -87.33% (0/12) |
| Graviton | ChEMBL | 16 | 23.46/24.64 | 24.33/27.66 | 22.61/24.94 | 10.13/11.83 | +2.95% (7/12) | +5.12% (9/12) | -122.76% (0/12) |
| EPYC | MTA | 4 | 13.37/13.48 | 13.36/13.46 | 13.33/13.62 | 8.61/8.91 | +0.03% (6/12) | +0.09% (6/12) | -55.25% (0/12) |
| EPYC | MTA | 8 | 17.59/17.70 | 17.44/17.80 | 17.48/17.77 | 9.15/9.45 | +0.63% (8/12) | +0.11% (6/12) | -90.77% (0/12) |
| EPYC | MTA | 16 | 28.70/32.32 | 28.43/29.24 | 28.68/33.34 | 10.21/10.39 | +1.69% (7/12) | -1.20% (4/12) | -177.51% (0/12) |
| EPYC | MusicBrainz | 4 | 19.97/20.51 | 20.17/21.28 | 20.11/21.10 | 13.02/13.34 | -0.68% (6/12) | -0.60% (5/12) | -53.95% (0/12) |
| EPYC | MusicBrainz | 8 | 24.83/25.08 | 24.91/25.23 | 24.84/25.96 | 14.46/14.85 | -0.01% (6/12) | +0.54% (8/12) | -71.42% (0/12) |
| EPYC | MusicBrainz | 16 | 36.62/39.56 | 36.47/39.02 | 35.99/36.42 | 14.65/14.94 | +1.38% (7/12) | +1.68% (10/12) | -144.40% (0/12) |
| EPYC | GEOROC | 4 | 47.82/48.46 | 48.05/48.97 | 48.17/50.05 | 25.17/25.84 | -1.09% (3/12) | -0.38% (5/12) | -90.88% (0/12) |
| EPYC | GEOROC | 8 | 50.84/52.36 | 49.60/51.85 | 49.67/50.29 | 27.92/28.39 | +3.56% (9/12) | +0.37% (7/12) | -78.07% (0/12) |
| EPYC | GEOROC | 16 | 60.55/62.61 | 60.10/61.12 | 59.05/62.80 | 26.99/29.68 | +2.40% (9/12) | +1.37% (9/12) | -119.35% (0/12) |
| EPYC | ChEMBL | 4 | 26.16/26.47 | 27.12/27.95 | 25.50/25.91 | 12.46/12.64 | +2.77% (11/12) | +6.07% (12/12) | -105.82% (0/12) |
| EPYC | ChEMBL | 8 | 28.39/30.07 | 29.04/29.94 | 26.67/27.72 | 12.50/12.69 | +6.96% (12/12) | +8.24% (12/12) | -114.98% (0/12) |
| EPYC | ChEMBL | 16 | 40.17/43.19 | 40.65/43.06 | 36.99/40.03 | 12.97/13.14 | +6.29% (12/12) | +8.58% (11/12) | -186.63% (0/12) |

### Insert

| Host | Dataset | Parts | Baseline p50/p95 ms | Current p50/p95 ms | Candidate p50/p95 ms | CH 27.1 p50/p95 ms | Candidate vs baseline | Candidate vs current | Candidate vs CH |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 4 | 12.12/12.52 | 11.98/12.81 | 11.97/15.68 | 6.24/6.67 | +0.66% (8/12) | +0.61% (6/12) | -91.99% (0/12) |
| M2 Max | MTA | 8 | 28.36/30.78 | 28.81/31.63 | 29.18/30.78 | 10.04/15.31 | -1.02% (5/12) | -0.56% (6/12) | -189.26% (0/12) |
| M2 Max | MTA | 16 | 70.47/99.94 | 69.55/71.56 | 70.21/73.09 | 17.47/18.36 | +0.34% (6/12) | -0.93% (5/12) | -302.19% (0/12) |
| M2 Max | MusicBrainz | 4 | 14.80/15.59 | 14.87/15.75 | 14.78/15.76 | 8.47/8.87 | +0.01% (6/12) | +0.02% (6/12) | -74.39% (0/12) |
| M2 Max | MusicBrainz | 8 | 25.46/28.20 | 25.50/31.88 | 26.00/30.09 | 12.40/13.92 | -2.12% (5/12) | +0.14% (6/12) | -108.10% (0/12) |
| M2 Max | MusicBrainz | 16 | 71.94/84.43 | 70.68/76.06 | 72.05/77.37 | 19.67/21.26 | -0.47% (5/12) | -0.73% (3/12) | -267.69% (0/12) |
| M2 Max | GEOROC | 4 | 21.88/22.38 | 20.99/22.34 | 21.03/22.04 | 15.21/16.63 | +2.22% (12/12) | -0.66% (2/12) | -38.64% (0/12) |
| M2 Max | GEOROC | 8 | 26.49/28.91 | 25.13/45.97 | 25.54/27.95 | 19.32/20.84 | +4.10% (12/12) | -0.55% (5/12) | -33.17% (0/12) |
| M2 Max | GEOROC | 16 | 61.61/68.70 | 60.54/66.43 | 60.82/66.18 | 28.87/32.29 | +0.77% (8/12) | -0.55% (6/12) | -111.77% (0/12) |
| M2 Max | ChEMBL | 4 | 13.34/15.76 | 12.87/14.14 | 12.99/14.11 | 10.22/11.15 | +1.91% (8/12) | -0.60% (4/12) | -27.10% (0/12) |
| M2 Max | ChEMBL | 8 | 23.74/24.30 | 23.12/24.17 | 23.28/27.27 | 14.37/16.01 | +0.98% (7/12) | -0.17% (5/12) | -61.97% (0/12) |
| M2 Max | ChEMBL | 16 | 61.33/65.25 | 61.36/63.53 | 60.92/64.54 | 21.18/22.48 | -0.13% (6/12) | +0.35% (7/12) | -186.58% (0/12) |
| Graviton | MTA | 4 | 5.34/5.55 | 5.31/5.77 | 5.32/5.74 | 4.46/4.86 | -0.68% (6/12) | -1.16% (4/12) | -21.20% (0/12) |
| Graviton | MTA | 8 | 10.92/11.20 | 10.78/11.29 | 11.02/11.72 | 6.01/7.57 | -1.32% (4/12) | -2.79% (1/12) | -82.66% (0/12) |
| Graviton | MTA | 16 | 23.67/25.39 | 23.87/26.29 | 23.74/26.20 | 9.57/17.92 | +0.35% (6/12) | +0.73% (7/12) | -146.78% (1/12) |
| Graviton | MusicBrainz | 4 | 8.81/10.95 | 8.52/10.65 | 8.87/10.46 | 6.90/7.12 | -0.27% (6/12) | -1.21% (4/12) | -26.57% (0/12) |
| Graviton | MusicBrainz | 8 | 12.29/18.46 | 12.03/14.73 | 11.93/12.36 | 8.77/9.33 | +2.65% (8/12) | -0.43% (5/12) | -35.76% (0/12) |
| Graviton | MusicBrainz | 16 | 28.94/30.14 | 28.40/30.18 | 28.93/31.47 | 12.52/14.75 | -0.49% (4/12) | -2.14% (3/12) | -131.21% (0/12) |
| Graviton | GEOROC | 4 | 20.34/23.53 | 19.58/25.85 | 19.73/22.74 | 13.47/14.11 | +4.01% (10/12) | -0.05% (6/12) | -45.25% (0/12) |
| Graviton | GEOROC | 8 | 21.56/24.57 | 20.77/23.02 | 20.92/21.29 | 15.46/15.91 | +2.68% (12/12) | -0.11% (6/12) | -34.03% (0/12) |
| Graviton | GEOROC | 16 | 29.08/40.25 | 27.36/31.85 | 27.48/33.91 | 19.32/21.60 | +4.24% (11/12) | -1.26% (5/12) | -42.57% (0/12) |
| Graviton | ChEMBL | 4 | 10.94/11.47 | 10.47/10.86 | 10.55/13.54 | 8.04/8.44 | +3.89% (11/12) | +0.03% (6/12) | -31.20% (0/12) |
| Graviton | ChEMBL | 8 | 12.89/14.07 | 12.59/15.73 | 12.59/12.86 | 9.76/10.35 | +2.51% (10/12) | -0.21% (6/12) | -28.00% (0/12) |
| Graviton | ChEMBL | 16 | 23.58/24.85 | 24.06/28.26 | 23.75/24.52 | 13.69/14.82 | -0.89% (5/12) | +0.98% (9/12) | -74.09% (0/12) |
| EPYC | MTA | 4 | 8.91/9.57 | 8.82/9.00 | 8.89/8.99 | 5.81/5.95 | +0.23% (7/12) | -1.02% (3/12) | -53.00% (0/12) |
| EPYC | MTA | 8 | 19.62/20.28 | 19.44/20.13 | 19.59/20.22 | 8.38/8.45 | +0.26% (9/12) | -0.46% (5/12) | -133.32% (0/12) |
| EPYC | MTA | 16 | 45.99/47.25 | 46.46/47.02 | 46.59/47.33 | 14.06/14.15 | -0.83% (5/12) | -0.44% (3/12) | -231.64% (0/12) |
| EPYC | MusicBrainz | 4 | 13.04/13.93 | 12.99/13.79 | 12.96/13.73 | 8.91/9.19 | +0.71% (9/12) | -0.31% (6/12) | -45.57% (0/12) |
| EPYC | MusicBrainz | 8 | 18.76/19.09 | 18.77/19.09 | 18.68/19.16 | 11.91/12.13 | +0.21% (7/12) | +0.69% (7/12) | -58.05% (0/12) |
| EPYC | MusicBrainz | 16 | 53.00/53.26 | 52.74/55.78 | 52.71/54.01 | 17.47/17.59 | +0.56% (8/12) | -0.09% (6/12) | -201.94% (0/12) |
| EPYC | GEOROC | 4 | 26.85/27.11 | 25.66/25.84 | 25.45/25.74 | 17.00/17.23 | +4.76% (12/12) | +0.18% (8/12) | -49.37% (0/12) |
| EPYC | GEOROC | 8 | 29.28/29.58 | 27.50/28.00 | 27.42/28.37 | 20.17/20.37 | +5.78% (12/12) | -0.12% (5/12) | -36.23% (0/12) |
| EPYC | GEOROC | 16 | 43.64/44.89 | 41.87/42.09 | 41.93/42.32 | 25.82/25.98 | +3.84% (12/12) | -0.31% (3/12) | -62.79% (0/12) |
| EPYC | ChEMBL | 4 | 15.17/15.43 | 14.28/14.82 | 14.36/14.81 | 10.26/10.40 | +5.54% (12/12) | -0.13% (6/12) | -40.81% (0/12) |
| EPYC | ChEMBL | 8 | 19.04/19.57 | 18.67/18.91 | 18.59/18.82 | 13.32/13.39 | +2.24% (11/12) | +0.13% (8/12) | -40.16% (0/12) |
| EPYC | ChEMBL | 16 | 42.24/42.94 | 42.34/43.08 | 42.30/43.25 | 18.83/19.05 | -0.23% (6/12) | -0.00% (6/12) | -124.52% (0/12) |

### Safety and reproduction

Run `crystal spec spec/wide_merge_reservation_spec.cr`. It observes
capacity changes only in the test binary. The old implementation
grew four times for the 320,000-byte case. Mutants that ignored the
byte cap or checked only the first input each failed their intended
test. A separate 13-case comparison against current matched every file
and ordered value for 2, 3, 4, 8 and 16 sources, complete and fallback
paths, an exact 16 MiB mark, a one-byte excess and recovery after late
input corruption. The extra byte changed the mark split from [4] to
[3, 1]. A rejected merge left no stage or publication and retry passed.

The selected macOS suite passed 425 examples with failpoints enabled.
The release subset passed 90 examples and the serial and preview
threading subsets passed 57 each. The Linux guard ran 111 examples
on Graviton and 111, 110 and 111 on EPYC with nine, one and two CPUs
respectively. A CPU-dependent test accounts for the count difference.

The accompanying offline bundle contains the raw probes, fixtures,
source patches, guard logs, `plan`, `scan.py`, `causes.py` and
`final/validate-all`. Re-run `bash replay` from an extracted copy.
Refresh the evidence after changing the workload, allocator, compiler,
host, scheduling, cursor representation, file format or check paths.

## Cost of another Wide source at fixed total input

This diagnostic uses CrystalClick `94e62a09153d34938fe997813cb1be3534f2e513`
and native ClickHouse 27.1 `5990dbacadd0f1d4cfbc52e5301140dd274fb90a`.
It changes no engine code or published results. MTA, MusicBrainz, GEOROC
and ChEMBL retain 49,504, 120,208, 23,504 and 8,192 rows respectively.
The same ordered fixtures were split into 4, 8 and 16 inputs on M2 Max
(macOS ARM64), Graviton (Linux ARM64, two CPUs) and EPYC (Linux x86-64,
CPUs 8 through 16). The Mac also ran other workloads.

### Fresh processes

Each of the 36 cases had a warmup and 12 position-balanced measured
rounds with four new processes per round. Two used the ordinary SDK
and ClickHouse probes. Two inherited descriptor 96 for the diagnostic
below. All 1,728 measurements checked ordered keys and exact retained
String bytes, with source and output file trees matched against the
respective engine's references. Binaries matched the preceding study.
There were no concurrent readers. The SDK timer includes stage verification
and publication. ClickHouse ran native StorageMergeTree FINAL optimization.
The engines perform different validation work.

| Phase | Change in parts | SDK ms per added part | ClickHouse ms per added part |
| --- | --- | ---: | ---: |
| All inserts | 4 to 8 | 1.265 | 0.743 |
| All inserts | 8 to 16 | 3.095 | 0.695 |
| One merge | 4 to 8 | 0.780 | 0.106 |
| One merge | 8 to 16 | 0.940 | 0.088 |

These are medians across 12 host and dataset combinations of the
difference of ordinary p50 times divided by the difference in source
count. The part counts are independent samples. The median SDK to
ClickHouse ratio of p50 times at 4, 8 and 16 was 1.42, 1.51 and 2.44
for insert and 1.81, 1.91 and 2.42 for merge. The accompanying CSV
includes each p50 and inclusive interpolated p95. Twelve observations
give limited tail resolution.

| Host, 8 to 16 | SDK insert | ClickHouse insert | SDK merge | ClickHouse merge |
| --- | ---: | ---: | ---: | ---: |
| EPYC | 3.095 | 0.695 | 1.426 | 0.039 |
| Graviton | 1.570 | 0.432 | 0.706 | 0.085 |
| M2 Max | 5.146 | 0.920 | 0.940 | 0.131 |

These are milliseconds per added part, taking the median over four
datasets within each host.

### Prior parts during insert

A separate run balanced the ordinary SDK, a timed copy and the timed
copy inserting each identical chunk into its own empty table. Table
creation was outside the timer. Every isolated source tree matched its
ordinary counterpart. Let D(n) be the median paired insert difference
between one growing table and the empty-table control. From 8 to 16,
the change in D divided by the change in the timed growing-table p50
was 67.7% at the median, ranging from 54.8% to 76.3% across all 12
combinations. From 4 to 8 the median was 41.3%. The first insert has
no prior parts. Its median absolute paired offset across cases was
0.021 ms. The control also changes allocations, GC and directory
state. Catalog checks can overlap writer work, so these contrasts
cannot predict the saving from removing a particular operation.

| Inputs | Exact retained matches | First ordinary checks | Repeated ordinary checks | Snapshot reads | Prior-part file opens |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 3 | 3 | 0 | 99 | 171 |
| 8 | 21 | 7 | 0 | 385 | 553 |
| 16 | 84 | 15 | 21 | 1,100 | 1,964 |

In `embedded_merge_tree_table.cr`, `CatalogGeneration` holds at most
eight readers. On this workload, insert 10 sees eight retained readers
and one new part. Insert 11 checks that ninth part again. By insert
16 the repeat count is 1 + 2 + 3 + 4 + 5 + 6. Successful old-part
opens on Graviton equal 11 per exact match, 22 per new capture with
recheck and 24 per ordinary validation. These operations check the
physical layout, metadata, checksum records and selected sizes. No
old .bin file was opened during insert.

Every ordinary validation parsed checksums.txt twice. The first parse
is in `EmbeddedMergeTreeTable#validate_part!` and the second in the
selected `WidePartTable` reader. At 16 inserts that gives 72 parses of
old checksum files and 16 reads with parsing for the new stages. The
Graviton trace also saw 100 exact metadata snapshot reads of old
checksums.txt files, for 172 old checksum-file opens in total. Measure
the cost of an ordinary validation before increasing retention. Reducing
its cost would also affect the first validations at 4 and 8. Any proposed
reuse must preserve the second observation of live metadata, concurrent
change detection, memory bounds and rejection behavior. Gross repeat
time can exceed D. For GEOROC at 16 on EPYC the two values were 10.50
and 8.87 ms respectively.

### Cursor setup and integrity work during merge

For 8 to 16, the two locked windows in `embedded_stream_merge.cr`
accounted for a median 18.0% of the timed merge p50 increase. All
12 shares were below half. Opening the two sets of input cursors,
including initial granules and first-pass sink setup, accounted for
77.0% at the median. These are differences of marginal medians.
Shares need not sum to one. The corresponding mean-based medians were
18.5% and 76.4%. The locked windows include selection and publication.

Each of n inputs has four layout and checksum parses, two under the
catalog lock and one per cursor pass. Staged output adds one parse.
Graviton traces gave 50n source-file opens, including 6n .bin opens,
and 56n + 41 successful opens overall. No fsync, fdatasync, syncfs or
msync appeared in the observed phases. A positive fixture detected one
fsync and four successful file opens and excluded a failed open.

Both source passes and the staged comparison each consumed the same
logical payload. From 8 to 16, total decoded bytes including checksum
metadata grew by at most 0.32%, seeded file-hash input by 0.43% and
direct hash input by 1.55%. Frame counts can change with boundaries
and empty String granules. The counters measure logical work and
overlap in byte coverage. They do not price calls or physical I/O.

### Linux descriptor capacity

A second timed build separated layout, opening streams and loading
first granules. At 16, first-pass stream opening took 5.91–6.68 ms on
EPYC versus 0.41–0.50 ms for the second pass. The corresponding ranges
on Graviton were 3.23–3.56 and 0.18–0.21 ms. This led to the following
intervention on the ordinary, uninstrumented binaries.

| Platform, 16 parts | MTA | MusicBrainz | GEOROC | ChEMBL | Positive pairs |
| --- | ---: | ---: | ---: | ---: | ---: |
| EPYC | 5.23 | 6.10 | 7.13 | 6.09 | 48/48 |
| Graviton | 2.85 | 2.57 | 3.20 | 2.94 | 45/48 |
| M2 Max | -0.19 | 1.39 | 0.02 | -0.30 | 27/48 |

Values are median paired SDK merge milliseconds, ordinary minus a
process inheriting /dev/null at descriptor 96. The parent created it
outside the timer. This moves a capacity transition outside the measured
merge. It is a diagnostic only. Neither 4 nor 8 parts showed a consistent
benefit on Linux. ClickHouse paired medians across Linux cases ranged
from -0.34 to +0.24 ms. With both processes inheriting 96, 16-part SDK
merge p50 still exceeded ClickHouse by factors of 1.96–2.42 on EPYC
and 1.74–1.97 on Graviton.

Separate Linux observations on ChEMBL and GEOROC bracketed FDSize
within the measured operation. Only the ordinary 16-part SDK merge
grew from 64 to 128 slots. At 8 both stayed at 64. With descriptor 96
both stayed at 128. Holding the inherited count at one and changing its
slot from 63 to 64 reproduced the 16-part difference on both datasets
and Linux hosts. Graviton traces showed the first slow open returning
64 in cursor setup. The highest returned descriptor was 47 at 8 and 71
at 16. Other open files can change where this threshold falls.

A separate two-thread process duplicating a descriptor into slot 64
without opening any dataset took 8.45 ms on EPYC and 4.84 ms on
Graviton at first expansion. The single-thread and repeat medians were
below 0.005 ms. These controls support the mechanism. The paired
engine runs quantify its effect.

On Graviton alone, three successive SDK merges on separate tables in
one process gave ordinary-minus-96 paired medians of +2.88, -0.01 and
-0.54 ms for ChEMBL at 16 and +2.61, -2.00 and +0.85 ms for GEOROC.
Earlier tables remained on disk. Capacity was sampled in separate runs.
Only the first merge showed a consistent benefit. Neither steady state
nor a repeated-process ClickHouse comparison was measured.

### Replay and limits

Run `bash replay` in a fresh extraction of `wide-cost16.zip`. It checks
the recorded inputs, native build pins, original reference quantiles,
run schedules, physical-tree receipts, exact event formulas, trace
controls and altered-record rejection, then regenerates the report.
This offline step cannot rerun engine validation of discarded temporary
files. Refresh after changes to fixtures, schema, source count, checks,
engine, allocator, compiler, OS, descriptor state or concurrency.

## Ordinary Wide validation and repeated checksum parsing, 2026-12-30

The baseline is `af442a3de460605e5c6abd5c97f21f4bea96a567`. This revision
shares the catalog's bounded descriptor read with required metadata.
Each observation still does a fresh path check, open and read. Both
checksum parses remain. An identity, size or mtime mismatch between
the path and descriptor rejects required metadata. A catalog miss
still falls back to validation. Linux and Darwin use no-follow and
nonblocking open at the final component and check exact length plus EOF.
Direct readers now reject non-regular metadata earlier. An unstable
file or a directory in place of a codec can report CorruptPartError
where a different error previously surfaced. This check does not
freeze a directory or protect against all in-place writes. Selected
entry checks still cover file type and length without hashing every
data file. Publication and staged readback are unchanged.

### Where time went

On ordinary UInt64/String parts with 540–549 byte `checksums.txt`,
the second parser call alone accounted for less than 1% by host
median. The baseline probe required exactly two calls per ordinary
`validate_part!` without a retained scan reader. The reader interval
includes the second open and parse. Each row gives medians of 12
cases. Each case uses the median of 12 passes after one warmup,
rotating the order of parts and operations. Times are µs per part.
The isolated control parses the same bytes 16 times per observation.

| Host | Full | Reader | Second path + I/O | Second parse | In memory | Parse share | Path + I/O + parse share |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 576.09 | 380.06 | 14.31 | 1.88 | 1.72 | 0.33% | 2.83% |
| Graviton | 200.02 | 136.38 | 3.37 | 1.76 | 1.84 | 0.87% | 2.58% |
| EPYC | 482.70 | 317.59 | 9.67 | 2.19 | 2.06 | 0.46% | 2.48% |

A separate release driver timed only the outer loop over ordinary
validations. Each case ran six fresh process pairs, three in each
order. Each process ran nine passes after insertion and inventory.
The primary observation per process is the median of passes 2–9 per
part. Compute the percent change within each pair, take its median
in each case, then take the unweighted median across cases. The other
columns repeat that reduction for total time over all nine passes,
including pauses, and for the first pass alone. No cold-cache claim.

| Host | Passes 2–9 | Lower pairs | Total 1–9 | Lower pairs | First | Lower pairs |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | -2.67% | 51/72 | -3.07% | 53/72 | -1.65% | 43/72 |
| Graviton | -6.37% | 69/72 | -6.64% | 70/72 | -6.13% | 47/72 |
| EPYC | -7.10% | 72/72 | -7.61% | 72/72 | -6.96% | 64/72 |

Warm medians fell in 34/36 cases. M2 Max GEOROC at 8 rose 1.01% and
ChEMBL at 4 rose 0.50%. Totals fell in 36/36 cases. First passes fell
in 28/36. Increases above 10% occurred on M2 Max MTA at 4 (+23.97%),
Graviton MusicBrainz at 4 (+12.77%) and ChEMBL at 4/8 (+23.00/+13.40%),
and EPYC ChEMBL at 4 (+15.40%). The cause of pauses is unresolved.

### Matched operations with ClickHouse 27.1

The three-way comparison used the uninstrumented production methods
and the existing merge probes on the same MTA, MusicBrainz, GEOROC and
ChEMBL fixtures at 4, 8 and 16 parts. No concurrent readers. Native
M2 Max, Graviton and EPYC ran all six process orders twice per case
after a warmup. The probes require exact key and payload order, and
the runner checks the physical file trees against per-engine controls.
Changes use paired rounds as above. Ratios are medians of per-case
candidate p50 divided by ClickHouse p50. Lower is better.

| Host | Insert Δ | Merge Δ | Scan Δ | Insert / CH | Merge / CH | Scan / CH |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | +0.11% | -0.02% | +0.84% | 1.98× | 2.33× | 2.36× |
| Graviton | -1.52% | +0.09% | -1.08% | 1.35× | 1.79× | 1.20× |
| EPYC | -3.12% | +0.30% | -1.65% | 1.53× | 1.97× | 1.14× |

EPYC inserts fell in 130/144 pairs. The overall median merge change
was +0.10% with only 213/432 lower pairs. All four 16-part EPYC
merge medians rose (+0.92% to +5.67%, 18/48 lower pairs). Graviton
at 16 went the other way (−3.74% to −0.65%, 30/48 lower pairs).
Neither direction is resolved by this sample. Summing insert and merge
inside each process before pairing gave slightly lower medians on EPYC
at 16 across all four cases (−0.94% to −0.21%, 30/48 lower pairs).
A small merge regression remains possible. A separate driver that ran
nine validations before merging gave mixed signs and has different history.

ClickHouse is pinned to `5990dbacadd0f1d4cfbc52e5301140dd274fb90a`.
Its [writer](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/MergedBlockOutputStream.cpp#L393-L398)
populates the live part directly. A separate LLDB run of the pinned
Mac binary over all 12 cases recorded 124 calls to checksums write
and 760 to the loaded reader's checksums accessor. There were zero
hits on loadChecksums, either read overload or readV2/V3/V4. These
are resolved function-entry counts for insert, merge and scan in
one process. They do not count inlined code or cover attach or repair.

Normal [on-disk load](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/IMergeTreeDataPart.cpp#L2919-L2940)
parses a valid checksums file once. An explicit [part check](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/checkDataPart.cpp#L447-L465)
reads it again and checks recomputed file hashes. Those two paths
were inspected in source. Neither is timed as an equivalent of
CrystalClick admission. Retaining a live object in ClickHouse does
not establish that an offline directory stayed unchanged.

The 33 differential metadata cases matched baseline outcomes. Focused
failpoint runs passed 435 examples on macOS and 115 on each Linux host.
The two W258 selected metadata files passed 26 examples on macOS.
In broader testing, six macOS path comparisons passed on rerun with
a canonical temporary directory. Six existing Wide reader failures
reproduced on both trees (W44–46, W50, W74–75). Some supplemental
compiles were stopped under memory pressure. Supplemental groups
covered 379 of 529 files selected by text search, including 102 passing
examples in nine additional metadata and scan files. See verification.md
in the archive for exact scope. This is not a full-suite pass.

Run `bash replay` from a fresh extraction of `wide-checksums.zip`.
The offline checks rebuild the per-case CSV and HTML including
inclusive p50/p95 (12 observations, descriptive tails only). Refresh
after changes to either engine, workload, part layout, compiler,
machine, concurrency, descriptor state or validation policy.

## Reusing the schema during Wide reader setup, 2026-12-30

In ClickHouse 27.1 the [loaded reader adapter](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/LoadedMergeTreeDataPartInfoForReader.h#L13-L18)
holds a part pointer. It [gets the schema, checksums, granularity and serializers](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/LoadedMergeTreeDataPartInfoForReader.h#L55-L111)
from that object. Loading an existing part [installs its columns](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/IMergeTreeDataPart.cpp#L3386-L3418).
[Marks](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/MergeTreeMarksLoader.cpp#L163-L197)
have their own loader. For example, the [detach path](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/MergeTreeData.cpp#L10548-L10556)
evicts path-based entries before renaming the part. In 12 separate macOS
LLDB runs of insert, merge and scan in one process, getColumnsDescription,
getChecksums and getIndexGranularity registered 472, 760 and 832 entries.
No entries were observed for loadColumns, loadChecksums or loadIndexGranularity.
Inlining can hide calls. These counts do not cover startup, attach or CHECK TABLE.

At CrystalClick `368504b5` a numeric probe parsed the schema and declined
a String. Dispatch and each typed reader then read the file again. For a
canonical physical UInt64, String pair with simple ASCII identifiers and
both columns selected in either order, the table now uses that first parse.
It opens `columns.txt` twice instead of five times. Before constructing
the second reader it reopens a bounded regular file without following a
symlink and requires identical bytes. The first reader's checks run first.
A changed schema with unchanged size and mtime now fails closed. Other
schemas retain their previous paths. No parsed schema survives the open.

Codec, row count, substreams, marks, checksum entries and primary index
checks retain their existing scope. Ordinary admission checks selected file
types and sizes. It does not rehash every data byte. Two observations
cannot establish an atomic directory snapshot, exclude changes after
the last read or detect a change reverted between reads.

### Paired CrystalClick measurements

MTA (49,504 rows), MusicBrainz (120,208), GEOROC (23,504) and ChEMBL
(8,192) used the same trimmed fixtures at 4, 8 and 16 parts. Each case
had six pairs of fresh processes with three pairs in each order. After
insertion and inventory, two blocks alternated order over nine passes
with a rotated part order. One block opened a typed reader per part and
obtained total_row_count. The other ran ordinary validate_part! per part,
which itself includes reader setup. The first pass may have warm files.
The primary measure is the median of passes 2–9 in each process.
Changes are medians of within-pair percentages, then medians across the
12 cases per machine. Absolute medians are computed separately.

| Native host | Reader µs/part before → after | Reader Δ | Lower pairs | First pass Δ | Reader sum Δ | Full validation Δ | Sum of both blocks, all passes Δ |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Graviton | 136.92 → 123.76 | -8.33% | 62/72 | -7.91% | -8.86% | -5.30% | -6.37% |
| EPYC | 300.77 → 269.34 | -9.19% | 68/72 | -8.50% | -8.82% | -5.72% | -7.04% |
| M2 Max, high load | 652.79 → 577.52 | -15.50% | 45/72 | -20.61% | -14.46% | -5.06% | -11.16% |

The M2 Max ran concurrent builds under heavy load. Its full validation
changes ranged from -29.73% to +29.15%, with just 39/72 lower pairs.
MTA at 16 parts had a +6.52% reader change. Both Mac experiments are
inconclusive. All records are retained. On Linux the reader median fell
8.86% across 24 cases and 130/144 pairs took less time. Full validation
fell 5.51%. Its exceptions were MTA at 4 (+6.08%) and MusicBrainz at 8
(+6.24%) on Graviton, MusicBrainz at 8 (+3.35%) and ChEMBL at 4 (+0.05%)
on EPYC. Summing the two separately timed blocks across all passes is
a diagnostic for shifted pauses. This sum fell in 65/72 and 72/72 pairs
respectively. It is not an engine operation.

The reader exceptions on Linux were both ChEMBL at 4 parts, +0.10%
on EPYC (3/6 lower) and +7.75% on Graviton (0/6). In 24 additional
Graviton pairs the latter reproduced at +9.59% (3/24 lower), with
+2.47% over all reader passes and -5.78% for both blocks together
(24/24 lower). A separate build counted GC events around each block.
Across 12 more pairs, warm reader blocks with a collection rose from
21/96 to 40/96 and validation blocks fell from 32/96 to 7/96.
Reader medians in blocks without a collection fell from 129.67 to
119.66 µs/part. With only reader blocks, the paired change was -8.96%
(11/12 lower). This supports a shift in GC timing on this workload.
It does not explain every pause or establish the cause on other hosts.

### Whole operations against ClickHouse 27.1

The uninstrumented probes compared baseline, patched CrystalClick and
ClickHouse `5990dbacadd0f1d4cfbc52e5301140dd274fb90a` in 36 cases.
After warmup each case used all six process orders twice, with case
order shuffled per round. The 1,296 timed processes used no concurrent
readers. They checked exact retained keys, payload bytes and row order
and matched the pinned physical part trees for each engine. CH has no
equivalent timer here for admitting an arbitrary offline directory.
Ratios are medians of candidate p50 divided by CH p50 per case.

| Native host | Insert Δ | Merge Δ | Scan Δ | Insert / CH | Merge / CH | Scan / CH |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Graviton | -1.21% | +0.11% | -0.14% | 1.35× | 1.79× | 1.22× |
| EPYC | -1.16% | +0.39% | -0.12% | 1.51× | 1.95× | 1.11× |
| M2 Max, high load | -10.72% | -2.40% | +2.02% | 3.02× | 1.75× | 2.10× |

Linux insert times fell in 189/288 pairs, merge in 136/288 and scan
in 145/288. The insert effect is small. There is no clear merge or scan
gain. The EPYC MTA scan at 16 parts rose 6.54% (2/12 lower), an open
case. The archive `wide-reader.zip` includes p50 and inclusive p95
by case, raw samples, source patch, scripts and controls. Run `bash replay`
in a fresh extraction. With 12 rounds, p95 describes this series only.
Focused failpoint suites passed 438 examples on macOS and 118 on each
Linux host. Fifteen synthetic differential outcomes matched, including
a directory swap, in-place rewrites, changed mark boundaries and retries
after callback failure. The baseline accepted the between-column schema
change in the separate regression test. Both selection orders now reject
it and admit the repair. This is focused coverage of the edited paths.

Refresh on a change to the engine, compiler, host load, fixture, layout,
reader count, validation policy or part lifecycle.

## Wide merge stages and descriptor lifetime, 2026-12-30

The measured pair was `dd970413` and `4954a460` (including `aedd8afe`).
The native ClickHouse 27.1 comparator was `5990dbacadd0`.
[MergeTreeSequentialSource::finish](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/MergeTreeSequentialSource.cpp#L423-L431)
releases readers before destruction. CrystalClick can release the three
data files of a single-mark merge input as soon as its only granule is
decoded. It keeps the bytes, file paths, stream hashes and mark checks.
Inputs with a pending refill stay open. Registration for cleanup precedes
release in both passes.

The metadata open introduced in `368504b5` on this branch left polling
descriptors open after short-lived catalog workers exited. After warmup,
16 more inserts grew the process descriptor count from 32 to 49 on
M2 Max, 12 to 60 on Graviton and 30 to 78 on EPYC. The fix in `aedd8afe`
avoids creating a worker event loop for a blocking metadata open. It
retains no-follow, nonblocking and close-on-exec flags, descriptor
identity, length, timestamp, bounded reads and the EOF probe. The
regression test allows at most two extra descriptors over those inserts.

### Where the time went

Six alternating pairs per cell used separate binaries with 18 exclusive
timers. Each run consumed all inputs twice and read the staged output.
The three decoded payload totals matched. At 16 parts the first opening
of source streams cost 8.12–11.61 ms on EPYC and 2.33–4.78 ms on
Graviton. After both changes these ranges were 0.56–1.15 and
0.27–0.36 ms. This was the largest removable increase with fan-in.
GEOROC still spent 17.49 ms on EPYC and 13.60 ms on Graviton encoding,
hashing and writing String data. That stage remained its largest.

Separate Linux observations saw FDSize grow from 64 to 128 during the
stock merge at 16 parts and remain 64 after the change on every dataset.
With an inherited descriptor at 96 the median saving across 24 instrumented
pairs fell from 7.80 to 0.13 ms on EPYC and from 2.64 to 0.20 ms on
Graviton. Under soft limits of 80 and 48 respectively, all eight stock
cases hit EMFILE. All eight revised cases completed with matching rows
and physical trees. The measurements cover the first merge in a fresh
process. An already expanded server or multiple live multi-mark inputs
can behave differently.

### Uninstrumented results

Each cell used one excluded warmup per engine and 12 rounds, twice through
all six engine orders. The SDK timed `merge_parts` including readback and
publication. ClickHouse timed synchronous `OPTIMIZE FINAL`. The exact
ordered result oracle and physical tree verification were outside the
timer. The same trimmed projections were split 4, 8 and 16 ways on each
host. The table gives the median within-round time change per dataset
at 16 parts. The last column gives the median of the four ratios of p50
times after the change to ClickHouse.

| Host | MTA | MusicBrainz | GEOROC | ChEMBL | Faster pairs | After / CH |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Graviton | −19.2% | −17.9% | −4.8% | −15.8% | 47/48 | 1.75× |
| EPYC | −24.0% | −20.5% | −13.6% | −18.3% | 48/48 | 2.09× |
| EPYC repeat | −22.0% | −18.5% | −8.7% | −17.0% | 48/48 | 2.13× |
| M2 Max, repeat under load | −0.5% | −3.5% | +1.5% | +6.5% | 23/48 | 2.19× |

ClickHouse's merge p50 was lower in all 36 primary cells. The M2 Max
repeat replaced the entire earlier run after a one-minute load average
above 130. All 12 paired merge bootstrap intervals on the repeat included
zero. We could not establish a merge speedup on M2 Max. Graviton merge
changes at 4 and 8 parts stayed within 0.9%.

On EPYC, pooling GEOROC and ChEMBL pairs at 4 and 8 parts gave a merge
slowdown of 1.73% and 1.92% in the two runs. The subsequent scan cost
6.06% and 7.07% more, rising to 6.27% and 7.94% at 16 parts. A four-way
control at 4 and 8 parts linked the same objects with and without 352 bytes
of leading text. The merge comparison moved from +2.12% to −0.58% and
the scan comparison from +5.65% to −2.04%. Padding stock alone moved
them by +1.73% and +5.53%. The measured binary slowed down. This
control shows sensitivity to code layout and cannot isolate a small
source-level effect. No padding ships with the change.

A smaller initial LZ4 workspace helped both large String projections on
Linux, but a 1 MiB lane with unrepresentative samples caused a bounded
retry. Whole merges then took 12–13% longer on M2 Max, 19–20% longer
on Graviton and 13–15% longer on EPYC. Output trees still matched. The
smaller buffer was rejected.

The archive `wide-merge-phases.zip` contains the primary and alternate
runs, raw profiles, fixture hashes, probes and validators. Run `bash replay`
in the unpacked directory to regenerate the 36-cell HTML and CSV,
including p50, inclusive p95, paired changes and bootstrap intervals.
The measured revision passed 445 focused examples on M2 Max and 125 on
each Linux host. Replacement tests include a same-size corrupt frame
before replay, an empty lane changed after decode in either pass, and a
mixed single-mark and multi-mark merge.

The subsequent Crystal 1.21 compatibility fix `e136d1ed` was not timed.
On M2 Max it passed 63 focused examples with Crystal 1.21.0 and 460 with
1.22.3. Both compilers also passed semantic checks on the five focused
spec files for aarch64 and x86-64 Linux. With 1.22.3 the benchmark code
sections matched the measured build byte for byte in the macOS executable
and in both Linux objects. Linux code relocations matched as well.
On arm64 Darwin, Crystal 1.21.0 also passed `--no-codegen` on all six
CI spec selections. These checks do not compare entire binaries or run
the CI suite.
Refresh after changes to compiler, link layout, inputs, validation,
concurrency, host load or initial file descriptor state.

## Ordered String frames in Wide merges

GEOROC has 23,504 rows and 6,861,895 bytes of String values in this
projection. Its last two marks can be compressed independently. The new
merge sink waits until both inputs are complete, then overlaps LZ4 and
the two frame checksums. The caller still writes in order and maintains
both stream hashes. The rest of the merge includes the same closed-stage
readback, source checks and catalog publication as `a97b17a1`.

At ClickHouse 27.1 revision `5990dbac`, see
[ParallelCompressedWriteBuffer.cpp](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Compression/ParallelCompressedWriteBuffer.cpp#L132-L149)
for the ordering of compression, frame checksum and output. See
[MergeTreeWriterStream.h](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/MergeTreeWriterStream.h#L76-L90)
for the separate stream hashes. These are design references. The native
probe measures synchronous `OPTIMIZE FINAL` without attributing its time
to that parallel buffer.

### GEOROC results

Values in each timing triple are baseline SDK / new SDK / ClickHouse
in milliseconds. The change compares the two SDK medians. Each of the
six engine orders ran twice in fresh processes after an excluded warmup.
The String column uses six separate instrumented pairs and measures
foreground time including any wait, checksums and write. The last two
columns use 24 further SDK pairs per row. Each sum is computed within
one invocation before taking the median.

| Host | Parts | Merge p50 | Merge p95 | Merge change | String change | Repeat merge | Repeat merge + scan |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| M2 Max | 4 | 39.29 / 34.85 / 20.82 | 66.13 / 49.97 / 33.71 | -11.30% | -24.93% | -8.09% | -6.96% |
| M2 Max | 8 | 46.73 / 41.63 / 23.87 | 61.75 / 64.22 / 53.79 | -10.91% | +1.16% | -6.93% | -7.33% |
| M2 Max | 16 | 60.67 / 57.33 / 27.73 | 98.92 / 74.16 / 60.60 | -5.51% | -14.82% | -0.77% | -3.41% |
| Graviton | 4 | 32.21 / 28.73 / 18.98 | 33.70 / 31.11 / 19.59 | -10.82% | -23.05% | -13.67% | -12.78% |
| Graviton | 8 | 33.83 / 30.69 / 19.16 | 35.87 / 32.29 / 22.89 | -9.29% | -27.84% | -11.50% | -9.95% |
| Graviton | 16 | 35.40 / 33.03 / 19.74 | 38.01 / 34.28 / 20.91 | -6.68% | -19.48% | -8.15% | -7.87% |
| EPYC | 4 | 49.42 / 44.04 / 25.85 | 52.26 / 46.67 / 27.35 | -10.89% | -21.68% | -8.48% | -7.97% |
| EPYC | 8 | 50.61 / 45.68 / 28.37 | 51.46 / 48.18 / 28.83 | -9.74% | -22.73% | -11.41% | -11.88% |
| EPYC | 16 | 54.13 / 48.69 / 27.62 | 56.28 / 51.39 / 28.67 | -10.05% | -22.13% | -4.24% | -3.71% |

Both Linux hosts won all 72 primary GEOROC pairs combined. The String
interval fell by 19–28% there. Neither a faster individual write nor a
faster stream hash follows from overlapping the two encoders. The new
String timer includes the value mark, previously charged to marks.
The paired repeat won 69 of 72 merges on Graviton and 71 of 72 on EPYC.
Graviton at eight parts had a slower first scan in both runs, +16.41%
then +12.47% (3.01 to 3.38 ms). Its combined repeat still fell by 9.95%.
On EPYC at 16 parts the scan changed from −21.10% to +1.86% in the
repeat. There is no general read speedup.

The first loaded M2 Max run gave +4.52%, +7.90% and −19.57% for merge
p50. The table uses the entire subsequent matrix at lower load, with
the original kept separately. Eight-part p95 rose 4.00% in that matrix.
At 16 parts only 13 of the 24 follow-up pairs improved. The descriptive
paired interval covers zero. A stable gain there remains unconfirmed.
The timed macOS binary predates a Linux-only affinity guard. Its entire
4,876,948-byte Mach-O text section matched the rebuild. The complete
binaries differed.

### Controls and limits

All 36 cells used the same rows at 4, 8 and 16 parts. MTA had 49,504
rows, MusicBrainz 120,208 and ChEMBL 8,192. ClickHouse had a lower merge
p50 in all 36 cells. The other three datasets gave mixed SDK changes.
Their merge p50 changes across the three fan-ins are shown below.

| Host | MTA | MusicBrainz | ChEMBL |
| --- | ---: | ---: | ---: |
| M2 Max | -4.96% / -9.57% / +3.57% | +4.03% / -8.66% / -1.69% | +3.43% / +6.13% / -7.22% |
| Graviton | +0.12% / -0.33% / +2.36% | -0.75% / -0.78% / -0.46% | -0.74% / -0.34% / +0.10% |
| EPYC | +0.30% / -0.51% / +0.43% | +0.86% / +0.34% / -0.75% | -1.85% / +1.47% / -0.41% |

With one allowed CPU on Graviton, the unguarded eight-part merge lost
11 of 12 pairs (+2.83% p50). Requiring at least two CPUs in the Linux
affinity mask before deferring a frame restored serial execution
(34.63 to 34.69 ms, +0.18%). This does not detect cgroup quotas.
With two CPUs and unchanged lengths, random bytes gave −0.47% and a
sparse repeated prefix −5.71%. Compression work matters. Neither
concurrent insert pressure nor cold worker startup was isolated.

The two SDK trees matched the same frozen byte references. Each native
ClickHouse tree matched its own host reference. Ordered keys and binary
values were checked independently on the retained scan. With Crystal
1.22.3 the focused suites passed 466 examples on M2 Max and 131 per
Linux host. Tests include forced collection, serial fallback, one-CPU
admission, encoder and write failures, publication cleanup and retry.
Crystal 1.21.0 passed 92 examples on macOS and semantic compilation of
the same selection for both Linux targets.

A caller can hold another raw mark up to 4 MiB plus a compressed frame
and workspace. The shared worker bounds active jobs only. In twelve
M2 Max diagnostic runs after five collections, one run retained 3 of
16 inputs and triggered the WeakRef alarm. Eleven retained one, as did
the idle controls. Neither last input survived in the worker runs.
These checks do not bound encoded output retention or total memory
across simultaneous merges.

Run `bash replay` inside the unpacked `wide-merge-strings.zip` for the
36 comparisons, paired samples, follow-ups, alternate builds and
negative checks. Refresh the evidence after changes to input shape,
scheduler, GC, compiler, linkage, borrowing, compression, verification
or publication.

## First read after a Wide merge

On Graviton with eight parts the Linux change recovered the first-scan
time lost when `684b22ed` parallelized the last two String frames.
EPYC was compared only with `684b22ed`. The 96 matched three-way
runs of GEOROC on Graviton gave the following times.
They preserve the merge gain over the earlier serial path. There is no
clear first-scan gain over that serial path.

| Version | First scan p50 / p95, ms | Merge p50 / p95, ms | Merge + scan p50 / p95, ms | Process CPU p50, ms |
| --- | ---: | ---: | ---: | ---: |
| Serial `a97b17a1` | 3.080 / 3.736 | 34.980 / 38.966 | 38.014 / 42.275 | 83.138 |
| Parallel `684b22ed` | 3.384 / 4.000 | 31.167 / 33.031 | 34.602 / 37.009 | 84.340 |
| Parallel with capacity hint | 3.028 / 3.835 | 31.043 / 32.875 | 34.227 / 36.041 | 83.329 |

The new build won 64 of 96 first scans against the parallel baseline.
The paired median change was −7.54% [−13.40%, −3.45%]. The paired
mean difference was −0.332 ms [−0.451, −0.214] against the parallel
baseline and +0.027 ms [−0.072, +0.122] against serial. Mean merge
plus scan time fell by 0.504 ms [0.164, 0.846] against the parallel
baseline. Sum phases inside each process before taking a percentile.
Process CPU includes startup, loading, inserts, merging, reading,
verification and shutdown.

### What changed in the heap

A separate 24-round same-binary experiment put the parallel scan
0.333 ms above serial on average. Time between GC start and end events
rose by 0.348 ms. A different experiment that saved about 4.1 MB by
changing raw buffer growth increased mean scan GC time from 0.777 to
0.904 ms. Allocation volume alone did not predict the next collection.

For GEOROC the first emitted frame occupied 835,712 bytes for 1,842,703
raw bytes. The next frame needed 1,011,455 bytes for 2,107,404 raw
bytes. On Linux the worker tried 1,057,847 bytes instead of 2,115,695
in a fresh per-job workspace. It fit on the first attempt. The caller
still owns both raw marks through drain. There is no change to the
reader, GC policy, match selection, frame checksum, stream hashing,
ordered writes, stage validation, EOF checks or catalog publication.

With both policies in the same instrumented Graviton executable, 48
matched rounds gave 3.208 to 3.005 ms mean first scan. Mean time in GC
fell from 0.523 to 0.315 ms. The residual difference was +0.005 ms
[−0.057, +0.063]. Scans with two or more collections fell from 19 to
9. The mean sum of five checked scans fell from 15.630 to 14.751 ms.
These event intervals approximate the GC contribution and do not
measure how long specific objects survived. No collection is forced
in the release comparison.

Trying the smaller buffer on M2 Max had the opposite effect. In the
first 48 pairs at eight parts the scan median rose 10.65%. Reversing
the starting order in 72 more pairs gave +7.22%. In 64 instrumented
pairs mean GC time rose from 0.874 to 1.158 ms and the count with at
least two collections rose from 32 to 52. The shipped policy keeps
full capacity on macOS. ClickHouse 27.1 also reserves the codec bound
in [ParallelCompressedWriteBuffer](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Compression/ParallelCompressedWriteBuffer.cpp#L113-L150).
Its ordered completion is a reference for the ownership boundary.
It does not predict the cost of a collection on the Crystal heap.

### First scan with ClickHouse 27.1

Each cell reports p50 in ms for `684b22ed` / new SDK / native
ClickHouse `5990dbac`. These are 12 measured rounds per cell, separate
from the repeats above and below. Each of the six engine orders ran
twice after an excluded warmup. Each process ingested the same frozen
UInt64/String projection and merged its own Wide parts. The SDK timer
starts after reopen and active part discovery. It covers `scan_typed`
and retention of both columns. The native timer covers `readMergedPart`
after synchronous `OPTIMIZE FINAL`. Both use `retained_columns_v1`.
Neither clears the file cache. Each checks the actual retained keys
and binary values in order outside its timer. Both SDK versions must
match the same frozen file trees. Native trees have their own per-host
references.

| Dataset | Parts | Graviton | EPYC | M2 Max |
| --- | ---: | ---: | ---: | ---: |
| MTA | 4 | 1.139 / 1.126 / 0.636 | 2.193 / 2.191 / 1.079 | 2.100 / 2.092 / 0.754 |
| MTA | 8 | 1.228 / 1.172 / 0.723 | 1.790 / 1.780 / 1.035 | 2.507 / 2.148 / 0.756 |
| MTA | 16 | 0.826 / 0.819 / 0.775 | 1.780 / 1.822 / 1.210 | 1.873 / 2.110 / 0.760 |
| MusicBrainz | 4 | 2.174 / 2.201 / 1.246 | 4.475 / 4.551 / 1.620 | 3.885 / 3.475 / 1.295 |
| MusicBrainz | 8 | 1.838 / 1.802 / 1.168 | 2.875 / 2.820 / 1.839 | 3.155 / 3.133 / 1.120 |
| MusicBrainz | 16 | 2.291 / 2.312 / 1.299 | 2.226 / 2.200 / 1.979 | 3.750 / 3.825 / 1.240 |
| GEOROC | 4 | 3.447 / 3.584 / 3.273 | 4.834 / 4.601 / 5.113 | 4.043 / 4.560 / 2.973 |
| GEOROC | 8 | 3.440 / 2.946 / 3.300 | 4.589 / 3.950 / 5.117 | 4.489 / 4.427 / 2.848 |
| GEOROC | 16 | 3.849 / 3.833 / 3.387 | 5.404 / 5.256 / 5.197 | 5.114 / 6.113 / 3.881 |
| ChEMBL | 4 | 1.401 / 1.410 / 1.033 | 2.152 / 1.984 / 2.433 | 2.062 / 2.077 / 1.514 |
| ChEMBL | 8 | 1.715 / 1.721 / 1.520 | 2.795 / 2.676 / 2.414 | 1.966 / 1.983 / 1.439 |
| ChEMBL | 16 | 1.844 / 1.733 / 1.549 | 2.865 / 2.457 / 2.349 | 2.502 / 2.139 / 1.502 |

At Graviton/8 the GEOROC p95 values were 3.923 / 3.507 / 3.456 ms.
The new SDK beat ClickHouse on p50 there, while ClickHouse had the
lower p95 and a much faster merge (19.742 vs 30.479 ms p50).
The new SDK had the lower scan median in 4 of 36 cells against
ClickHouse and in 23 of 36 against the previous SDK. A single slow
run can move the 12-sample p95 substantially.

### Independent GEOROC repeats

Each row uses 48 further pairs with alternating engine order and
shuffled part counts. Times are in milliseconds. The paired mean
column gives candidate minus baseline and a descriptive 95% interval.
All bootstrap intervals here resample matched rounds 4,000 times
without correction for multiple comparisons. Percentiles use inclusive
linear interpolation.

| Host | Parts | Baseline p50 / p95 | New p50 / p95 | Wins | Paired mean change [95% interval] |
| --- | ---: | ---: | ---: | ---: | ---: |
| Graviton | 4 | 3.461 / 4.129 | 3.121 / 3.934 | 30 | -0.176 [-0.297, -0.055] |
| Graviton | 8 | 3.355 / 3.902 | 3.053 / 3.752 | 26 | -0.215 [-0.371, -0.060] |
| Graviton | 16 | 3.975 / 4.373 | 3.882 / 4.224 | 32 | -0.208 [-0.472, -0.018] |
| EPYC | 4 | 4.612 / 5.449 | 4.338 / 5.945 | 31 | -0.069 [-0.276, +0.144] |
| EPYC | 8 | 4.182 / 5.064 | 3.988 / 5.116 | 36 | -0.084 [-0.266, +0.113] |
| EPYC | 16 | 5.394 / 5.687 | 5.167 / 5.421 | 40 | -0.272 [-0.388, -0.164] |
| M2 Max | 4 | 4.093 / 8.660 | 4.235 / 8.939 | 27 | +0.089 [-0.553, +0.750] |
| M2 Max | 8 | 4.960 / 8.196 | 4.739 / 9.262 | 27 | -0.024 [-0.862, +0.768] |
| M2 Max | 16 | 5.713 / 11.959 | 5.521 / 10.683 | 26 | -0.316 [-0.976, +0.277] |

At Graviton/8 the 48 pairs gave a 9.00% reduction in the ratio of
medians but only 26 wins. The median paired change was −1.97%
[−14.04%, +3.66%]. The 96 triples above give stronger evidence.
The earlier all-platform and Linux prefix-only attempts gave −8.84%
and −12.65% by ratio of medians on this input. All three runs are
kept separate. Merge p95 was 32.52 to 32.91, 32.85 to 35.24 and
32.15 to 35.76 ms respectively. The final 96 triples point the other
way. No stable improvement in the merge tail is established.

On EPYC/4 the paired mean interval includes zero and p95 rose from 5.45 to
5.95 ms. On EPYC/8 the scan median fell 4.64% and the merge median
fell 1.94%.
The paired mean scan interval includes zero. On M2 Max the main matrix
had slower GEOROC medians at 4 and 16 parts. The 48-pair repeats gave
+3.48% and −3.38% with wide intervals. At eight parts the
48-pair Mac median fell 4.45%, but the
72-pair repeat with reversed starting order rose 9.96%. A final
120-pair check with randomized balanced order gave 4.340 to 4.409 ms
(+1.59%). In that check 57 of 120 scans were faster. Scan p95 rose
from 5.46 to 7.53 ms and mean merge plus scan rose by 2.69 ms
[0.51, 5.15], despite a nearly flat median. These runs leave the
Mac tail unresolved. Other work ran on the Mac throughout.

Graviton ran with two allowed CPUs, a 320 MiB scope limit and no
swap in that scope. The main matrix
and 48-pair repeat shared a scope with 168 memory limit events. Neither
the 96 triples nor the GC diagnostic hit the limit. No scope reported
an OOM. EPYC used CPUs 8 through 16. Compare engines within a host.

### When the estimate fails

The [capacity rule](../docs/sdd/09-mergetree-performance.md#merge-worker-frame-capacity-and-the-next-scan)
uses the already emitted prefix and the physical input stream sizes.
For the 4, 8 and 16 GEOROC projections the estimated remaining ratios
were 41.44%, 41.68% and 42.11%. The estimate has no role in deciding
whether a part is valid.

A stress test kept GEOROC keys and String lengths, replacing a chosen
percentage of each value with seeded random bytes and the rest with
zeros. Percentages change at output mark boundaries. In 48 pairs per
shape, the prefix-only attempt added 1.59–1.68 ms to median merge
time for 42/49, 42/52 and 46/48. Checking the input stream sizes
avoided the retry in all three. It still missed 42/52/25 and 42/49/42.
The middle mark overflowed, the one full-size retry preserved the exact
bytes, and median merge cost rose by 1.54 and 1.39 ms respectively.
Mean merge costs rose by 1.42 and 2.16 ms, process CPU by 1.60 and
1.65 ms. The 42/52 case showed an unexplained +0.47 ms in mean process
CPU [0.11, 0.84] even without retry. This is one of many intervals.
Peak live storage can include the unsuccessful half buffer. A reliable
speedup on arbitrary distributions is outside this evidence.

With Crystal 1.22.3 the selected Mac suite passed 469 examples and
the serial build passed the one applicable example. Both Linux hosts
passed 135 checks and a separate single-CPU run. The Linux selection
includes matching capacity exactly, exceeding it by one byte, both
overflow sites, ordered write failures and cleanup. An extra Graviton
run passed all nine pair tests including the interleaved input case.
Replacing the safe inequality with unsigned source minus prefix
raised OverflowError on that case. Crystal 1.21.0 passed 95 Mac
examples and semantic builds for both Linux targets.

Re-run after changes to mark shape, ownership, GC,
compiler, host load, codec, validation or publication. The offline
`wide-first-scan.zip` contains all three matrices, raw observations,
source deltas and controls. Run `bash replay` in a fresh extraction to
check the stored evidence and regenerate the tables.

## First-read tail on M2 Max

We kept the SDK at `4f68d6f2` and added a regression test for
[chained LZ4 matches](../spec/lz4_wide_fast_path_spec.cr). The tested
decoder did not reliably lower the first-read p95 after an eight-part GEOROC
merge. Across two balanced windows it changed from 23.680 to
25.297 ms (+6.82%). ClickHouse 27.1 took 21.025 ms. The 95% block
interval for the change was [-2.069, +5.071] ms. The within-block
randomization check gave two-sided p = 0.499.

Each SDK ran 960 times and ClickHouse ran 480 times. The trial was
slower at p95 in the first window and faster in the second. Even
ClickHouse p95 went from 18.519 to 39.233 ms between the first and
second halves of the first window, then from 16.480 to 6.995 ms in
the next window. These are consecutive time ranges on a shared host.
Each engine kept its executable throughout both windows. The faster
window actually had the higher median one-minute load average
(158.4 versus 49.6). Median time across the five scans in each block,
then across blocks, fell from 7.748 to 4.464 ms. Load alone does not
explain the result. These data cannot separate the effects of GC,
scheduling and other activity on the host.

For base minus ClickHouse, using the same 16-block resampling, p50
differed by +1.748 ms [+1.391, +2.158] and p95 by +2.655 ms
[−2.039, +7.616]. ClickHouse had the lower median. The measurements
do not resolve which engine has the lower p95. Repeating the comparison
between labels of the same executable gave p95 differences of
−0.728 ms [−6.003, +3.522] for the base and +0.365 ms [−7.374, +6.747]
for the trial.

### GEOROC with eight parts

Base and trial below refer to the unchanged SDK and the experimental
short-match decoder. All times include the first scan only unless
the row specifies a different metric.

| Window | First scan | SDK base, ms | Trial, ms | CH 27.1, ms | Change | Difference 95% interval, ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Pooled | p95 | 23.680 | 25.297 | 21.025 | +6.82% | [-2.069, +5.071] |
| Pooled | p50 | 5.778 | 5.870 | 4.030 | +1.58% | [-0.281, +0.446] |
| First | p95 | 29.699 | 32.031 | 26.481 | +7.85% | [-2.791, +8.941] |
| First | p50 | 7.854 | 8.508 | 5.630 | +8.33% | [+0.057, +1.342] |
| Second | p95 | 14.883 | 13.699 | 11.848 | -7.96% | [-3.602, +1.942] |
| Second | p50 | 4.611 | 4.547 | 3.015 | -1.39% | [-0.182, +0.100] |

The two labels of an identical executable also differ. The following
are the signed p95 differences between those labels, in ms.

| Window | Base B − A | Trial B − A |
| --- | ---: | ---: |
| First | +1.483 | +2.326 |
| Second | +1.469 | -1.460 |

| Pooled | Base p50 / p95, ms | Trial p50 / p95, ms | CH p50 / p95, ms |
| --- | ---: | ---: | ---: |
| Merge | 64.377 / 260.701 | 65.046 / 250.424 | 38.034 / 161.957 |
| Merge + scan | 71.522 / 275.324 | 72.610 / 275.478 | 43.105 / 174.766 |
| Whole process | 213.644 / 738.869 | 217.387 / 777.035 | 139.830 / 537.641 |
| Process CPU | 173.165 / 265.022 | 171.838 / 284.558 | 91.142 / 147.760 |

### Why we investigated GC

The original M2 Max comparison of `684b22ed` and `4f68d6f2` showed
5.463 to 7.526 ms p95 in 120 randomly ordered pairs. A fresh run of
the same frozen executables gave 10.102 to 12.789 ms in 240 pairs.
Paired moving-block bootstrap intervals for the p95 difference were
[−0.148, +3.128] and [−2.847, +5.340] ms. Both point estimates went
up, but neither comparison isolated a stable binary effect. The
capacity hint in `4f68d6f2` runs only on Linux. The worker job
representation also changed on macOS, so this is not a comparison
of identical executable files.

A secondary check pooled all 360 historical pairs, resampling within
each window. The p95 difference was +1.637 ms [−0.234, +4.582].
Giving each window's p95 difference equal weight gave +2.375 ms
[−0.111, +4.781]. The paired median difference was +0.048 ms
[−0.043, +0.141]. These intervals leave a slowdown possible.

For the eight-part projection the three String frames contain
1,842,703, 2,107,404 and 2,911,788 raw bytes. The packed reader already
transfers all nine decoded pieces (keys, lengths, payloads) into owned
results. The first two mark boundaries also need exact private
snapshots of the following encoded frames, 2,113,364 bytes in total.
A reader experiment saved about 1 MB by growing and reusing this
snapshot but increased the mean number of collections during the scan
from 1.74 to 2.08 in separate diagnostic builds. The uninstrumented
median rose 4% in 128 pairs. Allocating the decoded destination before
copying the snapshot also lost 93 of 144 paired reads. Keep the exact
snapshot and its original allocation order.

In the 120-scan baseline probe, the slowest six scans averaged
10.018 ms against 4.360 for the remaining 114. Of the 5.658 ms excess,
3.289 ms fell inside GC event intervals and 2.369 ms outside them.
Process CPU increased by just 0.931 ms. The slowest six averaged 2.50
collections against 1.70 in the rest. The split is descriptive.

Collection event spans include time waiting for the scheduler. In one
contended control of 72 scans the slowest four took a median 28.815 ms
wall time and 6.298 ms of process CPU in the scan interval. The
difference includes waits and the process clock sums CPU across
threads. It does not identify a specific blocking operation. Thread
clock deltas can cross a fiber migration and are excluded. Changing
the number of GC marker threads affects the whole application. In a
separate 48-block diagnostic, one marker lowered scan p95 but merge
p95 rose from 164 to 349 ms. There is no GC tuning in the SDK.

### What a closed sink can give the verifier

In a separate executable each of the 24 orderings of four policies ran
three times after warmup. The following measurements include diagnostic
probes and cover GEOROC with eight parts on M2 Max. Allocated MB are
the median cumulative managed bytes from process start to scan entry,
including the inserts. GC counts refer only to the first scan.

| Verification storage reused | Allocated MB | Mean collections | Scan p50 / p95, ms | Merge p50, ms |
| --- | ---: | ---: | ---: | ---: |
| Neither | 90.64 | 2.21 | 4.836 / 15.790 | 41.434 |
| Compressed input | 87.68 | 2.40 | 4.829 / 9.208 | 43.861 |
| Decoded output | 83.78 | 2.13 | 4.849 / 11.553 | 43.350 |
| Both | 80.81 | 1.86 | 4.540 / 12.940 | 38.440 |

Only the combined handoff reduced both median phase times and the
collection count. It eliminated scans with at least three collections
in this diagnostic (35/72 to 0/72). The input-only variant had the
lowest observed scan p95, but it increased both collection count and
median merge time. The diagnostic saved allocations during verification
and left first-scan allocations around 9.55 MB. It does not measure
peak residency or directly identify the lifetime of particular objects.

### Why the buffer handoff was rejected

A closed writer can still contain the exact data the verifier expects.
Using that storage without clearing it risks masking an incomplete
write. In addition, with the unrestricted handoff the median first
read on Graviton went from 3.038 to 4.089 ms in 48 pairs (no wins),
despite a 3.18% lower merge median. EPYC went from 3.982 to 5.062 ms
(five wins). A second build disabled the handoff on Linux but still
returned the sink. EPYC lost 47 of 48 reads and the median sum rose
6.41%. That experiment did not distinguish lifetime from code layout.

Two M2 Max experiments varied heap pressure in a single instrumented
executable per experiment. Each ran 144 triples, covering all six
orders three times at each of eight allocation offsets.

* Before the merge, allocate zero to seven dead 2 MiB buffers.
  Compare existing storage, new buffers sized to observed maxima and
  reuse after volatile clearing. Scan p50 was 4.363 / 4.647 / 4.700 ms,
  p95 was 7.262 / 6.847 / 6.326 ms and median scan process CPU was
  6.631 / 7.220 / 7.271 ms. Mean collections were 1.86 / 1.99 / 2.08.
  The offsets did not uniformly cover heap states at scan entry.
* Just before reading, add zero to seven groups of four 128 KiB
  allocations. Compare the existing snapshot, private native storage
  with explicit clearing and release, and early release of the managed
  copy after clearing. Scan p50 was 3.645 / 3.821 / 3.807 ms, p95 was
  4.909 / 5.143 / 5.437 ms and mean collections were 0.96 / 0.98 / 1.19.

These are separate diagnostic programs and load windows. Neither result
justifies changing ownership, clearing, GC policy or the reader's
snapshot guarantee. All four remain unchanged.

### Reducing work within the scan

The merged GEOROC String frames contained 561,470 LZ4 sequences,
including three terminal literal runs. Of those, 509,535 (90.75%)
had fewer than 15 literals, a 4–18 byte match and a distance of at least
16. This count precedes the specialized token cases and loop margins.
It is an upper bound on entries to the changed branch.

ClickHouse at `5990dbac`, in `src/Compression/LZ4_decompress_faster.cpp`,
separates common short copies from extended matches. CrystalClick
keeps its own [disjoint padded decoder](../src/crystal-click/internal/lz4.cr).
In the trial, short wide matches ran before extension handling.
Only matches of length 17 or 18 copied two more bytes after the
16-byte store. The 0x1b and paired 0x04 cases still took precedence.
No file, checksum, verification, error or publication rule changed.

The ClickHouse reader can stop before the next compressed frame for
an aligned boundary (`MergeTreeReaderStream.cpp`, lines 680–688 at
the same revision). CrystalClick checks the following frame as well.
Skipping that work would change which corruptions the current read
reports. All trials kept that check.

### Short-match controls

The first trial copied the extra two bytes for every short match.
Its single Mac window (480 reads per SDK) gave p95 8.498 to 7.599 ms,
with the 95% block interval for the difference spanning zero. A periodic
record with one literal and a 16-byte match at distance 17 made the
decoder **93% slower on Graviton and 122% slower on EPYC**. Neither
host won any of its 120 pairs. There are only 275 short matches of
length at most 16 at that distance in the three real frames and none
with this exact shape. This is why the GEOROC stream alone missed it.

A threshold of 18 would make the extra load independent of the current
store, but it could still cross two earlier stores. At distance 34
this version lost 16.82% on EPYC. The same penalty did not reproduce
at 51 or 68, or on Graviton. These timings do not establish a hardware
cause. The final experiment therefore kept the original memory accesses
for every distance. Timing shifts in unmodified paired-token paths also suggest
sensitivity to code layout. Treat a gain as specific to these builds.

The four LZ4 spec files cover exact margins, overlap, invalid distances,
truncation and length extensions. The added example places a four-byte
match before a second match in either the fast or the checked loop.
Only the produced prefix and current literals count as history. A
distance reaching one byte before the output must fail even if an
earlier match stored more bytes than it logically produced. On a
disposable copy of the restored decoder, changing the upper-bound
test from `>` to `>=` rejected a valid match. The new example caught
the error. Sixteen guard bytes on either side of the padded output must
survive every trial. In a separate optimized build the two fast
decoders and the exact decoder matched liblz4 1.11.1 on 9,938 generated
blocks and the three real frames, with two destination fills. Forcing the
cursor to advance by 16 or omitting the 17th byte each failed the
oracle check.

Median paired decoder time change in 120 pairs, each with three
traversals in a separate executable. The MTA, long and near-distance
controls on Mac overlapped a local build. All other Mac decoder trials
ran after our builds. Concurrent unrelated work continued throughout.
These programs can inline or lay out the decoder differently from the
storage harness.

| Input | M2 Max | Graviton | EPYC |
| --- | ---: | ---: | ---: |
| GEOROC, all three frames | -5.39% | -2.18% | -4.44% |
| MTA, all seven frames | -0.42% | +4.23% | -2.60% |
| One literal, 16-byte match, distance 17 | -0.41% | -4.89% | -17.27% |
| Same, distance 34 | +1.39% | -9.64% | -17.59% |
| Same, distance 51 | +1.27% | -9.66% | -17.86% |
| Same, distance 68 | -0.37% | -9.52% | -17.81% |
| 29-byte match, distance 64 | +1.62% | +6.71% | +12.28% |
| 12-byte match, distance 8 | +9.31% | +2.67% | +1.33% |
| 12-byte match, distance 1 | +5.24% | -1.96% | +0.02% |
| Paired 0x04 tokens | -12.46% | +13.85% | +1.84% |
| Paired 0x1b tokens | +1.17% | -0.03% | -0.10% |

### Why the decoder stayed unchanged

The isolated decoder improved on the real GEOROC payloads on all
three hosts. That result did not predict the first read. Across the
three part counts on EPYC, the trial lost 115 of 180 matched reads
and the median paired change was +2.52%. On 29-byte matches it lost
120 of 120 isolated pairs on EPYC and 119 on Graviton. The Mac
replication did not establish a tail benefit that could justify a
platform-specific change. We retained the original decoder.

EPYC also lost time on GEOROC during insert (+0.69% paired median,
52/180 wins) and merge (+0.77%, 62/180). In the two EPYC object
files, 5,251 text symbols matched by name and order. Only the padded
decoder changed size (3,859 to 3,786 bytes), shifting 4,405 later
symbols by 80 bytes. We cannot attribute the observed differences
solely to decoding work. In the separate EPYC MTA decoder control,
the paired change was −0.99% with the base first and −4.62% with the
trial first (60 pairs each).

On M2 Max the separate 48 pairs for eight parts favored the trial
at p50 (4.354 to 4.159 ms) but its p95 went from 6.693 to 7.808 ms.
The observed base minus ClickHouse p95 difference also changed sign
between the 12-triple cell and the long windows. Use the larger sample
and its interval for the tail comparison. Across all 36 cells the
base had a lower p50 than ClickHouse in 4 and a lower p95 in 9.
These are descriptive counts on the fixed fixtures.

### Comparison protocol

The base is `4f68d6f2`. The comparator is the native ClickHouse 27.1
harness at `5990dbac`. Each fresh process inserts the same ordered
fixture, merges all source parts, opens the result and retains both
columns in its first scan. No cache flush, no repeated warm scan. The
SDK timer starts after reopening and checking the active part list.
The ClickHouse timer wraps `readMergedPart`. Each runner verifies the
retained values in order after timing. The matrix rechecks the input
and merged file trees against the previous engine-specific pins.
Checksums, frame validation and publication have their normal cost.

On M2 Max, two independently shuffled windows each use every order of
five fresh processes twice. The five are two copies of each SDK and one
ClickHouse. Both windows were scheduled before observing either. The
primary statistic is the change in pooled first-scan p95. Keep both
windows visible as a consistency check. The 95% intervals resample
16 consecutive five-process blocks, circularly within each window,
4,000 times. An additional randomization draws two of the four SDK slots
per block without enforcing the original balance across blocks. Its
two-sided result is a sensitivity check. Intervals are descriptive,
without multiple-comparison correction. Nothing is trimmed for load,
time, order or a slow outcome.

Separately, each matrix cell runs one warmup per engine followed by
12 measured triples, twice in each possible order. Its p95 is highly
sensitive to one observation. The GEOROC repeats use 48 additional
SDK-only pairs for each part count and host, alternating launch order.
The sum of merge and scan is formed per process. The Linux runs use
Graviton CPUs 0–1 and EPYC CPUs 8–16. Graviton has a 320 MiB cgroup
limit, zero group swap and no OOM events. It reached its memory limit
during the run (542 max events). Host-wide swap counters increased.
Treat small timing differences cautiously.

### First scans against ClickHouse 27.1

Each entry is p50 / p95 in ms for the twelve measured triples. These
are separate from the long Mac windows. Trial means the reordered
decoder, excluding every buffer experiment.

| Host | Data | Parts | SDK base | Trial | ClickHouse 27.1 |
| --- | --- | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 4 | 2.105 / 3.311 | 2.311 / 5.549 | 0.759 / 2.672 |
| M2 Max | MTA | 8 | 2.482 / 17.596 | 2.174 / 7.001 | 0.746 / 0.914 |
| M2 Max | MTA | 16 | 1.871 / 7.100 | 1.851 / 6.273 | 0.780 / 0.881 |
| M2 Max | MusicBrainz | 4 | 3.619 / 9.819 | 3.304 / 7.344 | 1.319 / 6.435 |
| M2 Max | MusicBrainz | 8 | 3.460 / 5.853 | 3.010 / 7.742 | 1.246 / 2.177 |
| M2 Max | MusicBrainz | 16 | 3.711 / 10.636 | 3.952 / 10.533 | 1.302 / 1.736 |
| M2 Max | GEOROC | 4 | 4.136 / 23.053 | 3.675 / 8.285 | 3.053 / 7.049 |
| M2 Max | GEOROC | 8 | 4.586 / 7.930 | 4.181 / 9.140 | 2.821 / 9.067 |
| M2 Max | GEOROC | 16 | 5.131 / 55.509 | 4.734 / 11.049 | 3.687 / 9.826 |
| M2 Max | ChEMBL | 4 | 2.095 / 7.014 | 1.987 / 6.838 | 1.473 / 3.354 |
| M2 Max | ChEMBL | 8 | 1.985 / 2.104 | 1.894 / 4.234 | 1.540 / 1.901 |
| M2 Max | ChEMBL | 16 | 2.119 / 3.360 | 2.061 / 8.278 | 1.445 / 6.472 |
| Graviton | MTA | 4 | 1.111 / 1.157 | 1.129 / 1.460 | 0.631 / 0.703 |
| Graviton | MTA | 8 | 1.158 / 1.226 | 1.163 / 1.224 | 0.712 / 0.742 |
| Graviton | MTA | 16 | 0.784 / 1.163 | 0.796 / 0.837 | 0.766 / 0.833 |
| Graviton | MusicBrainz | 4 | 2.325 / 2.504 | 2.284 / 2.539 | 1.233 / 1.360 |
| Graviton | MusicBrainz | 8 | 1.817 / 1.856 | 1.764 / 1.858 | 1.176 / 1.241 |
| Graviton | MusicBrainz | 16 | 2.320 / 2.432 | 2.279 / 2.417 | 1.242 / 1.493 |
| Graviton | GEOROC | 4 | 3.540 / 4.012 | 3.423 / 3.793 | 3.333 / 6.334 |
| Graviton | GEOROC | 8 | 3.065 / 3.768 | 2.894 / 3.224 | 3.336 / 3.497 |
| Graviton | GEOROC | 16 | 3.906 / 4.256 | 3.836 / 4.059 | 3.412 / 3.603 |
| Graviton | ChEMBL | 4 | 1.408 / 1.453 | 1.373 / 1.758 | 1.059 / 1.960 |
| Graviton | ChEMBL | 8 | 1.751 / 1.930 | 1.702 / 1.773 | 1.312 / 1.610 |
| Graviton | ChEMBL | 16 | 1.732 / 1.807 | 1.727 / 2.324 | 1.566 / 3.381 |
| EPYC | MTA | 4 | 2.159 / 2.251 | 2.181 / 2.302 | 1.112 / 1.134 |
| EPYC | MTA | 8 | 1.776 / 1.891 | 1.782 / 1.846 | 1.027 / 1.117 |
| EPYC | MTA | 16 | 1.556 / 1.888 | 1.350 / 2.069 | 1.214 / 3.334 |
| EPYC | MusicBrainz | 4 | 4.586 / 4.808 | 4.606 / 4.767 | 1.785 / 1.874 |
| EPYC | MusicBrainz | 8 | 2.883 / 3.735 | 2.836 / 2.951 | 1.856 / 1.887 |
| EPYC | MusicBrainz | 16 | 2.199 / 3.021 | 2.219 / 2.247 | 2.017 / 2.099 |
| EPYC | GEOROC | 4 | 5.002 / 6.318 | 4.483 / 6.061 | 5.138 / 7.132 |
| EPYC | GEOROC | 8 | 3.908 / 4.737 | 4.071 / 4.400 | 5.179 / 7.170 |
| EPYC | GEOROC | 16 | 5.225 / 5.707 | 5.334 / 5.556 | 5.190 / 5.454 |
| EPYC | ChEMBL | 4 | 1.941 / 2.064 | 2.113 / 2.516 | 2.382 / 2.476 |
| EPYC | ChEMBL | 8 | 2.721 / 2.880 | 2.758 / 2.967 | 2.422 / 2.560 |
| EPYC | ChEMBL | 16 | 2.682 / 2.963 | 2.236 / 2.985 | 2.387 / 2.510 |

### Matched SDK controls

The following table combines the 12 matrix pairs and 48 independent
repeat pairs at each of 4, 8 and 16 parts for GEOROC. Each other
dataset uses only the three 12-pair cells. The intervals resample
within part count and source. A negative paired change is faster.
These are separate from the two Mac windows and include no ClickHouse
samples.

| Host | Dataset | Pairs | Scan wins | Median paired scan change | 95% interval, % | Median paired merge + scan change |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| M2 Max | MTA | 36 | 16 | +1.74% | [-3.35, +9.54] | +0.77% |
| M2 Max | MusicBrainz | 36 | 19 | -0.60% | [-8.01, +4.63] | -1.91% |
| M2 Max | GEOROC | 180 | 106 | -2.81% | [-5.34, -0.67] | -0.92% |
| M2 Max | ChEMBL | 36 | 22 | -2.70% | [-7.44, +1.08] | +1.73% |
| Graviton | MTA | 36 | 15 | +1.10% | [-0.69, +3.23] | +0.99% |
| Graviton | MusicBrainz | 36 | 22 | -1.21% | [-3.32, +0.35] | -0.61% |
| Graviton | GEOROC | 180 | 105 | -1.90% | [-3.12, -0.06] | -0.79% |
| Graviton | ChEMBL | 36 | 22 | -1.71% | [-4.74, +0.33] | -1.04% |
| EPYC | MTA | 36 | 13 | +1.96% | [-0.18, +3.08] | -0.01% |
| EPYC | MusicBrainz | 36 | 18 | +0.05% | [-0.45, +1.37] | +0.36% |
| EPYC | GEOROC | 180 | 65 | +2.52% | [+1.63, +3.55] | +0.79% |
| EPYC | ChEMBL | 36 | 12 | +4.47% | [+1.55, +7.80] | +1.00% |

### Rechecking this decision

On the trial, Crystal 1.22.3 passed 470 examples from 64 selected
spec files on Mac, 76 with `-Dwithout_mt` and 53 optimized LZ4
examples. Crystal 1.21.0 passed 171 examples and semantic compilation
for both Linux targets. Each Linux host passed 213 examples plus a
separate single-CPU run. The SDK input and output trees matched the
base on every host. Each runner checked retained rows in order.
These checks cover the selected fixtures and failure cases.

With the production decoder restored, the 470 selected examples,
76 single-threaded examples and 53 LZ4 examples passed on macOS.
The latter two runs overlap the selection. The six merge analysis
tests and nine dataset tests also passed.

The earlier 99-cell concurrent-reader study still replays. Its optional
`scripts/benchmark_wide_merge.py --check-source` check reports
`harness drift`. That archive records `e0fee84f` for the ClickHouse
runner. The base commit, working tree and new native builds agree on
`396bc5e0` for the canonical JSON source fingerprint. The 99-cell
study is separate from the 36 comparisons here.

Run `bash replay` in a fresh extraction of `wide-scan-tail.zip`
to revalidate the recorded data and reproduce the reductions.
The archive includes the rejected patches. It does not rerun an
engine or re-read temporary file trees. Repeat the benchmarks before
transferring these results to a different load, allocator, compiler,
data shape, CPU, decoder, lifetime, verifier or timer boundary.
