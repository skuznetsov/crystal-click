# One Wide part writer and parallel readers

This study used the literal-only writer at `36c382d`. For the current
UInt64 pair writer and a native ClickHouse write comparison, see
[Wide part packing](mergetree-wide-pack.md). Use the historical checkout
to regenerate the parts and run the source check below.

**The part layout changes which reader wins.** With a live writer and a
CrystalClick UInt64 part, CrystalClick led ClickHouse 27.1 in all 132
paired rounds across the three hosts and all reader counts. At the
largest counts it delivered 1.43× the C++ throughput on EPYC, 2.15× on
M2 Max and 1.58× on Graviton5. On a ClickHouse part containing the
same values, the lead held on Graviton5, disappeared by four readers
on M2 Max and varied between runs at eight readers on EPYC.

[Full CSV](../benchmarks/mergetree_types/wide-scale.csv) ·
[Worker records and publication times](../benchmarks/mergetree_types/wide-scale.json.gz) ·
[How to reproduce](#reproduce)

The comparison uses the **same CrystalClick writer** with each reader
implementation. This isolates readers under a common write load. Each
reader independently scans the same hot 65,536-row mark in an immutable
snapshot. The study excludes splitting one scan across workers and
does not compare writer implementations, SQL queries,
compaction, cold storage or end-to-end ClickHouse Cloud throughput.

## Throughput with the writer active

Rates are billions of **verified rows per second**, counting repeated
rows on every pass. Each pair of numbers is CrystalClick / C++. Scaling
is relative to each reader's own one-thread run with the same writer
load. The ratio is the median of the 12 paired throughput ratios, so
it can differ from dividing the two column medians. Wins count pairs
with higher CrystalClick throughput.

### UInt64 written by CrystalClick

| Host | Readers | Billion rows/s | Scaling | Ratio | SDK wins |
|:---|---:|---:|---:|---:|---:|
| EPYC | 1 | 1.04 / 0.74 | 1.00 / 1.00 | 1.41× | 12/12 |
| EPYC | 2 | 2.09 / 1.48 | 2.00 / 2.00 | 1.41× | 12/12 |
| EPYC | 4 | 4.17 / 2.94 | 3.99 / 3.98 | 1.42× | 12/12 |
| EPYC | 8 | 8.27 / 5.73 | 7.90 / 7.72 | 1.43× | 12/12 |
| M2 Max | 1 | 1.15 / 0.84 | 1.00 / 1.00 | 1.39× | 12/12 |
| M2 Max | 2 | 2.20 / 1.61 | 1.93 / 1.89 | 1.38× | 12/12 |
| M2 Max | 4 | 4.07 / 2.91 | 3.52 / 3.51 | 1.39× | 12/12 |
| M2 Max | 8 | 6.17 / 2.75 | 5.52 / 3.29 | 2.15× | 12/12 |
| Graviton5 | 1 | 1.30 / 0.85 | 1.00 / 1.00 | 1.54× | 12/12 |
| Graviton5 | 2 | 2.11 / 1.34 | 1.64 / 1.62 | 1.58× | 12/12 |
| Graviton5 | 4 | 2.28 / 1.43 | 1.76 / 1.71 | 1.58× | 12/12 |

Both readers process one 526,370-byte literal-only LZ4 frame for the
selected column. It exceeds the SDK's 128 KiB encoded cache budget.
The retained C++ reader recorded five file-descriptor reads and one
compressed block per scan on all three hosts. These are buffered file
operations and do not establish physical disk access.

### UInt64 written by ClickHouse 27.1

| Host | Readers | Billion rows/s | Scaling | Ratio | SDK wins |
|:---|---:|---:|---:|---:|---:|
| EPYC | 1 | 1.92 / 1.71 | 1.00 / 1.00 | 1.12× | 12/12 |
| EPYC | 2 | 3.83 / 3.38 | 2.00 / 1.98 | 1.13× | 12/12 |
| EPYC | 4 | 7.63 / 6.60 | 3.98 / 3.86 | 1.16× | 12/12 |
| EPYC | 8 | 13.62 / 12.92 | 7.10 / 7.54 | 1.10× | 7/12 |
| M2 Max | 1 | 2.17 / 1.84 | 1.00 / 1.00 | 1.19× | 12/12 |
| M2 Max | 2 | 3.95 / 3.52 | 1.81 / 1.91 | 1.11× | 12/12 |
| M2 Max | 4 | 6.79 / 6.83 | 3.12 / 3.72 | 0.99× | 3/12 |
| M2 Max | 8 | 9.28 / 10.90 | 4.34 / 5.96 | 0.86× | 2/12 |
| Graviton5 | 1 | 2.22 / 1.89 | 1.00 / 1.00 | 1.18× | 12/12 |
| Graviton5 | 2 | 3.54 / 2.99 | 1.60 / 1.61 | 1.19× | 11/12 |
| Graviton5 | 4 | 3.77 / 3.19 | 1.69 / 1.69 | 1.18× | 12/12 |

The ordered output is byte-identical to the previous table. Here the
selected file is 10,332 bytes in eight compressed blocks. The SDK can
retain their decoded data and still checks the source, checksums and
encoded bytes. The C++ reader processed eight blocks and recorded no
descriptor reads per measured scan. Both engines read these parts
faster in absolute terms than the larger literal-only parts. A larger
relative lead on SDK-produced parts does not imply a faster layout.

- **EPYC** scaled close to linearly through four readers. At eight, the
  paired ratio changed from 0.94× to 1.25× on repeat. The median read
  call still favored the SDK at 22.75 vs 27.64 µs. The first series
  included four SDK groups where the fastest worker finished in about
  70 ms and the last took 88–94 ms. A short typical call can coexist
  with a slow group. The winner at eight is uncertain.
- **M2 Max** was near parity at four readers. At eight, the SDK's
  median read rose to 30.50 µs vs 25.00 µs for C++. The slowest
  worker's p95 reached 81.00 vs 49.50 µs. The same crossover also
  appeared without a writer.
- **Graviton5** ran four readers and a writer on two vCPUs. Relative
  throughput stayed around 1.18×, while scaling from one to four
  reached only 1.69× for both engines. At two readers CrystalClick
  already delivered 94% of its four-reader throughput. The four-reader
  run measures oversubscription on this shared burstable instance.

### UInt32 written by ClickHouse 27.1

| Host | Readers | Billion rows/s | Scaling | Ratio | SDK wins |
|:---|---:|---:|---:|---:|---:|
| EPYC | 1 | 3.25 / 5.35 | 1.00 / 1.00 | 0.60× | 0/12 |
| EPYC | 2 | 6.43 / 10.37 | 1.98 / 1.93 | 0.62× | 0/12 |
| EPYC | 4 | 12.83 / 17.65 | 3.95 / 3.29 | 0.73× | 0/12 |
| EPYC | 8 | 21.86 / 20.85 | 6.81 / 3.87 | 1.07× | 7/12 |
| M2 Max | 1 | 3.55 / 4.50 | 1.00 / 1.00 | 0.79× | 0/12 |
| M2 Max | 2 | 6.15 / 8.51 | 1.73 / 1.90 | 0.72× | 0/12 |
| M2 Max | 4 | 8.69 / 15.99 | 2.47 / 3.55 | 0.55× | 0/12 |
| M2 Max | 8 | 10.45 / 25.17 | 2.97 / 5.67 | 0.43× | 0/12 |
| Graviton5 | 1 | 4.19 / 4.48 | 1.00 / 1.00 | 0.94× | 0/12 |
| Graviton5 | 2 | 6.67 / 6.57 | 1.58 / 1.49 | 1.01× | 6/12 |
| Graviton5 | 4 | 7.27 / 6.87 | 1.73 / 1.55 | 1.06× | 9/12 |

This narrower column checks whether the UInt64 result transfers. C++
led at one reader on every host and at every count on M2 Max. On EPYC
the SDK caught up only at eight, winning seven pairs. On Graviton5
the two-reader result split six to six. This case has four compressed
blocks per scan and zero measured C++ descriptor reads.

## Cost of concurrent publication

At the largest reader count, the next table compares the two modes
on the ClickHouse UInt64 input. The change is the percentage difference
between median verified throughput with and without a writer.
Publication rates count writer calls that finished during the interval
shared by every reader. The writer waits 6 ms after each call, so the
rates describe progress under load and do not measure writer capacity.

| Host | Readers | Idle, billion rows/s | Writing, billion rows/s | Change | Versions/s |
|:---|---:|---:|---:|---:|---:|
| EPYC | 8 | 14.85 / 13.11 | 13.62 / 12.92 | -8.3% / -1.5% | 104 / 101 |
| Graviton5 | 4 | 4.31 / 3.47 | 3.77 / 3.19 | -12.5% / -8.1% | 84 / 90 |
| M2 Max | 8 | 9.32 / 11.65 | 9.28 / 10.90 | -0.5% / -6.4% | 73 / 75 |

At two readers on Graviton5, adding the writer reduced verified
throughput by 17.1% for CrystalClick and 16.2% for C++. The rate of
publication alongside CrystalClick fell from 118 versions/s with one
reader to 98 with two and 84 with four. Extra readers compete with
the writer on that host. EPYC gave the writer a separate core.
The Mac used the system scheduler. Host-to-host comparisons therefore
combine hardware and scheduling differences.

## How the comparison was run

- The [driver](../scripts/benchmark_wide_scale.py) starts one
  [publisher](../benchmarks/mergetree_wide_scale_writer.cr) per active
  measurement. It calls `WidePartWriter.write_uint64_typed_pair` with
  keys 0 through 65,535 and a generation-specific last value. Each
  completed call publishes a new part under its own root. The SDK part
  in the timed loop is generation zero. The two ClickHouse inputs are
  prebuilt snapshots, with the same SDK publication stream running
  alongside them. Nothing overwrites a mapped file. Writer-free controls
  use the same physical inputs without a concurrent process.
- The [Crystal probe](../benchmarks/mergetree_wide_scale.cr) gives each
  native thread an isolated execution context, a private checked reader
  and its own typed output. The [C++ harness](../scripts/wide_scale_build.py)
  shares the attached part and MarkCache across native threads. Each
  owns a retained MergeTree reader and a unique preallocated column.
  The timer includes resetting the column, `readRows` from mark zero
  with `continue_reading=false` and checking the result shape. Both
  readers keep checksum verification enabled. There were zero C++
  MarkCache hits, misses or mark-file loads inside measured loops after
  warmup. See the [reader lifetime comparison](mergetree-wide-warm.md)
  for the cost of a fresh reader with warm marks.
- After 24 verified warmups per worker, a barrier releases the group.
  Each thread measures 2,048 reads and checks **all** output bytes against
  the ordered reference after each one. The wall interval runs from
  the first worker's start to the last finish, including verification,
  scheduling and stalls. Per-call timings exclude the byte comparison.
  Open, setup, warmup, teardown and later readback are outside both
  metrics. All process clocks use the host's monotonic clock.
- Each of two complete series runs six rounds per point, reversing
  sweeps, rotating inputs and alternating the first engine. Medians
  use all 12 rounds. Scaling pairs each round with its one-reader
  control in that series. Read p50 uses the median worker median.
  Tail latency uses the largest worker nearest-rank p95 per group.
  The CSV reports medians across groups, each series' throughput
  ratio, worker overlap and writer progress.
- Across 792 paired rounds, 5,328 workers completed 10,911,744 measured
  scans. All 792 groups with a writer saw a new version complete during
  the common reader interval, 7,285 completions in total. In 791 groups
  at least one whole writer call fit inside that interval. One M2 Max
  UInt32 group saw a call start earlier and complete during the overlap.
  After each group both readers opened the last version completed during
  overlap and checked its changed value against an independently derived
  reference. This checks an explicit reopen. It does not measure live
  switching by existing readers. All 72 separate negative controls
  rejected either a damaged compressed payload or an altered final
  reference byte.
- Crystal 1.22.3 release builds used the SDK at `c0b1ba6`. The native
  27.1.1.1 Release libraries use ClickHouse
  `5990dbacadd0f1d4cfbc52e5301140dd274fb90a`. The ClickHouse parts
  were generated with 27.1.1.2425. Linux x86-64 used AMD EPYC 9R14
  with readers restricted to CPUs 8–15 and writer to CPU 16. macOS
  ARM64 used Apple M2 Max with shared scheduling and other activity.
  Linux ARM64 used Graviton5 on a shared T9g.medium, both CPUs
  available to all workers and a low-priority scope with 512 MiB RAM
  and swap disabled for the benchmark. Peaks were 269 and 197 MiB
  with zero OOM events. Host-wide swap counters advanced during both
  series. Treat small differences and tail estimates on shared machines
  cautiously.

## Reproduce

Replay the [summary](../scripts/report_wide_scale.py) from the repository
root. The archive contains worker time windows, counts, latency summaries,
ordered sample digests, publication records and build identities. Raw
per-scan timing streams stay in the measurement directories. Import
recomputes every digest and summary from those streams. The packaged
replay checks the records and CSV without needing the raw streams or
rerunning the engines. Omit `--check-source` on a later SDK checkout.

```sh
python3 -B scripts/report_wide_scale.py --check --check-source
python3 -B scripts/test_mergetree_types_scale.py
```

Use the original [27.1 parts and references](mergetree-wide-reuse.md#reproduce)
and a clean [Release Ninja tree](mergetree-wide-first-use.md#reproduce)
for each target. The driver checks the pinned part and manifest hashes.
Use Bash, a fresh directory and the host names `linux-x86_64`,
`macos-arm64` or `linux-arm64`. The Linux CPU sets above must be
available. Set `CH_SRC`, `CH_BUILD`, `PARTS27` and `host` accordingly.

```bash
set -euo pipefail
out="$PWD/build/scale-new"
mkdir -p "$out/results" "$out/repeat"
export CRYSTAL_PATH="$PWD/src:$(crystal env CRYSTAL_PATH)"
crystal build --release benchmarks/mergetree_wide_scale.cr -o "$out/sdk"
crystal build --release benchmarks/mergetree_wide_scale_writer.cr -o "$out/writer"
python3 -B scripts/wide_scale_build.py --clickhouse "$CH_SRC" \
  --build-dir "$CH_BUILD" --output "$out/cpp"
for series in results repeat; do
  python3 -B scripts/benchmark_wide_scale.py --host "$host" \
    --sdk "$out/sdk" --writer "$out/writer" --cpp-dir "$out/cpp" \
    --fixtures "$PARTS27" --work "$out/work" \
    --output "$out/$series/scale-$host.json"
done
```

For the measured Graviton builds, the Linux x86-64 builder used the
[ClickHouse ARM toolchain](mergetree-wide-hot.md#reproduce) and added
`--cross-compile --target aarch64-linux-gnu` to both Crystal commands.
Link the generated objects on ARM64 with the emitted libraries. Run the
driver there under `systemd-run --user --scope --quiet -p MemoryMax=512M
-p MemorySwapMax=0 nice -n 10`. To check the setup first, add `--pilot`
to the driver. Collect each host's JSON and matching `.samples.gz`
in the corresponding series directory and run the following commands
on the reporting machine. Import replaces the tracked results.

```sh
python3 -B scripts/report_wide_scale.py --import-dir build/scale-new
python3 -B scripts/report_wide_scale.py --check --check-source --samples-dir build/scale-new
```
