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
* Both probes now report `scan_ns` for a full scan of the merged key and
  value columns after the merge and after stopping the concurrent readers.
  The interval includes comparison against every expected key and payload.
  The SDK opens its table before the interval, then calls `scan_typed` with
  catalog validation and typed String materialization. C++ selects the part
  before the interval, then constructs its reader and checks column views
  through `getDataAt`. This is a checked end-to-end scan with different API
  costs. It does not isolate decompression or measure a retained reader.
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

## Comparing LZ4 density

Measure the four initial directories together and the merged directory
separately. Sum the file lengths, including marks, indexes and metadata.
Keep the checked directory digests and ordered RowBinary hashes. A smaller
String payload alone cannot establish a smaller part.

The UInt64/String writer and merge sink use the same bounded LZ4 paths.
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
