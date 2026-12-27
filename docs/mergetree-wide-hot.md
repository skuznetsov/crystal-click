# Repeated Wide reads with both readers retained

**On UInt64 the updated CrystalClick reader overtook the retained
ClickHouse 27.1 reader on all three hosts.** The largest measured lead
was on Graviton5, at 14.04 versus 20.75 µs. The SDK also led on Int64
and Float64 on both ARM machines. On the EPYC, C++ kept its lead on
those two types. For 8 through 32 bits, C++ had the lower median on
every host in the primary run.

[EPYC and M2 Max CSV](../benchmarks/mergetree_types/wide-hot.csv) ·
[Raw data](../benchmarks/mergetree_types/wide-hot.json.gz) ·
[Graviton5 CSV](../benchmarks/mergetree_types/wide-graviton.csv) ·
[Both Graviton5 runs](../benchmarks/mergetree_types/wide-graviton.json.gz) ·
[Reproduce](#reproduce)

For one publisher and multiple readers, see [parallel Wide reads](mergetree-wide-scale.md).
The throughput comparison there includes checking the output of every worker.

## Warmed reads

These are paired reads of the same 65,536-row mark in a single LZ4
column after setup and 12 warmups. **Before** and **Now** are SDK
medians in µs. **C++** is the median on the same C++ reader, without
reopening it. A ratio above one favors CrystalClick. **Wins** counts
rounds with a lower SDK median than C++. The last two columns are p95
times in µs. The primary parts were generated with ClickHouse 27.1.1.2425.

### Graviton5, Linux ARM64

| Type | Before | Now | C++ | C++ / Now | Wins | Now p95 | C++ p95 |
|---|---:|---:|---:|---:|---:|---:|---:|
| UInt8 | 6.26 | 4.34 | 2.13 | 0.49× | 0/12 | 4.60 | 2.25 |
| UInt16 | 7.55 | 5.52 | 4.20 | 0.76× | 0/12 | 5.81 | 4.32 |
| UInt32 | 10.03 | 8.11 | 8.09 | 1.00× | 5/12 | 8.40 | 8.51 |
| UInt64 | 21.52 | 14.04 | 20.75 | 1.48× | 12/12 | 15.39 | 21.21 |
| Int8 | 6.22 | 4.35 | 2.14 | 0.49× | 0/12 | 4.63 | 2.25 |
| Int16 | 7.52 | 5.48 | 5.10 | 0.93× | 0/12 | 5.75 | 5.30 |
| Int32 | 9.91 | 7.95 | 7.50 | 0.94× | 0/12 | 8.26 | 7.80 |
| Int64 | 17.47 | 13.64 | 16.63 | 1.22× | 12/12 | 14.90 | 17.16 |
| Float32 | 9.84 | 7.99 | 7.55 | 0.94× | 0/12 | 8.35 | 7.81 |
| Float64 | 17.32 | 13.66 | 17.70 | 1.30× | 12/12 | 14.80 | 18.31 |

### AMD EPYC 9R14, Linux x86-64

| Type | Before | Now | C++ | C++ / Now | Wins | Now p95 | C++ p95 |
|---|---:|---:|---:|---:|---:|---:|---:|
| UInt8 | 13.98 | 10.15 | 2.30 | 0.23× | 0/12 | 10.31 | 2.59 |
| UInt16 | 15.02 | 11.46 | 4.64 | 0.40× | 0/12 | 11.81 | 4.89 |
| UInt32 | 17.47 | 14.95 | 7.86 | 0.53× | 0/12 | 15.38 | 8.21 |
| UInt64 | 32.94 | 22.58 | 27.68 | 1.23× | 12/12 | 23.64 | 28.18 |
| Int8 | 13.99 | 10.13 | 2.30 | 0.23× | 0/12 | 10.25 | 2.49 |
| Int16 | 15.12 | 11.48 | 6.23 | 0.54× | 0/12 | 11.73 | 6.55 |
| Int32 | 17.60 | 14.72 | 8.17 | 0.56× | 0/12 | 15.16 | 8.50 |
| Int64 | 27.33 | 22.28 | 20.57 | 0.92× | 0/12 | 23.35 | 21.07 |
| Float32 | 17.66 | 14.68 | 8.18 | 0.56× | 0/12 | 15.12 | 8.51 |
| Float64 | 27.34 | 22.28 | 20.67 | 0.93× | 0/12 | 23.23 | 21.28 |

### Apple M2 Max, macOS ARM64

| Type | Before | Now | C++ | C++ / Now | Wins | Now p95 | C++ p95 |
|---|---:|---:|---:|---:|---:|---:|---:|
| UInt8 | 11.12 | 9.00 | 2.50 | 0.28× | 0/12 | 20.79 | 5.54 |
| UInt16 | 12.04 | 9.92 | 4.46 | 0.45× | 0/12 | 24.58 | 8.92 |
| UInt32 | 14.46 | 12.38 | 7.96 | 0.64× | 0/12 | 17.58 | 18.00 |
| UInt64 | 26.02 | 17.42 | 22.71 | 1.30× | 11/12 | 24.38 | 27.12 |
| Int8 | 11.52 | 9.38 | 2.42 | 0.26× | 0/12 | 12.12 | 2.79 |
| Int16 | 12.42 | 10.17 | 4.58 | 0.45× | 0/12 | 12.79 | 8.79 |
| Int32 | 14.69 | 11.92 | 8.17 | 0.69× | 1/12 | 29.83 | 15.38 |
| Int64 | 22.33 | 16.12 | 17.62 | 1.09× | 12/12 | 21.71 | 33.00 |
| Float32 | 15.75 | 13.29 | 8.12 | 0.61× | 2/12 | 34.21 | 16.08 |
| Float64 | 22.75 | 16.58 | 18.33 | 1.11× | 10/12 | 31.96 | 33.38 |

## How stable was the result?

The updated SDK had a lower pooled median than the prior SDK for every
type on every host. A second set of parts from 26.12.3.7 had different
physical files and the same ordered values. With the **same 27.1 C++
reader**, the three 64-bit rankings held across both sets. The older
generator ran second. This checks another physical encoding of the same
workload and does not isolate the effect of generator version.

On the shared [T9g](https://aws.amazon.com/ec2/instance-types/t9g/)
medium instance, a second full run gave 13.95 versus 20.75 µs on UInt64,
13.92 versus 16.77 on Int64 and 13.69 versus 17.83 on Float64. All three
won all 12 rounds again on both sets of parts. Graviton5 UInt32 was
close enough to change order, with 8.11 versus 8.09 µs on the first set
and 8.09 versus 8.11 on the second. It offers no stable SDK advantage.

On Linux the process tree ran on a single logical CPU, 8 on EPYC and 1
on Graviton5. The Mac used shared scheduling and showed more variable
tails. The Graviton5 runs used a low-priority scope with 512 MiB of
memory and swap disabled for that scope. Peak usage including the driver
was 236 / 323 MiB. The host recorded 3,001 page-outs to swap in the first
run and zero in the second. Neither run hit the memory limit. Both
appear separately in the data. This short burst on one shared machine
cannot establish sustained performance in ClickHouse Cloud.

## Why the result depends on the type

The guarded SDK read still resolves the part path and checks the identity,
type, size, mtime and ctime of the admitted files. For direct children, it
can use a verified directory descriptor and `fstatat` with
`AT_SYMLINK_NOFOLLOW`. This saves repeated path traversal. A held
descriptor alone would miss redirection of a parent. The original path
check remains mandatory.

From the third consecutive visit to the same mark range the SDK can save
owned copies of both compressed and decoded frames. A hit rechecks the
live checksum and compares every encoded byte, then copies the selected
decoded bytes into caller-owned output. The [reader contract](mergetree-wide-reuse.md#what-can-be-reused)
limits this to 32 frames, 1 MiB decoded and 128 KiB encoded **per reader**.
Larger or less compressible inputs can fall back to decoding. The cache
never stores a caller buffer or a view into the mapping.

ClickHouse 27.1 recorded one initial MarkCache miss and one mark-file
load per process. Subsequent reads on that reader recorded zero hits,
misses, mark-file loads and file-descriptor reads. For the 8-bit parts
the single 64 KiB block stayed decoded. For 16, 32 and 64 bits C++
decoded 2, 4 and 8 blocks again on every scan. The SDK has little room
to recover the cost of the filesystem checks on the narrowest types.
For example, on EPYC the updated guard alone took 8.73 µs on UInt8,
while the whole retained C++ read took 2.30 µs.

An [instrumented SDK probe](../benchmarks/mergetree_wide_hot_phases.cr)
timed source validation, checksums of the mark and a comparable 512 KiB
copy separately on UInt64. These isolated medians in µs describe the
costs. Adding them does not reconstruct a production read.

| Host | Guard before | Guard now | Live checksum | Reference copy |
|---|---:|---:|---:|---:|
| EPYC | 13.49 | 9.46 | 0.88 | 10.77 |
| M2 Max | 8.88 | 6.96 | 0.75 | 8.04 |
| Graviton5 | 5.21 | 3.34 | 0.60 | 8.72 |

## Cost of the third read

Populating the cache allocates and copies data. The effect is visible
when a reader lives for only a few scans. The diagnostic probe starts
60 readers per type in one process and keeps the last 48 sessions for
the summaries. Each session saves setup and all 64 read times. It
overwrites the last destination byte before each read and checks the
full ordered output afterwards. Eight isolated probes follow the reads.
Old and new binaries ran separately in fixed order, so use this probe
to investigate costs, and the interleaved experiment above for ranking.

The table shows median time in µs for **setup plus the first N reads**
on UInt64, before / now. Each sum is computed per session. Cleanup,
output verification and the time between reads are excluded.

| Host | Read 3 alone | N = 4 | N = 8 | N = 16 | N = 64 |
|---|---:|---:|---:|---:|---:|
| EPYC | 32.63 / 51.57 | 294 / 298 | 427 / 389 | 692 / 570 | 2278 / 1666 |
| M2 Max | 25.29 / 42.65 | 309 / 384 | 412 / 455 | 618 / 592 | 1859 / 1434 |
| Graviton5 | 21.23 / 99.21 | 155 / 231 | 241 / 287 | 414 / 399 | 1450 / 1056 |

The crossover is workload-dependent. On EPYC, Float64 read 3 reached
481 µs and the median sum through 64 reads was still higher than before
(2066 versus 1932 µs). The probe does not identify what caused that
latency spike. The [diagnostic CSV](../benchmarks/mergetree_types/wide-hot-phases.csv)
and [session archive](../benchmarks/mergetree_types/wide-hot-phases.json.gz)
retain the short series and tails. The [original complete batches](mergetree-wide-reuse.md#complete-batches)
measured a different SDK version and included cleanup.

## How the comparison was run

- One worker repeatedly reads mark zero of one immutable offline Wide
  part, 65,536 rows in one direct numeric column, LZ4. The output is
  preallocated on both sides. The timed SDK call includes source guards,
  frame verification and materialization. The C++ interval includes
  resetting its unique column, scratch containers, `readRows` with
  `continue_reading=false` and shape checks. Both exclude initial open,
  preparation and the byte comparison after every scan. Both keep
  checksum verification enabled. No SQL, network, cold storage or
  concurrent reader scaling is measured.
- The [driver](../scripts/benchmark_wide_hot.py) uses the same
  [Crystal probe](../benchmarks/mergetree_wide_reuse.cr) with the SDK
  from `031072225a83931c3efdf70e7ec2f400d78438bd` and with the updated
  SDK. Both builds use Crystal 1.22.3 in release mode. On EPYC and
  M2 Max the prior SDK and C++ binaries are byte-identical to the
  [warm comparison](mergetree-wide-warm.md). For Linux ARM64 both SDKs
  were cross-compiled on Linux x86-64 and linked on the target.
- The [C++ harness](../scripts/wide_warm_build.py) uses unprofiled
  ClickHouse 27.1.1.1 Release libraries from
  `5990dbacadd0f1d4cfbc52e5301140dd274fb90a` with jemalloc. The same
  harness and upstream AArch64 Linux toolchain produced the native
  Graviton binary. The [ARM driver](../scripts/benchmark_wide_graviton.py)
  checks the ELF targets, SDK sources, harness, binary digests and
  pinned physical inputs before launching the common three-reader test.
- Each type and host runs 12 rounds, all six permutations of three
  processes twice. Each process runs 12 warmups and 48 measured reads.
  Every read must match the ordered RowBinary reference. Separate
  processes must reject damaged checksums and an altered last reference
  byte for all three readers. The three primary runs total 103,680 measured reads
  and 360 negative controls. The Graviton5 repeat adds another 34,560
  reads and 120 controls. Each pooled median and nearest-rank p95
  uses all 576 timed samples. Wins compare within-round medians. Ratios
  in the CSV summarize **SDK / C++** per round. The table above uses
  **C++ / SDK** from the pooled medians to express speedup.

## Reproduce

Validate the [two-host report](../scripts/report_wide_hot.py), the
[Graviton5 report](../scripts/report_wide_graviton.py) and the
[diagnostics](../scripts/report_wide_hot_phases.py) from the checkout
root. Omit `--check-source` to replay the recorded comparison after
changing the SDK. Replaying validates the archived observations and
recomputes summaries. It does not run the benchmark.

```sh
python3 -B scripts/report_wide_hot.py --check --check-source
python3 -B scripts/report_wide_graviton.py --check --check-source
python3 -B scripts/report_wide_hot_phases.py --check
python3 -B -m unittest discover -s scripts -p 'test_mergetree_types*.py'
```

For timing, keep the original [parts and references](mergetree-wide-reuse.md#reproduce)
and [warm builds](mergetree-wide-warm.md#reproduce). These drivers require
the archived input hashes. Regenerating parts with different metadata or
rebuilding a binary with different paths can require a new baseline.
Set `PARTS27` and `PARTS26` to the two fixture roots, `OLD` to the
prior SDK probe directory and `CPP` to the directory containing
`clickhouse-read-rows` and its build record. Use a fresh output directory
per host. Set `OLD_TREE` to a checkout of the previous SDK.

```bash
set -eo pipefail
out="$PWD/build/hot"
mkdir -p "$out/results"
host=macos-arm64
pin=()
if [ "$(uname -s)" = Linux ]; then
  host=linux-x86_64
  pin=(taskset -c 8)
fi
python3 -B scripts/benchmark_wide_reuse.py build --build-dir "$out/after"
"${pin[@]}" python3 -B scripts/benchmark_wide_hot.py run --expect-host "$host" \
  --fixtures-27 "$PARTS27" --fixtures-26 "$PARTS26" --old-probe "$OLD/probe" \
  --new-build-dir "$out/after" --cpp-dir "$CPP" --output "$out/results/hot-$host.json"
for variant in before after; do
  src="$PWD/src"
  if [ "$variant" = before ]; then src="$OLD_TREE/src"; fi
  CRYSTAL_PATH="$src:$(crystal env CRYSTAL_PATH)" crystal build --release \
    benchmarks/mergetree_wide_hot_phases.cr -o "$out/phase-$variant"
  "${pin[@]}" "$out/phase-$variant" "$PARTS27" > "$out/results/phase-$host-$variant.jsonl"
done
```

For the ARM Linux build use the same ClickHouse source and Release
configuration with `-DCMAKE_TOOLCHAIN_FILE=$CH_SRC/cmake/linux/toolchain-aarch64.cmake`
and Clang 22 on Linux x86-64. Run `scripts/wide_warm_build.py` against that
tree and copy its binary and build record to the target. For each SDK,
use the corresponding x86-64 build record as the source and compiler
reference. Verify the source digests before cross-compiling. Use
separate cache directories when building the same program against
different SDKs. The phase probe takes the same cross flags.

```bash
for variant in before after; do
  src="$PWD/src"
  ref="$out/after"
  if [ "$variant" = before ]; then src="$OLD_TREE/src"; ref="$OLD"; fi
  dir="$out/arm/$variant"
  mkdir -p "$dir"
  cp "$ref/build.json" "$dir/reference.json"
  for name in probe phase; do
    program=mergetree_wide_reuse
    if [ "$name" = phase ]; then program=mergetree_wide_hot_phases; fi
    CRYSTAL_CACHE_DIR="$out/cache-$variant" CRYSTAL_PATH="$src:$(crystal env CRYSTAL_PATH)" \
      crystal build --release --cross-compile --target aarch64-linux-gnu \
      "benchmarks/$program.cr" -o "$dir/$name"
  done
done
```

Copy both directories to `build/hot/arm` on Linux ARM64. Link against
the Ubuntu 24.04 runtime libraries and record each actual object and
executable digest. The raw ARM records store the executed builds under
`builds.old` and `builds.new`. Each generator's `old_sdk` is the pinned
x86-64 source reference.

```bash
set -eo pipefail
out="$PWD/build/hot"
mkdir -p "$out/results"
for variant in before after; do
  dir="$out/arm/$variant"
  for name in probe phase; do
    cc "$dir/$name.o" -o "$dir/$name" -rdynamic -lc -lzstd \
      -l:libpcre2-8.so.0 -lm -l:libgc.so.1 -lpthread -ldl
  done
  PYTHONPATH=scripts python3 -B - "$dir" <<'PYTHON'
import json, sys
from pathlib import Path
from benchmark_wide_graviton import CROSS_FLAGS, HOST, digest
p = Path(sys.argv[1])
build = json.loads((p / "reference.json").read_text())
build.update(flags=CROSS_FLAGS, platform=HOST, object_sha256=digest(p / "probe.o"),
             binary_sha256=digest(p / "probe"))
(p / "build.json").write_text(json.dumps(build, indent=2) + "\n")
PYTHON
  taskset -c 1 "$dir/phase" "$PARTS27" > "$out/results/phase-linux-arm64-$variant.jsonl"
done
for campaign in hot repeat; do
  systemd-run --user --scope --quiet -p MemoryMax=512M -p MemorySwapMax=0 \
    nice -n 10 taskset -c 1 python3 -B scripts/benchmark_wide_graviton.py run \
    --fixtures-27 "$PARTS27" --fixtures-26 "$PARTS26" --cpp-dir "$CPP" \
    --old-build-dir "$out/arm/before" --new-build-dir "$out/arm/after" \
    --output "$out/results/$campaign-linux-arm64.json"
done
```

Copy the results into a common directory and run the following commands
only when replacing the corresponding reports.

```sh
python3 -B scripts/report_wide_hot.py --import-dir build/hot/results
python3 -B scripts/report_wide_graviton.py --import-dir build/hot/results
python3 -B scripts/report_wide_hot_phases.py --import-dir build/hot/results
```
