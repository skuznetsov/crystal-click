# Reading Compact MergeTree parts on Linux x86-64

The [type matrix](mergetree-types.md) covers 120 cases per part layout,
ClickHouse revision and host.

This is the Linux repeat of the [single-reader experiment](mergetree-benchmark.md).
We built ClickHouse's C++ `dbms` library for two source revisions, each
with and without jemalloc. We linked the same
[small harness](../benchmarks/clickhouse_read_rows/read_rows.cpp) to each
build. The [26.12 factory](https://github.com/ClickHouse/ClickHouse/blob/4eee6cbf676da4861116da8b739389ae5e73c9a6/src/Storages/MergeTree/MergeTreeDataPartCompact.cpp#L82-L101)
and the [27.1 factory](https://github.com/ClickHouse/ClickHouse/blob/5990dbacadd0f1d4cfbc52e5301140dd274fb90a/src/Storages/MergeTree/MergeTreeDataPartCompact.cpp#L84-L103)
both select `MergeTreeReaderCompactSingleBuffer`. The reference measures
`IMergeTreeReader::readRows` with one worker and checksums enabled.
**27.1 is a pinned testing snapshot.** A stable 27.1 release needs its own run.

**With jemalloc enabled**, ClickHouse's median read time was **1.36–2.42×**
CrystalClick's on 26.12 and **1.41–2.47×** on 27.1 testing. Read plus
RowBinary serialization ranged from **1.43–2.26×** and **1.48–2.31×**,
respectively. CrystalClick had a lower read p95 in all 12 comparisons.
The largest read gap by ratio was on `marks64`. On 27.1 the forward
medians were 463.0 µs for ClickHouse and 188.4 µs for CrystalClick.
These observations describe one nested column on warm Compact parts.

**The allocator matters.** Both C++ configurations use ClickHouse's
statically linked musl on Linux. The **jemalloc** tables use
`ENABLE_JEMALLOC=ON`. The **musl** tables keep the original macOS
experiment's `ENABLE_JEMALLOC=OFF` setting, which selects a different
allocator on Linux. The host Python interpreter's glibc version in
`environment.json` does not describe these C++ binaries.

With jemalloc disabled, the ClickHouse / CrystalClick median read ratios
were **2.80–3.97×** for 26.12 and **3.01–4.77×** for 27.1. These larger
numbers apply only to the musl allocator build. The interleaved check
below compares the C++ builds directly.

## How to read the results

Each cell gives **p50 / p95 in µs per 8,192 rows**. **Read** materializes
`items Array(Tuple(x UInt32, y Nullable(Int32)))`. **Write** serializes the
retained results into an in-memory RowBinary sink. **Sum** pairs the two
times within each scan before calculating percentiles. **CH / CC** is the
ratio of unrounded medians. Above 1 means CrystalClick took less time.
**CC lower** counts process pairs with a lower CrystalClick median.

Each reader ran in 20 processes per layout and order, with six warmups and
20 timed scans per process. The first reader alternated with each pair. Each
cell pools 400 observations, with shared state within each process. We
regenerated the three parts in each order and verified all nine input
hashes against the [original fixtures](mergetree-benchmark.md#inputs-and-correctness).
Both readers had to reject a damaged checksum and a wrong oracle, and
match the complete ordered RowBinary on valid data. Each configuration
contributed 4,800 timed scans and 1,440 warmups. The four campaigns
together contain 19,200 timed scans. No outliers were removed.

The [timing boundaries](mergetree-benchmark.md#what-each-reader-does)
matter here. ClickHouse uses `pread` and CrystalClick maps the immutable
part once per scan. Reader setup and explicit pre-scan GC are outside the
timers. This tests warm local parts, one call per mark. It does not measure
SQL latency, network throughput, parallel queries or cold reads. We ran
26.12 then 27.1 with jemalloc off, then 27.1 and 26.12 with it on.
The comparisons use one VM and serial runs. Differences between versions
alone do not establish a regression.

The Crystal sources, compiler version and release flags stayed the same.
The Crystal binaries matched across revisions within each allocator
series. They differed between series. The jemalloc series exported
`CC=clang-22 CXX=clang++-22` during the Crystal build and its probe listed
an additional `libm.so.6` dependency. For this reason, use the interleaved
**C++ versus C++** check to assess the allocator configuration. It uses
no Crystal executable.

## ClickHouse 26.12 with jemalloc

[Download the timing CSV](../benchmarks/clickhouse_read_rows/scans-linux-x86_64-26.12-jemalloc.csv)

```sh
python3 -B scripts/benchmark_mergetree.py report benchmarks/clickhouse_read_rows/scans-linux-x86_64-26.12-jemalloc.csv
```

### 26.12 jemalloc Forward order

| Layout | Phase | ClickHouse µs | CrystalClick µs | CH / CC | CC lower |
| --- | --- | --- | --- | --- | --- |
| marks4 | Read | 176.0 / 195.3 | 129.3 / 146.3 | 1.36× | 20/20 |
| marks4 | Write | 219.5 / 237.8 | 146.1 / 172.7 | 1.50× | 20/20 |
| marks4 | Sum | 397.3 / 415.9 | 277.9 / 311.7 | 1.43× | 20/20 |
| marks64 | Read | 454.5 / 471.4 | 187.8 / 217.8 | 2.42× | 20/20 |
| marks64 | Write | 222.9 / 242.6 | 146.4 / 166.7 | 1.52× | 20/20 |
| marks64 | Sum | 683.7 / 696.7 | 340.9 / 387.7 | 2.01× | 20/20 |
| dense64 | Read | 574.7 / 589.9 | 343.3 / 363.4 | 1.67× | 20/20 |
| dense64 | Write | 809.1 / 827.1 | 262.9 / 284.8 | 3.08× | 20/20 |
| dense64 | Sum | 1385.6 / 1406.4 | 613.9 / 648.0 | 2.26× | 20/20 |

### 26.12 jemalloc Reverse order

| Layout | Phase | ClickHouse µs | CrystalClick µs | CH / CC | CC lower |
| --- | --- | --- | --- | --- | --- |
| dense64 | Read | 575.4 / 590.8 | 343.9 / 362.1 | 1.67× | 20/20 |
| dense64 | Write | 807.5 / 837.7 | 263.7 / 293.5 | 3.06× | 20/20 |
| dense64 | Sum | 1385.2 / 1414.4 | 614.0 / 652.1 | 2.26× | 20/20 |
| marks64 | Read | 455.8 / 471.6 | 188.0 / 220.1 | 2.42× | 20/20 |
| marks64 | Write | 223.5 / 262.1 | 146.9 / 171.3 | 1.52× | 20/20 |
| marks64 | Sum | 685.3 / 713.0 | 343.1 / 388.3 | 2.00× | 20/20 |
| marks4 | Read | 175.9 / 192.7 | 129.5 / 147.8 | 1.36× | 20/20 |
| marks4 | Write | 220.2 / 239.3 | 145.9 / 168.2 | 1.51× | 20/20 |
| marks4 | Sum | 400.8 / 418.4 | 279.9 / 313.7 | 1.43× | 20/20 |

## ClickHouse 27.1 with jemalloc

[Download the timing CSV](../benchmarks/clickhouse_read_rows/scans-linux-x86_64-27.1-jemalloc.csv)

```sh
python3 -B scripts/benchmark_mergetree.py report benchmarks/clickhouse_read_rows/scans-linux-x86_64-27.1-jemalloc.csv
```

### 27.1 jemalloc Forward order

| Layout | Phase | ClickHouse µs | CrystalClick µs | CH / CC | CC lower |
| --- | --- | --- | --- | --- | --- |
| marks4 | Read | 182.5 / 199.6 | 129.3 / 149.5 | 1.41× | 20/20 |
| marks4 | Write | 227.3 / 248.8 | 146.6 / 168.1 | 1.55× | 20/20 |
| marks4 | Sum | 417.1 / 432.1 | 279.6 / 312.3 | 1.49× | 20/20 |
| marks64 | Read | 463.0 / 480.9 | 188.4 / 214.9 | 2.46× | 20/20 |
| marks64 | Write | 228.2 / 246.7 | 146.8 / 174.1 | 1.55× | 20/20 |
| marks64 | Sum | 696.3 / 711.4 | 343.9 / 380.1 | 2.02× | 20/20 |
| dense64 | Read | 609.5 / 624.4 | 343.7 / 361.8 | 1.77× | 20/20 |
| dense64 | Write | 812.4 / 852.5 | 264.7 / 294.4 | 3.07× | 20/20 |
| dense64 | Sum | 1423.5 / 1461.7 | 615.6 / 651.3 | 2.31× | 20/20 |

### 27.1 jemalloc Reverse order

| Layout | Phase | ClickHouse µs | CrystalClick µs | CH / CC | CC lower |
| --- | --- | --- | --- | --- | --- |
| dense64 | Read | 609.5 / 623.7 | 344.2 / 370.6 | 1.77× | 20/20 |
| dense64 | Write | 813.5 / 841.5 | 266.1 / 295.6 | 3.06× | 20/20 |
| dense64 | Sum | 1423.3 / 1500.0 | 616.6 / 660.0 | 2.31× | 20/20 |
| marks64 | Read | 463.9 / 480.5 | 188.0 / 222.7 | 2.47× | 20/20 |
| marks64 | Write | 228.9 / 260.0 | 146.9 / 186.7 | 1.56× | 20/20 |
| marks64 | Sum | 697.2 / 725.0 | 344.4 / 400.2 | 2.02× | 20/20 |
| marks4 | Read | 182.4 / 200.3 | 129.0 / 146.1 | 1.41× | 20/20 |
| marks4 | Write | 225.2 / 245.0 | 145.8 / 172.3 | 1.54× | 20/20 |
| marks4 | Sum | 413.1 / 429.1 | 278.2 / 308.2 | 1.48× | 20/20 |

## ClickHouse 26.12 with musl

[Download the timing CSV](../benchmarks/clickhouse_read_rows/scans-linux-x86_64-26.12-musl.csv)

```sh
python3 -B scripts/benchmark_mergetree.py report benchmarks/clickhouse_read_rows/scans-linux-x86_64-26.12-musl.csv
```

### 26.12 musl Forward order

| Layout | Phase | ClickHouse µs | CrystalClick µs | CH / CC | CC lower |
| --- | --- | --- | --- | --- | --- |
| marks4 | Read | 362.8 / 382.0 | 129.7 / 152.2 | 2.80× | 20/20 |
| marks4 | Write | 221.0 / 240.9 | 146.1 / 171.3 | 1.51× | 20/20 |
| marks4 | Sum | 589.7 / 607.1 | 279.2 / 316.1 | 2.11× | 20/20 |
| marks64 | Read | 737.8 / 751.7 | 187.2 / 217.2 | 3.94× | 20/20 |
| marks64 | Write | 224.5 / 246.0 | 146.9 / 177.4 | 1.53× | 20/20 |
| marks64 | Sum | 966.7 / 987.7 | 338.8 / 385.8 | 2.85× | 20/20 |
| dense64 | Read | 1362.4 / 1381.6 | 343.7 / 371.2 | 3.96× | 20/20 |
| dense64 | Write | 813.8 / 901.1 | 264.0 / 281.1 | 3.08× | 20/20 |
| dense64 | Sum | 2179.8 / 2264.8 | 614.3 / 644.9 | 3.55× | 20/20 |

### 26.12 musl Reverse order

| Layout | Phase | ClickHouse µs | CrystalClick µs | CH / CC | CC lower |
| --- | --- | --- | --- | --- | --- |
| dense64 | Read | 1362.8 / 1378.5 | 343.5 / 361.0 | 3.97× | 20/20 |
| dense64 | Write | 813.7 / 911.6 | 264.6 / 281.2 | 3.08× | 20/20 |
| dense64 | Sum | 2177.7 / 2275.0 | 613.1 / 636.1 | 3.55× | 20/20 |
| marks64 | Read | 741.7 / 752.2 | 187.9 / 223.4 | 3.95× | 20/20 |
| marks64 | Write | 223.5 / 251.7 | 146.4 / 182.2 | 1.53× | 20/20 |
| marks64 | Sum | 967.4 / 992.5 | 338.4 / 392.8 | 2.86× | 20/20 |
| marks4 | Read | 364.6 / 384.4 | 130.1 / 152.3 | 2.80× | 20/20 |
| marks4 | Write | 222.4 / 250.6 | 146.3 / 171.9 | 1.52× | 20/20 |
| marks4 | Sum | 591.5 / 618.3 | 283.2 / 313.0 | 2.09× | 20/20 |

## ClickHouse 27.1 with musl

[Download the timing CSV](../benchmarks/clickhouse_read_rows/scans-linux-x86_64-27.1-musl.csv)

```sh
python3 -B scripts/benchmark_mergetree.py report benchmarks/clickhouse_read_rows/scans-linux-x86_64-27.1-musl.csv
```

### 27.1 musl Forward order

| Layout | Phase | ClickHouse µs | CrystalClick µs | CH / CC | CC lower |
| --- | --- | --- | --- | --- | --- |
| marks4 | Read | 389.8 / 408.6 | 129.6 / 145.5 | 3.01× | 20/20 |
| marks4 | Write | 226.4 / 244.5 | 146.0 / 165.4 | 1.55× | 20/20 |
| marks4 | Sum | 622.1 / 638.7 | 278.0 / 301.8 | 2.24× | 20/20 |
| marks64 | Read | 892.6 / 914.2 | 187.0 / 216.5 | 4.77× | 20/20 |
| marks64 | Write | 228.7 / 245.8 | 146.8 / 175.2 | 1.56× | 20/20 |
| marks64 | Sum | 1123.8 / 1150.1 | 342.9 / 392.3 | 3.28× | 20/20 |
| dense64 | Read | 1413.5 / 1436.2 | 343.5 / 360.9 | 4.11× | 20/20 |
| dense64 | Write | 812.1 / 843.7 | 264.2 / 282.9 | 3.07× | 20/20 |
| dense64 | Sum | 2226.9 / 2271.9 | 613.9 / 644.1 | 3.63× | 20/20 |

### 27.1 musl Reverse order

| Layout | Phase | ClickHouse µs | CrystalClick µs | CH / CC | CC lower |
| --- | --- | --- | --- | --- | --- |
| dense64 | Read | 1411.2 / 1430.9 | 342.0 / 357.6 | 4.13× | 20/20 |
| dense64 | Write | 811.0 / 825.0 | 264.2 / 290.1 | 3.07× | 20/20 |
| dense64 | Sum | 2223.3 / 2245.6 | 612.4 / 637.5 | 3.63× | 20/20 |
| marks64 | Read | 878.0 / 893.7 | 185.5 / 219.9 | 4.73× | 20/20 |
| marks64 | Write | 227.5 / 244.5 | 146.2 / 164.9 | 1.56× | 20/20 |
| marks64 | Sum | 1107.6 / 1125.4 | 337.5 / 383.3 | 3.28× | 20/20 |
| marks4 | Read | 390.6 / 407.5 | 129.3 / 148.5 | 3.02× | 20/20 |
| marks4 | Write | 225.8 / 243.5 | 146.1 / 167.3 | 1.55× | 20/20 |
| marks4 | Sum | 621.7 / 635.9 | 281.5 / 309.1 | 2.21× | 20/20 |

## Interleaved allocator check

To check whether run order explains the allocator gap, we ran the two
plain C++ binaries back to back on the same files. For each source and
layout we alternated the starting binary across four process pairs.
The table gives the median read time over 80 timed scans per build and
the median number of minor page faults per process. Fault counts come
from Linux `getrusage(RUSAGE_CHILDREN)` and include startup, six warmups,
20 measured scans, serialization and shutdown. They cover a broader
interval than the read timer. These 960 scans are separate from the
main tables.

| ClickHouse | Layout | musl µs | jemalloc µs | musl minor faults | jemalloc minor faults |
| --- | --- | --- | --- | --- | --- |
| 26.12 | marks4 | 357.7 | 175.3 | 7155.5 | 5226.0 |
| 26.12 | marks64 | 738.0 | 455.7 | 7838.5 | 5445.0 |
| 26.12 | dense64 | 1365.3 | 577.1 | 17643.5 | 9001.0 |
| 27.1 | marks4 | 387.4 | 182.6 | 7455.5 | 5218.0 |
| 27.1 | marks64 | 894.4 | 460.9 | 8455.0 | 5471.5 |
| 27.1 | dense64 | 1433.6 | 609.5 | 17971.0 | 9022.0 |

Major faults across all 48 processes totaled 0.

The jemalloc builds had lower median read times and fewer minor faults
in all six comparisons. For example, on 27.1 `marks64` the median read
fell from 894.4 to 460.9 µs. The change persisted when we alternated
the two executables. Process-wide fault counts do not identify which
allocations were on the read path or how much of the gap they explain.

Recompute this table from the [48 process records](../benchmarks/clickhouse_read_rows/allocator-pairs-linux-x86_64.jsonl)
with the [comparison script](../scripts/compare_mergetree_allocators.py).

```sh
python3 -B scripts/compare_mergetree_allocators.py report benchmarks/clickhouse_read_rows/allocator-pairs-linux-x86_64.jsonl
```

To repeat this check after both campaigns, keep each build root with
its original binaries and generated parts. Set `musl_work` and
`jemalloc_work` to the corresponding values of `work` from the
instructions below. Supply a fresh output path.

```sh
taskset -c "$cpu" python3 -B scripts/compare_mergetree_allocators.py run \
  --musl "$musl_work" --jemalloc "$jemalloc_work" --output "$work/pairs.jsonl"
```

## Separate copy diagnostics

In the instrumented runs both readers decoded 249,820 bytes per scan
on `marks4` and `marks64`, and 802,789 on `dense64`. Both verified and
decompressed one frame per mark. CrystalClick decoded directly into
retained storage. Its decoded-slice copy counter stayed at zero.
ClickHouse copied 184,284 bytes of numeric values and null flags from
its read buffer on each short-array scan and 737,253 on each dense scan.
This counter excludes 65,536 bytes of array offsets.

The table shows the median time in the ClickHouse payload copy scopes,
in µs per scan, over 80 instrumented scans per layout and build.

| ClickHouse | Allocator | marks4 | marks64 | dense64 |
| --- | --- | --- | --- | --- |
| 26.12 | jemalloc | 5.2 | 6.6 | 19.2 |
| 27.1 | jemalloc | 5.1 | 6.8 | 19.7 |
| 26.12 | musl | 59.6 | 8.0 | 260.0 |
| 27.1 | musl | 65.3 | 8.0 | 262.2 |

With jemalloc, the 27.1 `marks64` payload copy scope took 6.8 µs,
while the plain forward read medians differed by about 275 µs. The
counters give little support to explaining that gap by copying alone.
A useful next test would keep the short arrays fixed and vary how many
marks one `readRows` call spans, retaining the same checksum and output
checks. The current counters cannot predict the saving from that change.

Instrumentation changes the cost of each operation, especially with many
small copies. Subtracting these times from the plain measurements would
mix two experiments.

## Reproduce on Linux

Use a case-sensitive filesystem and a clean checkout. The measured host
was one EC2 `c7a.16xlarge` in us-east-1 with AMD EPYC 9R14, 64 vCPUs,
one thread per core, 128 GiB, ext4 on gp3 and Ubuntu 24.04.5 LTS
(kernel `7.0.0-1021-aws`). All four campaigns ran on CPU 8 after the
builds finished. The host provided no guarantee of a fixed frequency
or an isolated physical CPU. The machine size was for compilation.

The toolchain was Crystal 1.22.3 (bundled Linux x86-64, LLVM 22.1.3,
Boehm), Clang and LLD 22.1.8, CMake 3.28.3, Ninja 1.11.1 and Python
3.12.3. Use the [Crystal release](https://github.com/crystal-lang/crystal/releases/tag/1.22.3)
and [LLVM packages](https://apt.llvm.org/) for your distribution. Install
Git, Bash, build-essential, Perl with `shasum`, NASM, Yasm, gawk, pkg-config,
`libzstd-dev` and `libssl-dev`. Put `crystal`, `clang-22`, `clang++-22`,
`ld.lld-22` and the LLVM tools on PATH.

### Build the uninstrumented readers

Run the following in Bash from the CrystalClick root. Use a fresh
directory with no spaces. Adjust the job count for the available RAM.
Both source identifiers are Git commits. The tree version printed by the
harness differs from the package build number. The build helper checks
the clean checkout and embeds its Git HEAD. The driver checks that
identifier and the tree version on every successful scan. Select
`allocator=jemalloc` or `allocator=musl` and use a new `work` directory
for each. The helper checks `USE_JEMALLOC` in the generated header.

```sh
set -euo pipefail
export CC=clang-22 CXX=clang++-22
work=$(mktemp -d)
jobs=54
allocator=jemalloc
case "$allocator" in
  jemalloc) flags=(--jemalloc); versions=(27.1 26.12) ;;
  musl) flags=(); versions=(26.12 27.1) ;;
  *) exit 2 ;;
esac
for v in "${versions[@]}"; do
  case "$v" in
    26.12) pin=4eee6cbf676da4861116da8b739389ae5e73c9a6 ;;
    27.1)  pin=5990dbacadd0f1d4cfbc52e5301140dd274fb90a ;;
  esac
  src="$work/ch-$v"
  git init -q "$src"
  git -C "$src" remote add origin https://github.com/ClickHouse/ClickHouse.git
  git -C "$src" fetch --depth 1 --no-tags origin "$pin"
  git -C "$src" checkout --detach FETCH_HEAD
  (
    cd "$src"
    git submodule init
    git config -f .gitmodules --get-regexp '^submodule\..*\.path$' |
      awk '{print $2}' |
      grep -Ev '^contrib/(aws|azure|google-cloud-cpp|rust_vendor|icu|arrow-testing|wasmtime)' |
      xargs -n 1 -P 10 git submodule update --depth 1 --
  )
  python3 -B scripts/build_mergetree_reference.py "$src" "$work/build-$v" \
    --clickhouse-source "$v" --jobs "$jobs" "${flags[@]}"
  cp "$work/build-$v/read_rows/clickhouse-read-rows" "$work/plain-$v"
done
```

This selects the dependencies for these specific builds with optional
libraries disabled. Keep `contrib/llvm-project` even with the embedded
compiler disabled. Linux needs the pinned C++ runtime sources. To save
space on the measured host we checked out only `libc`, `libcxx`,
`libcxxabi`, `libunwind`, `compiler-rt`, `third-party`, `llvm/include`,
`llvm/cmake` and `cmake` at the same LLVM submodule commit. The commands
above fetch the full LLVM submodule for simplicity. See the
[build options](mergetree-benchmark.md#build-the-server-reader) for the
Release configuration. ThinLTO stayed disabled. The generated compile
rules for the Compact reader included `-march=x86-64-v3 -O3 -DNDEBUG`
and ClickHouse's `-fsanitize=return -fsanitize-trap=return` flags.

For the recorded jemalloc runs we restored the clean source trees by
reversing the diagnostic patches. We reconfigured the existing build
directories with `-DCLICKHOUSE_READ_ROWS_PROFILE=OFF -DENABLE_JEMALLOC=ON`
and rebuilt the target. The commands above use fresh build directories.
We separately checked the generated configuration for all four cases.
The recorded musl CMake cache was saved after applying the profiling
patch. The plain readers were copied before that change. The driver
rejects profile counters in any plain scan.

### Generate parts and measure

Set `clickhouse` to the unpacked official
[26.12.3.7 Linux amd64 executable](https://packages.clickhouse.com/tgz/stable/clickhouse-common-static-26.12.3.7-amd64.tgz).
This executable creates the fixtures and oracles in all four campaigns.
The C++ builds above supply the timed readers. Choose an available CPU
and keep it fixed. Run this setup for either measurement variant.

```sh
clickhouse=/absolute/path/to/clickhouse
cpu=8
# Set the environment for the Crystal builds in both measurement variants.
if [[ "$allocator" == musl ]]; then unset CC CXX; fi
```

Run only one measurement variant in each work directory. For timings
alone use the loop below. To collect timings and diagnostic counters,
skip this loop and follow the next section.

```sh
for v in "${versions[@]}"; do
  taskset -c "$cpu" python3 -B scripts/benchmark_mergetree.py run \
    --clickhouse-source "$v" --clickhouse "$clickhouse" \
    --cpp "$work/plain-$v" --work "$work/linux-$v"
done
```

### Measure with a separate diagnostic pass

The published runs also used `--profile-cpp`. To include that pass, first
preserve the plain readers as above. Apply the matching patches **only
to the disposable ClickHouse checkouts** and finish both builds before
running the measurements. The script checks the revision, the affected
files and patch applicability. The 27.1 patch accounts for changes to
the LZ4 call and Nullable deserialization.

```sh
for v in "${versions[@]}"; do
  python3 -B benchmarks/clickhouse_read_rows/apply_profile_patch.py \
    --nested --clickhouse-source "$v" "$work/ch-$v"
  (
    unset CFLAGS CPPFLAGS CXXFLAGS LDFLAGS
    export CC=clang-22 CXX=clang++-22
    cmake -S "$work/ch-$v" -B "$work/build-$v" -DCLICKHOUSE_READ_ROWS_PROFILE=ON
    cmake --build "$work/build-$v" --target clickhouse-read-rows --parallel 32
  )
done
for v in "${versions[@]}"; do
  taskset -c "$cpu" python3 -B scripts/benchmark_mergetree.py run \
    --clickhouse-source "$v" --clickhouse "$clickhouse" \
    --cpp "$work/plain-$v" --work "$work/linux-$v" \
    --profile-cpp "$work/build-$v/read_rows/clickhouse-read-rows"
done
```

The driver runs both layout orders with the plain binaries. It then
builds a separate Crystal probe with `-Dnested_columnar_profile` and
writes four balanced rounds with all four binaries to `profile.json`.
Only the two plain timing runs contribute to `scans.csv`. The driver skips the
macOS-only allocation replay.

### Make a standalone source archive

From a Git checkout, use a committed revision that contains these files.
The probe loads `src/crystal-click.cr` and `src/crystal-click/internal/`.
The archive omits the optional client loaders and the legacy forwarding file.
This command packages the source and timing CSVs from the commit. Keep
the raw JSON reports from your own runs separately.

```sh
git archive --format=zip --prefix=CrystalClick-MergeTree/ HEAD -- \
  LICENSE shard.yml src/crystal-click.cr src/crystal-click/internal \
  benchmarks/compact_columnar_mark_probe.cr benchmarks/clickhouse_read_rows \
  docs/mergetree-benchmark.md docs/mergetree-benchmark-linux.md \
  scripts/{benchmark_mergetree,build_mergetree_reference,compact_nested_read_rows,compare_mergetree_allocators}.py \
  scripts/test_{benchmark_mergetree,compact_nested_read_rows,mergetree_profile_patch}.py \
  scripts/generate_compact_nested_readrows_fixtures.sh > "$work/benchmark.zip"
```

## Run identity

All four campaigns ran on 2026-12-27 UTC. The Crystal reader and probe match
CrystalClick commit `2f2ff3d`. The C++ harness adds a conditional include
for `StorageID.h`. The following identifiers are common to all four runs.

* C++ harness source SHA-256 `b464df2e2f7095828f5def4c278d0aea3d3760d8e997dbffecfed7f0021bcfca`
* Allocator comparison JSONL SHA-256 `d8114b68ebcb72236af145d22816f7a1871fbd57eaace6892819baff672a5fb5`
* Generator SHA-256 `a9ca100231a4d96dd7112db60a02a3b90668d34def9bc5720a27b937845aae5c`

### 26.12 jemalloc identifiers

* ClickHouse source `4eee6cbf676da4861116da8b739389ae5e73c9a6`
* Tree version `26.12.4.1`
* Crystal reader SHA-256 `8b7eb59c12a4258909cb57a93016e52b2abe70cc97dd3f6dc85a64585ace2f7f`
* Profiled Crystal SHA-256 `037e58b2aec8968e134fa589127ad8ac487e51d813807e6e7aac0117cd0cc4dd`
* ClickHouse reader SHA-256 `c27e6962fe661ae49fd0f268e6e6058fabdf4fbf3ac0a2c8043f9e8b056d2a0f`
* Profiled ClickHouse SHA-256 `ad2ca3d753e57ebc071ce892f1bdca61ab2d0c413bb6c1d1189c82a45b5dd7e4`
* Timings CSV SHA-256 `9bc0b5db32086aedce8c93233bee4b9a3747ba779ba543606b0e10bcd6ca3504`

### 27.1 jemalloc identifiers

* ClickHouse source `5990dbacadd0f1d4cfbc52e5301140dd274fb90a`
* Tree version `27.1.1.1`
* Crystal reader SHA-256 `8b7eb59c12a4258909cb57a93016e52b2abe70cc97dd3f6dc85a64585ace2f7f`
* Profiled Crystal SHA-256 `037e58b2aec8968e134fa589127ad8ac487e51d813807e6e7aac0117cd0cc4dd`
* ClickHouse reader SHA-256 `7b05199e9367ec3cdaf29b08a619b49f9fcaf24d7d90ec6b3a6ea1f9ce59cbb9`
* Profiled ClickHouse SHA-256 `38aad4f4046acd7dbdbb1bf1788745bf4d2ebec23ed3f7b2dd69f43ee7214e4a`
* Timings CSV SHA-256 `f6c90d1ed1dd6ad1d8e2d4748a2390b1942d94022bbf5d68f2a3ca6a4a139b39`

### 26.12 musl identifiers

* ClickHouse source `4eee6cbf676da4861116da8b739389ae5e73c9a6`
* Tree version `26.12.4.1`
* Crystal reader SHA-256 `a83ce674223124d54360a7672eac6b01699a67aaefca75af88911edb50a503b3`
* Profiled Crystal SHA-256 `bbee74460582163ff32c3b63439a0a69bb7576ecaff6b4fb74fcd65fbc29f944`
* ClickHouse reader SHA-256 `d23bca7251b942c18164023c5038ce6b21e150ab3c44341bc4e7f75b506e09f8`
* Profiled ClickHouse SHA-256 `cf9023cd67a968f60c2a831951c62a0b0322f1f20e5dc90430ef497a5b3d10fb`
* Timings CSV SHA-256 `da0c2283f9b84d0263c860ff8130fcb6395b9294141ef88d2350a1801b2ac4fa`

### 27.1 musl identifiers

* ClickHouse source `5990dbacadd0f1d4cfbc52e5301140dd274fb90a`
* Tree version `27.1.1.1`
* Crystal reader SHA-256 `a83ce674223124d54360a7672eac6b01699a67aaefca75af88911edb50a503b3`
* Profiled Crystal SHA-256 `bbee74460582163ff32c3b63439a0a69bb7576ecaff6b4fb74fcd65fbc29f944`
* ClickHouse reader SHA-256 `fc1fd88bce15ea4bf0f00ec929f655a48e9dcc3dac50c20dcf1d4c1789e2aeed`
* Profiled ClickHouse SHA-256 `35169fbdb89c72572ff73a0848ee259d49a2148c8cdf53976978440ad2d2a8e2`
* Timings CSV SHA-256 `2e5617d83ede9405876c17af9ff96f14beb6dca86b1941334d99d32ade3ba382`

Changing the source commit, toolchain, host, inputs or timer boundaries
calls for a new measurement. The hashes identify the measured executables.
Fresh builds can produce different binary hashes.
