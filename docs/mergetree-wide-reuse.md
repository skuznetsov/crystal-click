# Reuse a checked WidePart

For repeated range reads of **one numeric column in an immutable offline
part**, open a reader for the lifetime of a block. It parses the schema
and marks once and keeps one read-only mapping. Ordinary opens and other
readers are unchanged. A single read was faster through the existing
API in the [complete batch test](#complete-batches).

[Per-type CSV](../benchmarks/mergetree_types/wide-reuse.csv) ·
[Batch CSV](../benchmarks/mergetree_types/wide-reuse-batches.csv) ·
[Raw samples](../benchmarks/mergetree_types/wide-reuse.json.gz) ·
[Reproduce](#reproduce)

The tables below describe the original reader before decoded frame reuse.
See [the earlier comparison against a retained ClickHouse 27.1 reader](mergetree-wide-hot.md)
for the updated read costs and the price of populating the cache. The
[earlier comparison](mergetree-wide-warm.md) also measured fresh C++ readers
with a warm MarkCache.

## Use the reader

This example reads the first mark of a direct UInt64 column named
`v`, then the full column into caller-owned storage. It writes the saved
first mark as RowBinary after the reader has closed.

```crystal
require "crystal-click/storage"

first = CrystalClick::WidePart.open_reusable_numeric(ARGV[0], "v") do |reader|
  saved = reader.read_numeric_mark_range("v", 0, 1, UInt64)
  buffer = Slice(UInt64).new(reader.row_count.to_i)
  reader.read_numeric_mark_range_into("v", 0, reader.mark_count, buffer)
  saved.each_with_index { |value, i| raise "mismatch" unless value == buffer[i] }
  saved
end

first.each { |value| STDOUT.write_bytes(value, IO::ByteFormat::LittleEndian) }
```

- Select an exact top-level `Int8/16/32/64`, `UInt8/16/32/64`,
  `Float32` or `Float64` column. The read type must match. Use the
  ordinary readers for wrapped, composite or other types.
- Marks start at zero. The count must be positive and excludes the
  terminal mark. Sum the relevant entries of `reader.mark_row_counts`
  for a partial range. The returned counts and typed arrays are independent.
- Supply an exclusive writable slice of exactly that length. The reader
  retains no reference to it. Consume its values before reusing it.
  **Discard its contents if a read fails.** A later frame may fail after
  earlier frames have written part of the range.
- Use the opening fiber only. The block result may retain owned data.
  Reader copies expire together on return, exceptions or source failure.
  A wrong range, column, type, buffer or fiber leaves the owner's reader
  usable. After a source error, inspect the part and open a new reader.

## What is checked

The Unix implementation captures the directory, the schema, count,
default codec, optional substream roster and the selected data and mark
files. It checks the opened data descriptor against the admitted identity
before mapping, rejects symlinks at the part and file entries, then
rechecks the sources before yielding. Each range read checks file identity,
size, modification time and Unix change time before writing. This catches
ordinary replacements, competing streams and in-place changes even when
mtime is restored. Accessors return the admitted metadata while the handle
is valid. They do not poll the filesystem.

Checksums on every compressed frame touched by a read remain mandatory.
Unread frames and the whole-part hashes in `checksums.txt` are outside
this guarantee. There is no global cache or unchecked reuse mode.

**Keep the part immutable from before open through block exit.** Use a
private offline copy or read-only snapshot. File status checks cannot
synchronize writers or provide an atomic snapshot. Concurrent truncation
can fault a mapped read. Never point this reader at a live mutating part.

## What can be reused

A writer can publish a completed immutable part for many independent
readers. Each reader needs its own block, fiber and output. Keep the
published version available until the last reader closes. A replacement
under the same name invalidates the old reader. The SDK does not provide
publication or reclamation coordination.

On Linux x86-64 and ARM64 and on macOS ARM64, the reader can hold one
additional directory descriptor. It resolves the original directory path
on every read and checks each direct child with a no-follow lookup relative
to the verified descriptor. The full-path checks remain the fallback.

The third consecutive read of a range can retain copies of complete frames,
including frames sliced by a mark boundary. Later overlapping ranges can
use them. A miss checks the live checksum before decoding. Admission also
checks the checksum of the private encoded copy. A hit compares **every
live byte** with that copy, including the checksum, header and payload.
Exact equality proves the same checksum still holds without hashing the
same bytes again. A mismatch triggers a live checksum check for diagnostics.
Even a checksum-valid replacement invalidates the reader. Source identity
checks still precede cache access. A hit only copies the selected decoded
bytes into caller storage.

A reader retains at most 32 entries, 1 MiB of decoded data and 128 KiB
of additional encoded data, plus bookkeeping. If the entire decoded
frame equals a suffix of the encoded frame after its header, the private
copy of that suffix serves both roles and counts once against the decoded
limit. This is common for literal-only LZ4 frames. The test uses exact
bytes and makes no assumption about the codec. Otherwise the two copies
are disjoint and the whole encoded frame counts against the 128 KiB limit.
An entry that cannot fit takes the ordinary checked decode path. No entry
retains a mapped view or the caller's storage. Invalidation or leaving the
block drops the references. Garbage collection can reclaim the memory later.

## Complete batches

On both hosts the median favored reopening for a single UInt64 read and
reuse from two reads onward in a warm process. At two reads, Linux p95
rose from 301 to 596 µs despite the median improvement. At four or more
reads, reuse won every measured pair on both hosts at the tested sizes.

Each [batch](../benchmarks/mergetree_wide_reuse_batches.cr) includes all
opens, reads, source checks and cleanup. Both paths use the same
preallocated output slices, one per read. Each output is checked byte for
byte after timing. Each size has 12 warmup pairs followed by 48 measured
pairs, alternating which API runs first. Times are p50 / p95 for the
**whole batch** in µs. Wins count pairs with lower elapsed time for reuse.

| Host | Reads | Reopen each time | Reuse within block | Wins |
|---|---:|---:|---:|---:|
| linux-x86_64 | 1 | 139.22 / 162.33 | 177.16 / 530.11 | 1/48 |
| linux-x86_64 | 2 | 275.93 / 301.31 | 214.81 / 595.53 | 44/48 |
| linux-x86_64 | 4 | 567.51 / 677.96 | 286.49 / 306.97 | 48/48 |
| linux-x86_64 | 8 | 1131.21 / 1254.49 | 424.66 / 446.24 | 48/48 |
| linux-x86_64 | 16 | 2255.50 / 2420.19 | 699.66 / 721.29 | 48/48 |
| macos-arm64 | 1 | 166.40 / 258.04 | 193.69 / 243.96 | 4/48 |
| macos-arm64 | 2 | 314.19 / 401.75 | 209.10 / 236.88 | 47/48 |
| macos-arm64 | 4 | 626.40 / 831.25 | 253.71 / 315.67 | 48/48 |
| macos-arm64 | 8 | 1246.88 / 1797.12 | 354.15 / 451.96 | 48/48 |
| macos-arm64 | 16 | 2739.94 / 3376.29 | 589.67 / 799.88 | 48/48 |

## Repeated reads and setup

The [direct probe](../benchmarks/mergetree_wide_reuse.cr) measures a
different question. Once a checked reader exists, how much time does
another scan take? Each path fills one preallocated typed slice. Fresh
uses `open_primitive_numeric_columns` with `verify_data_checksums: true`
and a complete read on every scan. Reuse pays setup once in a newly
launched process. Its timed reads include the source guard, checksum
verification, decompression and output. The full RowBinary comparison
runs outside the read timer on every iteration, including warmups.

| Host | UInt64 fresh open + read | Guarded read | Ratio of medians | One-time setup |
|---|---:|---:|---:|---:|
| Linux x86-64 | 147.27 / 183.93 | 32.69 / 33.60 | 4.50× | 480.98 / 520.68 |
| macOS arm64 | 162.33 / 188.42 | 24.42 / 27.54 | 6.65× | 361.46 / 403.33 |

Times are p50 / p95 in µs. Each type ran in 12 paired process rounds,
alternating order, with 12 warmups and 48 measured reads per process.
The [CSV](../benchmarks/mergetree_types/wide-reuse.csv) pools 576 samples
per host, type and arm. The guarded read beat fresh open plus read by
median in all 240 host/type rounds. The ratio includes the effect of both
metadata reuse and retaining the mapping.

The CSV also estimates the number of reads needed to cover setup by
dividing median setup by the median of the paired round savings and
rounding up. For UInt64 the estimate is five on Linux and three on macOS.
Setup here is the first open in a fresh process, measured before warmups.
This model excludes teardown and mixes first-use setup with warm reads.
Use the measured batches above for repeated work in a warm process.

## Compatibility and scope

Both machines used Crystal 1.22.3 in release mode. The hosts were an AMD
EPYC 9R14 on Linux x86-64 and an Apple M2 Max on macOS arm64. All ten
numeric types used the same physical Wide parts on both machines. Each
part contained one 65,536-row data mark, LZ4 frames and an ordered
RowBinary reference generated by ClickHouse 26.12.3.7.

On **each host**, official ClickHouse 26.12.3.7 and 27.1.1.2425 (testing)
servers attached copies of those parts. Each returned the same ordered
bytes. The [server check](../scripts/mergetree_rowbinary_server.py)
alternated RowBinary and Null for two warmup and six measured pairs per
type and version, 240 measured pairs in total. The 23,040 direct SDK
samples also matched the references. Both SDK paths rejected altered
frame checksums and a wrong reference for every host and type, covering
80 negative controls. The complete batch study is additional.

We also generated a second set of ten parts with 27.1.1.2425 on macOS.
Their physical files differed from the 26.12 set. Both hosts read the
same copies with CrystalClick and the native 27.1 server. The ordered
bytes agreed across readers and generators. This separate compatibility
check added 240 direct samples, 80 negative controls and 120 measured
server pairs. It contributes no timings to the tables above.

The measurements do not establish SQL speedups, C++ reader performance,
cold disk latency or multi-mark throughput. Functional tests also cover
compressed marks, multiple ranges, ZSTD and Delta.

## Reproduce

Replay the archive and compare both CSV tables. Use `--check-source`
only from the original measured checkout.
Add `--fixtures PATH` and `--fixtures27 PATH` to verify both original
sets of physical inputs.

```sh
python3 -B scripts/report_wide_reuse.py --check
python3 -B -m unittest discover -s scripts -p 'test_mergetree_types*.py'
```

For a new run, prepare the 65,536-row Wide fixtures once using the
[RowBinary recipe](mergetree-wide-rowbinary.md#reproduce) with 26.12.
Set `CH26` and `CH27` to the native official binaries. Generate the second
set once with 27.1 on the Mac. Copy both directories intact so that
each host has both sets.

```bash
cases=uint8,uint16,uint32,uint64,int8,int16,int32,int64,float32,float64
python3 -B scripts/mergetree_types.py prepare --clickhouse "$CH27" \
  --generator-version 27.1.1.2425 --fixtures build/wide/parts-27 \
  --rows 65536 --granularity 65536 --cases "$cases" --layouts wide
```

Run from the checkout root on each host with a fresh build directory.
Adjust CPU affinity to the machine. The [driver](../scripts/benchmark_wide_reuse.py) builds
the main probe. Compile the [batch probe](../benchmarks/mergetree_wide_reuse_batches.cr)
from the same sources before running the [batch driver](../scripts/benchmark_wide_reuse_batches.py).

```bash
set -eo pipefail
fixtures="$PWD/build/wide/parts-65536"
fixtures27="$PWD/build/wide/parts-27"
out="$PWD/build/reuse/results"
build="$PWD/build/reuse/probes"
mkdir -p "$out"
host=macos-arm64
pin=()
if [ "$(uname -s)" = Linux ]; then
  host=linux-x86_64
  pin=(taskset -c 8,9)
fi
python3 -B scripts/benchmark_wide_reuse.py build --build-dir "$build"
CRYSTAL_PATH="$PWD/src:$(crystal env CRYSTAL_PATH)" crystal build --release \
  benchmarks/mergetree_wide_reuse_batches.cr -o "$build/batches"
"${pin[@]}" python3 -B scripts/benchmark_wide_reuse.py run \
  --expect-host "$host" --fixtures "$fixtures" --build-dir "$build" \
  --output "$out/reuse-$host.json" --rounds 12 --warmups 12 --samples 48
"${pin[@]}" python3 -B scripts/benchmark_wide_reuse_batches.py \
  --fixtures "$fixtures" --build-dir "$build" --results "$out"
for v in 26.12 27.1; do
  if [ "$v" = 26.12 ]; then
    ch="$CH26"
    version=26.12.3.7
  else
    ch="$CH27"
    version=27.1.1.2425
  fi
  "${pin[@]}" python3 -B scripts/mergetree_rowbinary_server.py \
    --expect-host "$host" --clickhouse "$ch" --expect-version "$version" \
    --fixtures "$fixtures" --warmups 2 --samples 6 --output "$out/http-$host-$v.json"
done
"${pin[@]}" python3 -B scripts/benchmark_wide_reuse.py run \
  --expect-host "$host" --fixtures "$fixtures27" --build-dir "$build" \
  --output "$out/generated27-$host.json" --rounds 2 --warmups 1 --samples 3
"${pin[@]}" python3 -B scripts/mergetree_rowbinary_server.py \
  --expect-host "$host" --clickhouse "$CH27" --expect-version 27.1.1.2425 \
  --fixtures "$fixtures27" --warmups 2 --samples 6 \
  --output "$out/generated27-http-$host.json"
```

Collect the twelve JSON files in one results directory. The
[report script](../scripts/report_wide_reuse.py) checks the host,
source and fixture identities, timing boundaries, sampling protocol and
server revisions before replacing the archive and both CSV files.
Refresh the tables in this guide when publishing a new measurement.

```sh
python3 -B scripts/report_wide_reuse.py --import-dir "$out" \
  --fixtures "$fixtures" --fixtures27 "$fixtures27"
```
