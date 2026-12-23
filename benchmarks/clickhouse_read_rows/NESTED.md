# Comparing nested Compact scans with ClickHouse 26.12

This case reads only `items Array(Tuple(x UInt32, y Nullable(Int32)))`
from 8,192 rows in physical key order. The three native MRK4 parts have
4 × 2,048 rows, 64 × 128 rows, and 64 × 128 rows with longer arrays
and larger compression blocks. The first two produce identical RowBinary.
The dense case changes both the element count and the frame layout.

## Reproduce

Use the official ClickHouse 26.12.3.7, 26.12.4.8, 26.12.4.10, 26.12.4.11 or 26.12.4.12 executable
for fixture generation. Each must reproduce the same nine pinned hashes.
For the C++ side use a disposable source checkout with its dependencies
at the exact `VERSION_GITHASH` from 26.12.4.8. Release packaging can
change the last version component in the source tree. The driver checks
the compiled source revision as well as the 26.12 series. Reconfigure
after changing revisions. Use a clean source tree for the reader code.

The allocation pass requires macOS with the system allocator and
`malloc_logger`. Use Python 3.9 or newer, Crystal with Boehm, Clang,
CMake and Ninja. From the CrystalClick root set `ch_src`, `clickhouse`,
`CC`, `CXX` and `work` to absolute paths. Use a new work directory on
a volume large enough for a ClickHouse build.

```sh
set -eu
test "$(git -C "$ch_src" rev-parse HEAD)" = 4eee6cbf676da4861116da8b739389ae5e73c9a6
mkdir -p "$work/tmp" "$work/cache"
export TMPDIR="$work/tmp" CRYSTAL_CACHE_DIR="$work/cache"
printf '\nadd_subdirectory("%s/benchmarks/clickhouse_read_rows" "${CMAKE_BINARY_DIR}/read_rows")\n' \
  "$PWD" >> "$ch_src/CMakeLists.txt"
cmake -S "$ch_src" -B "$work/build" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release -DENABLE_LIBRARIES=OFF -DENABLE_TESTS=OFF \
  -DENABLE_BENCHMARKS=OFF -DENABLE_THINLTO=OFF -DENABLE_RUST=OFF \
  -DENABLE_JEMALLOC=OFF -DENABLE_EMBEDDED_COMPILER=OFF \
  -DCMAKE_C_COMPILER="$CC" -DCMAKE_CXX_COMPILER="$CXX"
cmake --build "$work/build" --target clickhouse-read-rows --parallel 10
crystal build --release benchmarks/compact_columnar_mark_probe.cr -o "$work/probe"
bash scripts/generate_compact_nested_readrows_fixtures.sh "$clickhouse" "$work/parts"
python3 -B scripts/compact_nested_read_rows.py --crystal "$work/probe" \
  --cpp "$work/build/read_rows/clickhouse-read-rows" --fixtures "$work/parts" \
  --scratch "$work/tmp" --output "$work/results.json"
```

The generator checks `CHECK TABLE` and pins nine SHA-256 hashes covering
the data, marks and independently queried RowBinary. Keep the generated
parts in place because their paths are absolute. Before each series the
driver flips a checksum byte in the final compressed frame on a copy and
separately flips the last oracle byte. Both readers must reject both
controls. Every warmup and measured scan compares its entire output with
the oracle. The driver rechecks the file hashes after each series.

## Measurement boundary

Each process performs six warmups and twenty measured scans. Twenty
process pairs alternate which implementation starts first. The JSON
contains raw samples in process order, binary hashes and pooled medians
and nearest-rank p95 values. Use `--pairs 2` for a smoke test.

* A single reader visits all positive marks in order. Crystal uses
  `each_columnar_mark(immutable: true)`. C++ calls `IMergeTreeReader::readRows`
  once per mark and continues through the contiguous range. Both retain
  each mark until serialization. The OS page cache is warm.
* Readers are prepared before the read timer. The C++ part stays loaded
  across scans. Crystal opens a fresh reader and collects before timing.
  C++ reports reader preparation separately. The read timer includes
  creation of the result containers. Write timing covers serialization
  into a pre-sized sink. Total latency adds the two intervals per sample.
  It excludes sink setup, oracle comparison, process startup and SQL.
* Crystal reports deltas in Boehm `GC.stats.total_bytes`. A separate C++
  run records system allocator requests and requested bytes. Total bytes
  include the output sink. These counters have different coverage and
  rounding. Neither measures peak live memory or RSS. Avoid interpreting
  the byte ratio as a memory footprint ratio.

## Stage profiling

Start with the plain build and fixtures above. Keep a copy of the plain
executable before instrumenting the disposable checkout. The nested patch
is specific to the pinned 26.12 revision. Use a separate checkout for the
older UInt64 profile patch.

```sh
cp "$work/build/read_rows/clickhouse-read-rows" "$work/plain-cpp"
python3 -B benchmarks/clickhouse_read_rows/apply_profile_patch.py --nested "$ch_src"
cmake -S "$ch_src" -B "$work/build" -DCLICKHOUSE_READ_ROWS_PROFILE=ON
cmake --build "$work/build" --target clickhouse-read-rows --parallel 10
crystal spec -Dnested_columnar_profile spec/nested_columnar_profile_spec.cr
crystal build --release -Dnested_columnar_profile benchmarks/compact_columnar_mark_probe.cr \
  -o "$work/profile-crystal"
python3 -B scripts/compact_nested_read_rows.py --crystal "$work/probe" \
  --cpp "$work/plain-cpp" --profile-crystal "$work/profile-crystal" \
  --profile-cpp "$work/build/read_rows/clickhouse-read-rows" \
  --fixtures "$work/parts" --scratch "$work/tmp" --output "$work/profile.json"
```

Run a multiple of four rounds to balance process position and the preceding
implementation. Each round includes both plain and profiled executables.
Use the plain runs for latency comparisons. Profile counters cover only the
selected single-reader case. The Crystal counters are process-global. Both
sets of timers perturb the measured work, especially short calls. Counters
are emitted after timing. The driver rejects missing counters, unexpected
frame counts or payload sizes, and summed stage times exceeding read time.
The additional native allocation replay uses the plain binary.

* **Codec and checksum.** Time the LZ4 decoder and CityHash128 separately.
  The driver checks the decoded size against one UInt64 size per row plus
  nine bytes per nested tuple. A frame for the primary key would violate
  the expected count and size.
* **Mapping and storage.** Crystal times opening the scan image, including
  path and descriptor checks, the file budget, mmap and descriptor close.
  Index detachment, geometry checks and munmap are outside that interval.
  The storage timer covers allocation of each detached output buffer with
  its private padding. It excludes decompression and metadata slabs.
  On these parts the default Crystal scan maps once per scan and allocates
  one output buffer per selected mark. Older profiles omit both counters.
* **Copies.** Crystal counts copies of decoded frame intervals and tracks
  complete frames decoded directly into the destination. The profile specs
  exercise aligned, partial and disjoint intervals. C++ times buffered
  `readBig` transfers from the decompressed frame to numeric columns,
  including the NULL map. Scalar reads of array sizes are in offset time.
  No counter claims to cover all process-wide memory traffic.
* **Validation and offsets.** Crystal times array size validation and
  prefix construction, a full 0/1 NULL flag check, and binding borrowed
  lanes with budget checks. ClickHouse times position-independent size
  reads and prefix construction, including allocation and any untimed
  refill work. It subtracts nested checksum, LZ4 and buffered copy scopes.
  Separate timers cover Tuple size consistency, the Nullable all-zero
  probe and size consistency. The all-zero test can stop early. It does
  not enforce Crystal's per-byte invariant.
* **Residual.** Subtract the disjoint measured intervals from each profiled
  read before computing percentiles. Remaining time includes allocation,
  dispatch, uninstrumented checks, buffer setup, I/O and timer overhead.
  A difference in residuals cannot identify any one of those costs.

## Comparing two Crystal decoder revisions

For the exact-output experiment build the two Crystal probes above from
the candidate and build a second pair from the baseline with the same
compiler. Keep the C++ binaries fixed. Run the six arms in a multiple of
six rounds. Each arm occupies each position and follows every other arm
once per cycle. Use the three uninstrumented binaries for read latency
and the other three for attribution. Each binary must reject both corrupt
controls before sampling. The allocation replay remains separate.

```sh
mkdir "$work/base"
git archive ea825fc src benchmarks/compact_columnar_mark_probe.cr | tar -x -C "$work/base"
(
  cd "$work/base"
  crystal build --release benchmarks/compact_columnar_mark_probe.cr -o "$work/plain-base"
  crystal build --release -Dnested_columnar_profile benchmarks/compact_columnar_mark_probe.cr \
    -o "$work/profile-base"
)
compare_decoders() {
  python3 -B scripts/compact_nested_read_rows.py --pairs 24 --samples 20 \
    --crystal "$work/probe" --profile-crystal "$work/profile-crystal" \
    --baseline-crystal "$work/plain-base" --baseline-profile-crystal "$work/profile-base" \
    --cpp "$work/plain-cpp" --profile-cpp "$work/build/read_rows/clickhouse-read-rows" \
    --scratch "$work/tmp" "$@"
}
compare_decoders --fixtures "$work/parts" --output "$work/primary.json"
bash scripts/generate_compact_nested_readrows_fixtures.sh "$clickhouse" "$work/replay"
compare_decoders --fixtures "$work/replay" --reverse-layouts --output "$work/repeat.json"
```

## Disjoint padded decoder replay

Use the six-arm procedure above with `git archive 37eca55` for the baseline
and add `--require-disjoint-padded` to the driver invocation. The candidate
profile must report one disjoint padded decode per selected frame. The
baseline predates the counter. The existing checks on direct frame bytes,
checksum calls, zero interval copies and ordered RowBinary still apply.

For a separate padding-only control, copy the candidate sources to a scratch
tree. In `compressed_block.cr` change only the LZ4 dispatch in the padded
destination branch from `decode_into_disjoint_padded` to `decode_into_padded`.
Build a third plain release probe there. Compare the three Crystal binaries
in all six process orders, four cycles, with identical warmups, corruption
controls and byte comparisons. This separates the effect of supplying a
padded buffer to the previous decoder from the new short-token and match
loops. Do not use the control in the six-arm comparison with ClickHouse.

## Short-distance and overlap replay

Use the six-arm procedure with baseline `447e58b` and
`--require-disjoint-padded`. Both Crystal revisions have the same padding
contract. Run the structural profile separately from the timed binaries.

```sh
for layout in marks4 marks64 dense64; do
  part=$(cat "$work/parts/$layout/part.path")
  records=65
  if [ "$layout" = marks4 ]; then records=5; fi
  python3 -B scripts/profile_compact_lz4_sequences.py "$part/data.bin" \
    --marks "$part/data.mrk4" --records "$records" > "$work/$layout.json"
done
```

The record count includes the terminal mark. The script follows the MRK4
coordinates from the first items slot to the next primary key and requires
one complete LZ4 frame per items interval. It skips primary key frames.
`overlapping_match_bytes` counts the entire length of each match longer
than its distance. `overlap_bytes` counts only the excess over that
distance. `fast_token_00` applies the decoder's 18-byte input and 32-byte
output margins. Refresh those predicates if the fast loop changes.
These counts describe the input distribution. Use the native probe for
checksums, ordered RowBinary equivalence and elapsed time.

## Sixteen-byte match replay

Use the six-arm procedure with baseline `9e78e2a` and
`--require-disjoint-padded`. The structural profile above counts matches
of at least 16 bytes separately from stores. `long16_safe_full16_chunks`
counts whole chunks with distance at least 16. The decoder uses wide
copies only for matches of at least 19 bytes at those distances.
`padded16_matches` counts those matches and `padded16_stores` includes
their last partial chunk when 9 to 15 bytes remain. The forward loop
can copy an overlapping match if each load ends at or before its own
destination. `fast_zero_literal_matches` counts eligible zero-literal
tokens for lengths 4 through 18, including `fast_token_00`.

To compare the Crystal revisions on a second machine without compiling
ClickHouse, build both release probes natively with the same compiler and
CPU flags. Generate the pinned fixtures as above. This smaller test uses
the same two corruption controls, warmups, checksum policy and RowBinary
comparison. It alternates the two processes and reverses their starting
order on replay. It supplies no C++ timing.

```sh
python3 -B scripts/compare_compact_crystal_readers.py \
  --baseline-crystal "$work/plain-base" --crystal "$work/probe" \
  --fixtures "$work/parts" --scratch "$work/tmp" --output "$work/paired.json"
python3 -B scripts/compare_compact_crystal_readers.py --reverse-layouts \
  --baseline-crystal "$work/plain-base" --crystal "$work/probe" \
  --fixtures "$work/replay" --scratch "$work/tmp" --output "$work/paired-replay.json"
```

Record the host CPU and executable architectures alongside the results.
`driver_machine` identifies the Python process. Cross-compiled x86-64
executables under Rosetta can check correctness and generated code.
Measure on native x86-64 hardware before drawing conclusions about Intel
latency.

## Compact read tail replay

Use the six-arm procedure with baseline `bf1f86b`, `--pairs 48 --samples 20`
and `--require-disjoint-padded`. Generate the second fixture set separately
and replay with `--reverse-layouts`. Check each run on its own before pooling
the 1,920 timed reads per arm and layout. For uncertainty estimates resample
matched process rounds within each run, keeping each group of 20 scans intact.

To isolate the two changes, build two more plain probes from the baseline.
For one, take only `compact_columnar_mark.cr` from the candidate. For the
other, take only `compact_uint64_scan_image.cr` and `mmap_data_source.cr`.
Run all 24 orders of these probes, baseline and candidate twice with the
same controls. Use separate instrumented builds for attribution. To compare
mapping and storage directly, backport only those timers and their counters
to a disposable baseline tree.

For each profile and layout, sort scans by total read time. Compare mean
stage times on scans in the 45–55% and 92.5–97.5% rank bands. Adding
individual stage p95 values mixes different scans. Keep mapping separate
from output allocation and from work outside the measured intervals.

## Repeated immutable mapping replay

Use the six-arm procedure above with baseline `23aa30d`, 48 rounds and
20 samples. Add `--reuse-mapping --require-disjoint-padded` to both
invocations. Generate the second set independently and reverse layout
order. The baseline still runs `immutable` on a fresh reader per sample.
The candidate runs `reused` with one reader and a single read-only mapping
per process. Both open their readers outside the read timer. The candidate
also opens and closes its mapping outside that timer. C++ keeps the part
loaded and prepares the reader before each timed read.

Each Crystal process forces a Boehm collection before every scan. The
reused probe scales the cumulative transport ceilings by the number of
warmups and samples plus two for preparation. Library defaults stay
unchanged. A separate profile checks for exactly one mapping during
preparation, no frame decoding during setup and zero remaps across all
warmups and timed scans. Each read must still authenticate and decompress
all selected frames and match the entire ordered RowBinary oracle.

For each layout, `process_preparations` records `preparation_ms`,
`preparation_gc_bytes` and `first_scan_read_ms` per candidate process.
The first scan is also the first of six warmups. It can fault in pages of
the new mapping even when the OS page cache is warm. Use the plain runs
for comparisons and report these costs separately from steady-state reads.
The [results](../../docs/COMPACT_TYPED_READER_FRONTIER.md#reusing-a-compact-mapping)
also compare both mapping policies with the same reader lifetime.

## Comparing two versions with mapping reuse

To isolate the [path allocation change](../../docs/COMPACT_TYPED_READER_FRONTIER.md#retained-mapping-path-allocations),
build the plain and profiled baseline from `25a0df5`. Use the same
six-arm commands, 48 rounds and two fixture sets as above. Add all
three flags to both invocations.

```sh
--reuse-mapping --baseline-reuse-mapping --require-disjoint-padded
```

Both Crystal versions then prepare one reader and mapping per process.
The driver records `crystal_mode` and `baseline_crystal_mode` as `reused`
and checks preparation and every scan in both profiled versions.
Omit `--baseline-reuse-mapping` to keep the older fresh-mapping control.
The driver rejects baseline reuse without a matching reused candidate
and a complete set of plain and profiled binaries.

Compare `read_bytes` in the plain Crystal runs with identical paths.
This is Boehm's allocation counter, which includes allocator rounding.
Path length changes the allocation size of a copied string. Counters
instrumented inside Crystal's allocation functions can isolate the
request size and frequency but these builds must stay out of the
latency comparison.

## Comparing scoped slab reuse

Use the [two-revision procedure](#comparing-two-crystal-decoder-revisions)
with `a445b32` as the baseline and 48 rounds. Copy the candidate probe
into the baseline checkout before building both plain and profiled
executables. This gives both arms the same first-read allocation counter.
The probe checks for the scoped API at compile time, so the baseline can
run its existing `reused` mode. Keep the C++ build, pinned inputs and
independent reverse-order replay from that procedure. Add these flags
to both driver invocations.

```sh
--reuse-mapping --baseline-reuse-mapping --candidate-slab --require-disjoint-padded
```

Both versions keep a single reader and mapping open. The `reused-slab`
candidate retains private storage across complete scans. Each scan must
authenticate every selected frame, retain the entire mark range through
serialization, match the per-mark row grid and produce byte-identical
RowBinary. The opaque scan is valid only during its callback. The read
timer includes acquisition, reset, decode and release, including the
file stamp checks before and after the callback. The serializer has its
own timer. Building the sink, checking rows, comparing bytes and forcing
a Boehm collection before each read are outside both timers.

The first of six warmups allocates the slabs on demand. Compare
`first_scan_read_ms` and `first_scan_read_gc_bytes` separately from mapping
preparation and the 20 steady-state samples per process. Profile
`storage_calls` counts logical destination requests, including slices of
existing blocks. Use plain `read_bytes` for Boehm allocation volume.
The [scoped scan results](../../docs/COMPACT_TYPED_READER_FRONTIER.md#reusing-decoded-storage-between-scans)
also report the unrounded requests from a separate allocation probe.

## Comparing scoped descriptor reuse

To isolate descriptor and lane binding costs, use `ecddf3f` as the
baseline in the [two-revision procedure](#comparing-two-crystal-decoder-revisions).
Both revisions must support `with_reusable_columnar_scan`. Build them with
the same probe and pass these flags for both fixture sets.

```sh
--pairs 48 --samples 20 --reuse-mapping --baseline-reuse-mapping \
  --candidate-slab --baseline-slab --require-disjoint-padded
```

Use `--reverse-layouts` for the second set. Check that both
`baseline_crystal_mode` and `crystal_mode` are `reused-slab` in the
result. Omitting `--baseline-slab` measures the older owned-mark path
against the scoped candidate and includes the effects of slab reuse.
The read interval includes clearing any retained lane bindings on exit.
Check the first read separately because it grows the descriptor pool.
Compare plain latencies and Boehm bytes across revisions. Use the profile
arms to check the number of bindings, decoded bytes and checksums.
The [scoped descriptor measurements](../../docs/COMPACT_TYPED_READER_FRONTIER.md#reusing-scoped-mark-descriptors-and-lane-bindings)
include a separate comparison of packed, 16-byte and 64-byte placement.

## Comparing CityHash128 loads

Repeat the [scoped comparison](#comparing-scoped-descriptor-reuse) with
`e72e975` as the baseline. Both builds already reuse descriptors. Use
plain `read_ms` for scan latency and separate `profile_checksum_ns`
samples for time spent hashing. Both checksum timers stop before the
comparison with the stored 128-bit value. Keep checksum verification
enabled on every scan.

For a hash-only control, follow the `items` offsets in `data.mrk4`.
Each positive mark in these fixtures has four substreams in one frame.
Hash the nine-byte codec header and compressed payload once per frame.
Skip the preceding 16-byte checksum and the separate `pk` frames. Match
both checksum halves before timing. The three layouts select 4, 64 and
64 frames with respectively 92,646, 98,632 and 259,363 bytes hashed per
scan. Recompute those counts if the fixture pins change.
See the [CityHash128 measurements](../../docs/COMPACT_TYPED_READER_FRONTIER.md#cityhash128-on-compact-frames)
for the inlining controls and the full reader comparison.

## Comparing the disjoint LZ4 loop

Use `f4c4491` as the baseline in the
[scoped comparison](#comparing-scoped-descriptor-reuse). Keep both
readers in `reused-slab` mode and pass `--require-disjoint-padded`.
Use the [structural profile](#short-distance-and-overlap-replay) to
check the sequence mix outside timing. On each scan the expected
counts for the selected `items` frames are as follows.

| Layout | Checksums and decodes each | Bytes hashed | Bytes expanded |
| --- | ---: | ---: | ---: |
| marks4 | 4 | 92,646 | 249,820 |
| marks64 | 64 | 98,632 | 249,820 |
| dense64 | 64 | 259,363 | 802,789 |

Compare `read_ms` from plain builds and `profile_lz4_ns` from separate
instrumented builds. Check `profile_lz4_calls` and
`profile_checksum_calls` on both sides. In Crystal require one direct
disjoint padded decode per frame, without mapping or slice copies
during the read. Keep the corrupted checksum and incorrect RowBinary
controls for all six arms. See the
[decoder measurements](../../docs/COMPACT_TYPED_READER_FRONTIER.md#disjoint-lz4-cursors-on-compact-frames)
for the observed scope and limitations.

### Short match copy policies

For the [short match comparison](../../docs/COMPACT_TYPED_READER_FRONTIER.md#short-lz4-match-copies-on-compact-frames)
use `f437d5d` as the baseline with the same flags and counters above.
Separate matches without literals by actual distance. Count distance
one separately from word copies at distance eight or more. Check
lengths 4 through 18, forward dependencies and the logical cursor at
the fast-loop margins. Use the plain reader to select the copy policy.
Keep the instrumented decode times and the bytewise RowBinary check.

### Match extensions and compiler output

For the [extension comparison](../../docs/COMPACT_TYPED_READER_FRONTIER.md#keeping-match-extensions-in-the-compact-lz4-loop)
use `67b519b` as the baseline and the same six arms and flags as
above. Repeat both fixture orders for a second comparison. Keep
exploratory builds out of the reported runs. For each Crystal tree
emit optimized IR and assembly separately from the timed builds.

```sh
crystal build --release --no-debug --emit llvm-ir,asm \
  benchmarks/compact_columnar_mark_probe.cr -o "$work/reader-$label"
```

Inspect the inlined loop in `CompressedMarkReader::decode_indexed_frame`
and compare its disassembly in the timed plain and profiled binaries.
For ClickHouse use the Release compile command for
`src/Compression/LZ4_decompress_faster.cpp` in `compile_commands.json`.
Redirect the object to scratch and verify it matches the linked build's
object. Replace `-c` with `-S -emit-llvm` for IR or `-S` for assembly,
redirecting the output and dependency files. Check the selected
`decompressImpl` specialization against frame sizes and dispatch.
The upstream `contrib/lz4` decoder is a separate implementation.

Count single-byte extensions only where the fast margins hold.
Distinguish short tokens that read the preceding output from those
that only depend on cursor advance. Check a continued length at input
offset 17, a 33-byte match with 32 logical bytes left and a dependent
match after an extension. Keep checksum and RowBinary controls enabled.

### RowBinary numeric runs

For the [RowBinary comparison](../../docs/COMPACT_TYPED_READER_FRONTIER.md#rowbinary-numeric-runs-on-compact-arrays)
build the baseline at `248f5d9` and the current reader with the same
probe. Use the six-arm comparison with `--pairs 48 --samples 20`,
`--reuse-mapping --baseline-reuse-mapping`,
`--candidate-slab --baseline-slab` and `--require-disjoint-padded`.
Run both fixture orders, using `--reverse-layouts` on the second copy,
then repeat the pair. Report the plain arms' `write_ms` separately from
`read_ms` and the per-scan sum `total_ms`. Keep the output comparison
outside the timer and include the final flush in each write. Inspect
`write_bytes` separately from total bytes, which include the output sink.

Emit Crystal IR as above. In `CompactColumnarMark#execute_row_program`
follow the two-field case from the binding loads to the loop back edge.
Check whether the inner loop visits the opcode switch. For ClickHouse,
emit IR from the Release commands for `read_rows.cpp` and
`Serialization{Array,Tuple,Wrapper,Nullable,Number}.cpp` without
`CLICKHOUSE_READ_ROWS_PROFILE`. Inspect the `IColumn` overloads of
`serializeBinary` and compare the call sites to the linked plain binary.
The overloads that serialize a `Field` follow a different path.

### Grouped writes and caller-owned output

For the [grouped write comparison](../../docs/COMPACT_TYPED_READER_FRONTIER.md#reserving-rowbinary-output-for-numeric-groups)
build the baseline from `73bb87c` with its own probe. Build the candidate
from the same source twice, with and without `-Dcompact_rowbinary_slice`.
Use `--release` for all binaries. Add `-Dnested_columnar_profile` only
to the profile builds. The new flag affects `reused-slab` only.

Use the six-arm procedure above with the flagged candidate. Check
`write_scope=all_rows_to_Bytes(capacity=oracle_bytes)` on both flagged
binaries and `all_rows_to_IO::Memory(capacity=oracle_bytes)` on the
baseline. Each candidate write returns a byte count. Compare exactly
that prefix, including its length, with the full oracle after timing.
Retain the wrong-oracle and damaged-checksum controls. Run the unflagged
candidate alongside the flagged one and the baseline in a separate
balanced comparison to isolate the effect of the destination. Keep
the C++ sink, reader and timing boundaries unchanged.
