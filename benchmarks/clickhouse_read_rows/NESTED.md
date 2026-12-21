# Comparing nested Compact scans with ClickHouse 26.12

This case reads only `items Array(Tuple(x UInt32, y Nullable(Int32)))`
from 8,192 rows in physical key order. The three native MRK4 parts have
4 × 2,048 rows, 64 × 128 rows, and 64 × 128 rows with longer arrays
and larger compression blocks. The first two produce identical RowBinary.
The dense case changes both the element count and the frame layout.

## Reproduce

Use the official ClickHouse 26.12.4.8 executable for fixture generation.
For the C++ side use a disposable source checkout with its dependencies
at the exact `VERSION_GITHASH` from that release. Release packaging can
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
