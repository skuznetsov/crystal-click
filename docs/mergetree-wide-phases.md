# Inside a Wide readRows call

[Measured results](#measured-results) · [CSV](../benchmarks/mergetree_types/wide-phases.csv) ·
[Raw samples](../benchmarks/mergetree_types/wide-phases.json.gz) · [Reproduce](#reproduce)

**First-use stream setup is the largest difference to investigate.**
The [ownership study](mergetree-wide-ownership.md) found a 27.6 µs
difference between two medians for a checked UInt64 read on Linux 27.1.
Repeating it with the same ordinary binaries gave **67.28 µs** in C++
and **39.53 µs** in CrystalClick. The difference was **27.75 µs**.
All 16 round medians pointed in the same direction. The shared Mac gave
a 25.02 µs difference on 27.1.

On Linux 27.1 the diagnostic C++ build spent **22.18 µs** at p50 in
`estimateMarkRangeBytes` and **7.27 µs** building the read buffer,
excluding nested timers. The estimate includes synchronous mark loading
on this path. The ordinary harness creates a new reader for every scan,
passes a null mark cache and disallows skipping marks. CrystalClick
parses marks as part of opening the part, **before** its read timer starts.

This matters more than the result-column allocation. Include each harness's
own preparation and the Linux 27.1 medians become **82.83 µs** for C++
and **161.35 µs** for CrystalClick. C++ already has an attached, loaded
part when it constructs the reader. CrystalClick reopens a path and
validates metadata. These are different initial states. Neither comparison
predicts SQL latency, steady-state throughput over many marks or a server
speedup. The [follow-up study](mergetree-wide-first-use.md) tests verified cache
hits, LZ4 match copying and a faster SDK open on these same parts.
See the [server notes](CLICKHOUSE_SERVER_PERFORMANCE.md) for transfer limits.

## What the counters establish

- **LZ4.** On Linux 27.1, eight decoder calls took 24.96 µs at p50 in
  C++ and 19.50 µs in CrystalClick. The Linux C++ decoder took 32.67 µs
  with 26.12. On the Mac it took 21.12 and 20.54 µs respectively.
  The data identify the changing interval. They do not isolate a change
  in decoder implementation, compiler output or CPU dispatch.
- **Checksum.** Both readers hashed eight frames. Each mark supplied
  10,186 bytes to CityHash, excluding eight 16-byte stored digests.
  The median cost was under 1 µs on both hosts. No check was disabled.
- **Copies.** Every profiled C++ 26.12 scan decompressed seven frames into
  the destination and copied one 65,536-byte frame from its working buffer.
  In 27.1 all eight decoded directly into the column. The padding-aware
  [27.1 branch](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Compression/CompressedReadBufferFromFile.cpp)
  admits the last whole frame where the
  [26.12 branch](https://github.com/ClickHouse/ClickHouse/blob/4eee6cbf676da4861116da8b739389ae5e73c9a6/src/Compression/CompressedReadBufferFromFile.cpp)
  requires room inside the remaining logical length. Both staged 1,289
  compressed bytes. These counters exclude internal LZ4 match copies,
  kernel copies, general-purpose metadata moves and subsequent RowBinary writes.
- **Allocations.** Reuse removed one 1,048,576-byte ClickHouse allocation
  request on all four builds. In the ordinary Linux 27.1 run, the fresh
  and reuse medians differed by 1.67 µs. The full reuse profile still
  observed a median of 110 libc++ allocation calls and 91 releases per
  mark, alongside six ClickHouse allocations, one realloc and three frees.
  Their combined measured p50 was 9.98 µs. The full read median rose
  from 68.95 µs with the lighter probes to 78.30 µs with allocation
  timers. The latter perturbation is comparable to the recorded cost.
  The counts identify work. **Do not treat 9.98 µs as recoverable time.**

## Reading the tables

The [runner](../scripts/benchmark_wide_phases.py) measures a single
65,536-row Wide mark, one `v UInt64` column, one worker, with a warm OS
cache. Input values cycle modulo 251. The LZ4 data stream is 10,314 bytes
and the output is 524,288 bytes. Each scan checks the full ordered
RowBinary oracle. The C++ harness also checks three writer implementations
in rotating order and verifies unique ownership and unchanged storage
on the reuse path. The ordinary timings exclude writing. Reader preparation
and opening are reported separately and as per-scan sums with reading.

Each host and series has **eight arms**. C++ runs fresh and reusable
columns in three builds. CrystalClick runs the same caller-supplied slice
API with and without diagnostics. Sixteen rounds form two balanced
Williams blocks. Every arm occupies each position twice and follows
every other arm twice within rounds. A new process runs 12 warmups and
48 retained scans per arm per round. This gives 768 samples per arm
and 24,576 retained scans overall. Each arm in each campaign must also
reject a damaged checksum and a changed oracle. No outliers were trimmed.
p50 is the median and p95 uses nearest rank. Small sub-microsecond
measurements include clock resolution and scheduling noise.

### Timing boundaries

1. **Ordinary** uses the exact baseline executable hashes from the
   ownership archive. C++ `read_ns` wraps the matrix output slots,
   any reset of the supplied column, `readRows` and shape checks.
   CrystalClick `read_ns` is the scan interval less its nested write.
   The CSV includes the ordinary setup intervals and their paired sums.
2. **Lean** adds [exclusive wall timers](../benchmarks/clickhouse_read_rows/WidePhases.h)
   to C++ on the reader thread. Each interval subtracts the elapsed time of
   its timed children once. The [decoder probes](../scripts/wide_phase_compression.py)
   cover the LZ4 call, the CityHash calculation, the compressed staging
   path, buffered output and actual bytes returned by `pread`. Direct
   output records bytes and calls only. The two reads delivered 10,362
   bytes, including the 48-byte mark stream. A buffered prefix is timed
   separately from a refill. The reader probes separate the range estimate,
   the local read-buffer factory and the remaining method bodies.
3. **Full** also times [allocator calls](../scripts/wide_phase_allocations.py)
   in ClickHouse's allocator, tracked allocator and aligned buffer, plus
   the underlying libc++ `new` and `delete` requests. It counts requested
   bytes, including the new size for realloc. Aligned realloc fallbacks
   contribute their actual allocation and release calls. Unknown release
   sizes are zero. This covers the instrumented sites inside the read
   interval. It excludes general libc calls elsewhere, heap residency,
   destruction after the timer and work on other threads.
4. **Crystal profile** uses the existing SDK counters around the checked
   `read_numeric_mark_range_into` call, with one process-scoped worker in
   the generated single-reader probe. An initial thread-local diagnostic
   lost frames on 7 of 1,920 Mac pilot scans. The replacement recorded
   eight checksums, eight decompressions and one map/unmap pair on each
   of 4,800 preflight scans per host and every retained profile scan.
   No SDK code changed. Mapping time covers `mmap` and `munmap`. File
   operations include the instrumented size, open, stat and close calls.

### How the difference is calculated

A difference of medians cannot be split by adding medians of phases.
The final table uses **means** with equal counts in each arm. It starts
with the lean C++ and profiled CrystalClick read intervals. Decoder and
hash are direct differences. Copies sum C++ staging and buffered output.
Estimate and buffer are exclusive C++ costs. The I/O column subtracts
CrystalClick file and mapping time from C++ `pread`. It balances the
accounting across different scopes. Interpret it together with estimate
and buffer. Rest subtracts the remaining CrystalClick time from all
other C++ time. Probe adjustment is the ordinary mean gap minus the
profiled mean gap. It includes differences between processes and probe
overhead. Allocator time is already inside the lean intervals and must
never be added again. [Replay](../scripts/report_wide_phases.py) checks
the sum to within 0.1 ns before table rounding.

## Hosts and server controls

The 2026-12-27 runs used the [pinned builds](mergetree-wide-rowbinary.md#builds-and-scope)
and Crystal 1.22.3 in release mode. Linux x86-64 used AMD EPYC 9R14,
Clang 22.1.8 and jemalloc, CPU 8 for direct runs and CPUs 8–9 for HTTP.
macOS arm64 used Apple M2 Max, Clang 23.1.8 and the system allocator with
shared scheduling. The Mac 26.12 link reused the prior release cache
with its clean replacement objects. The other references used their
ordinary Ninja build trees. All new probes used source from the pinned
Git objects. The source checkouts and ordinary binaries were left intact.

The direct builds use 26.12.4.1 and 27.1.1.1. The separate
[loopback checks](../scripts/mergetree_rowbinary_server.py) used official
26.12.3.7 and 27.1.1.2425 testing servers. They verified the same streams
and ordered output over two warmup and six retained RowBinary/Null pairs
per host and version. Those queries read both `pk` and `v`. The 24 pairs
check compatibility. The internal phase times come from direct builds.

## Reproduce

Verify the saved measurements from the repository root. Omit
`--check-source` when auditing an older snapshot after the SDK changes.

```sh
python3 -B scripts/report_wide_phases.py --check --check-source
python3 -B -m unittest discover -s scripts -p 'test_mergetree_types_phase*.py'
```

For fresh measurements, prepare the same fixtures and
[ordinary binaries](mergetree-wide-rowbinary.md#reproduce) with the current
harness. Use `build/wide/parts-65536` prepared once on Linux, including
its manifest, on both hosts. Use clean, pinned ClickHouse trees under
`$HOME/ch-26.12` and `$HOME/ch-27.1` with their LLVM submodules.
Build outside the source tree with Ninja, Release, static libraries and
no ThinLTO. The Mac needs a case-sensitive build volume. Set `CH26`
and `CH27` to absolute paths to the native official binaries.

The [builder](../scripts/wide_phase_build.py) extracts the original compile
and link commands, regenerates selected translation units from Git and links
them ahead of the archives in a new directory. It rejects missing source
anchors. The lean link omits the four allocation objects. The following
Bash commands assume the same CPU numbering as the measured machine.

```bash
set -eo pipefail
root="$PWD/build/phase-replay"
fixtures="$PWD/build/wide/parts-65536"
mkdir -p "$root/results"
python3 -B scripts/benchmark_wide_ownership.py build --build-dir "$root/plain"
python3 -B scripts/wide_phase_build.py crystal --output "$root/crystal"
host=macos-arm64
pin=()
http=()
if [ "$(uname -s)" = Linux ]; then
  host=linux-x86_64
  pin=(taskset -c 8)
  http=(taskset -c 8,9)
fi
for v in 26.12 27.1; do
  build="$PWD/build/wide/ch-$v"
  python3 -B scripts/wide_phase_build.py cpp --source "$v" \
    --clickhouse "$HOME/ch-$v" --build-dir "$build" --output "$root/$v" --jobs 3
  if [ "$v" = 26.12 ]; then
    server="$CH26"
    version=26.12.3.7
  else
    server="$CH27"
    version=27.1.1.2425
  fi
  "${http[@]}" python3 -B scripts/mergetree_rowbinary_server.py \
    --cases uint64 --warmups 2 --samples 6 --expect-host "$host" \
    --clickhouse "$server" --expect-version "$version" --fixtures "$fixtures" \
    --output "$root/results/http-$host-$v.json"
  "${pin[@]}" python3 -B scripts/benchmark_wide_phases.py \
    --source "$v" --expect-host "$host" --fixtures "$fixtures" \
    --cpp "$build/read_rows/clickhouse-read-rows" \
    --profile "$root/$v/clickhouse-read-rows" --lean "$root/$v/lean/clickhouse-read-rows" \
    --crystal "$root/plain/probe" --crystal-profile "$root/crystal/probe" \
    --output "$root/results/direct-$host-$v.json"
done
```

Collect all eight JSON files in one directory. Run
`python3 -B scripts/report_wide_phases.py --summarize-dir DIR` to print
new tables without modifying the snapshot. This accepts new binary
hashes and manifest paths while retaining the part, oracle, generator,
SDK and official server checks. The stricter `--import-dir DIR` is for
recreating the original snapshot with its original baselines, manifest
and observed byte paths. Recheck the prose whenever inputs change.

## Measured results

### Ordinary read time

Each pair is p50 / p95 in µs. The gap subtracts the two pooled reuse medians. The last column counts rounds in which C++ had the larger median.

| Host | Source | C++ fresh | C++ reuse | Crystal reuse | Gap | Rounds |
|---|---|---:|---:|---:|---:|---:|
| Linux | 26.12 | 79.78 / 95.92 | 79.44 / 95.85 | 39.31 / 45.81 | +40.13 | 16/16 |
| Linux | 27.1 | 68.95 / 82.38 | 67.28 / 80.83 | 39.53 / 45.03 | +27.75 | 16/16 |
| macOS | 26.12 | 63.50 / 72.46 | 62.75 / 71.17 | 39.08 / 63.08 | +23.67 | 16/16 |
| macOS | 27.1 | 62.77 / 70.58 | 63.06 / 78.42 | 38.04 / 61.21 | +25.02 | 16/16 |

### Sensitivity to setup

Ordinary p50 / p95 in µs. C++ prepares a reader on an already loaded part. CrystalClick opens the part from its path. Each sum is computed per scan.

| Host | Source | C++ prepare | C++ prepare + read | Crystal open | Crystal open + read |
|---|---|---:|---:|---:|---:|
| Linux | 26.12 | 15.15 / 20.61 | 94.92 / 111.34 | 121.63 / 141.17 | 161.47 / 182.12 |
| Linux | 27.1 | 15.40 / 22.33 | 82.83 / 97.49 | 121.52 / 139.89 | 161.35 / 181.82 |
| macOS | 26.12 | 2.75 / 3.67 | 65.79 / 74.38 | 146.46 / 193.33 | 190.75 / 238.88 |
| macOS | 27.1 | 3.21 / 4.79 | 66.40 / 83.75 | 143.92 / 181.88 | 186.00 / 223.12 |

### Probe effect

Read time in µs, p50 / p95. Lean keeps the ordinary allocator objects. Full adds per-request allocation timers.

| Host | Source | Lean reuse | Full reuse | Lean fresh | Full fresh | Crystal profile |
|---|---|---:|---:|---:|---:|---:|
| Linux | 26.12 | 80.54 / 98.02 | 90.45 / 107.37 | 80.89 / 96.47 | 90.94 / 107.75 | 40.07 / 49.54 |
| Linux | 27.1 | 68.95 / 83.36 | 78.30 / 92.81 | 70.20 / 84.99 | 80.11 / 95.12 | 40.27 / 47.85 |
| macOS | 26.12 | 64.92 / 76.33 | 70.38 / 79.83 | 63.73 / 73.21 | 71.25 / 79.79 | 38.98 / 61.33 |
| macOS | 27.1 | 63.50 / 79.92 | 69.29 / 83.83 | 63.62 / 74.33 | 69.83 / 81.83 | 38.85 / 62.87 |

### Decoder and checksum

Time in µs per mark, p50 / p95. Each covers eight calls. C++ uses the lean build.

| Host | Source | C++ LZ4 | Crystal LZ4 | C++ CityHash | Crystal CityHash |
|---|---|---:|---:|---:|---:|
| Linux | 26.12 | 32.67 / 47.38 | 19.51 / 20.14 | 0.87 / 0.90 | 0.93 / 0.98 |
| Linux | 27.1 | 24.96 / 25.41 | 19.50 / 20.19 | 0.87 / 0.91 | 0.93 / 0.98 |
| macOS | 26.12 | 21.12 / 22.17 | 16.46 / 19.58 | 0.67 / 0.75 | 0.67 / 0.83 |
| macOS | 27.1 | 20.54 / 21.42 | 16.17 / 19.71 | 0.67 / 0.75 | 0.66 / 0.83 |

### Byte paths

Median bytes per mark. Only the first two columns partition the decoded output. Compressed staging counts bytes passing through the staging path, including the frame header.

| Host | Source | Direct | Buffered copy | Staged compressed | pread |
|---|---|---:|---:|---:|---:|
| Linux | 26.12 | 458,752 | 65,536 | 1,289 | 10,362 |
| Linux | 27.1 | 524,288 | 0 | 1,289 | 10,362 |
| macOS | 26.12 | 458,752 | 65,536 | 1,289 | 10,362 |
| macOS | 27.1 | 524,288 | 0 | 1,289 | 10,362 |

Exclusive times in µs, p50 / p95. The copy column times buffered reads into the output.

| Host | Source | Buffered copy | Staging | pread | Crystal mapping | Crystal file operations |
|---|---|---:|---:|---:|---:|---:|
| Linux | 26.12 | 1.63 / 1.77 | 0.11 / 0.13 | 3.90 / 4.33 | 7.14 / 8.81 | 8.70 / 10.91 |
| Linux | 27.1 | 0.00 / 0.00 | 0.14 / 0.17 | 3.79 / 4.15 | 7.18 / 8.98 | 8.74 / 10.98 |
| macOS | 26.12 | 0.71 / 0.75 | 0.04 / 0.08 | 1.62 / 2.42 | 3.96 / 7.12 | 15.02 / 31.59 |
| macOS | 27.1 | 0.00 / 0.00 | 0.04 / 0.08 | 1.54 / 2.38 | 4.13 / 7.33 | 15.00 / 33.71 |

### Stream and reader

Lean C++ build, exclusive µs per mark, p50 / p95. Reader sums the remaining readRows, prefix, getStream, init and readData intervals within each scan.

| Host | Source | Estimate mark ranges | Build read buffer | Reader | Outside reader |
|---|---|---:|---:|---:|---:|
| Linux | 26.12 | 22.89 / 24.97 | 7.18 / 7.50 | 10.62 / 11.44 | 0.42 / 0.57 |
| Linux | 27.1 | 22.18 / 24.07 | 7.27 / 7.80 | 9.20 / 10.07 | 0.35 / 0.48 |
| macOS | 26.12 | 23.00 / 27.29 | 14.29 / 19.54 | 3.88 / 4.66 | 0.12 / 0.17 |
| macOS | 27.1 | 22.52 / 28.42 | 14.29 / 20.75 | 3.87 / 4.75 | 0.12 / 0.17 |

### Allocation requests

Full build, median calls / requested bytes. Release counts are calls only. Fresh and reuse differ in how the result column is obtained.

| Host | Source | Alloc reuse | Alloc fresh | Realloc reuse | new reuse | Free | delete |
|---|---|---:|---:|---:|---:|---:|---:|
| Linux | 26.12 | 7 / 76,343 | 8 / 1,124,919 | 1 / 2,048 | 112 / 10,648 | 3 | 93 |
| Linux | 27.1 | 6 / 10,680 | 7 / 1,059,256 | 1 / 2,048 | 110 / 10,256 | 3 | 91 |
| macOS | 26.12 | 10 / 76,407 | 11 / 1,124,983 | 1 / 2,048 | 113 / 13,064 | 4 | 94 |
| macOS | 27.1 | 9 / 10,744 | 10 / 1,059,320 | 1 / 2,048 | 111 / 12,336 | 4 | 92 |

Full build, exclusive µs per mark, p50 / p95. Totals add all five sites within each scan.

| Host | Source | Alloc | Free | Realloc | new | delete | Total reuse | Total fresh |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| Linux | 26.12 | 1.68 / 2.08 | 0.12 / 0.14 | 0.55 / 0.84 | 5.18 / 5.66 | 3.87 / 4.08 | 11.50 / 12.21 | 11.90 / 12.69 |
| Linux | 27.1 | 0.30 / 0.84 | 0.12 / 0.15 | 0.55 / 0.90 | 4.98 / 5.37 | 3.93 / 4.12 | 9.98 / 10.86 | 11.19 / 14.57 |
| macOS | 26.12 | 0.54 / 0.75 | 0.12 / 0.21 | 0.12 / 0.17 | 2.92 / 3.46 | 2.33 / 2.79 | 6.09 / 7.21 | 6.25 / 7.34 |
| macOS | 27.1 | 0.41 / 1.38 | 0.12 / 0.21 | 0.17 / 0.25 | 3.00 / 3.55 | 2.33 / 2.79 | 6.00 / 7.96 | 6.34 / 7.62 |

### Accounting for the mean difference

Signed µs, C++ minus CrystalClick. See the method above for the scopes. The last column is the ordinary mean gap. Rounding can move the displayed sum.

| Host | Source | Δ LZ4 | Δ hash | Copies | Estimate | Buffer | Δ I/O | Rest | Probe adjustment | Gap |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Linux | 26.12 | +14.07 | -0.08 | +1.77 | +23.44 | +7.38 | -12.81 | +7.37 | -0.64 | +40.52 |
| Linux | 27.1 | +5.46 | -0.03 | +0.14 | +22.69 | +7.49 | -12.81 | +5.76 | -0.94 | +27.76 |
| macOS | 26.12 | +4.32 | -0.01 | +0.78 | +22.79 | +15.00 | -21.17 | +2.13 | -2.55 | +21.27 |
| macOS | 27.1 | +4.03 | -0.01 | +0.07 | +23.61 | +15.30 | -21.81 | +2.30 | -0.04 | +23.45 |
