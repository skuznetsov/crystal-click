#!/usr/bin/env bash
set -euo pipefail

# Usage: bash scripts/generate_compact_nested_readrows_fixtures.sh CLICKHOUSE NEW_DIRECTORY
# The directory must not exist. Each layout has an independent local store.
if [[ $# != 2 ]]; then
  echo "usage: $0 CLICKHOUSE NEW_DIRECTORY" >&2
  exit 2
fi
clickhouse=$1
run=$2
if [[ -e "$run" ]]; then
  echo "refusing to overwrite $run" >&2
  exit 2
fi
version=$("$clickhouse" local --query 'SELECT version()')
[[ "$version" == "26.12.3.7" || "$version" == "26.12.4.8" || "$version" == "26.12.4.10" || "$version" == "26.12.4.11" || "$version" == "26.12.4.12" ]] || { echo "unexpected ClickHouse version: $version" >&2; exit 1; }
mkdir -p "$run"
for layout in marks4 marks64 dense64; do
  case "$layout" in
    marks4) granularity=2048; length='number % 6'; min_block=0; max_block=4096 ;;
    marks64) granularity=128; length='number % 6'; min_block=0; max_block=4096 ;;
    dense64) granularity=128; length='number % 5 + 8'; min_block=1048576; max_block=1048576 ;;
  esac
  dir="$run/$layout"
  mkdir -p "$dir"
  store="$dir/store"
  "$clickhouse" local --path "$store" --multiquery --query "
    CREATE TABLE native_items (pk UInt64, items Array(Tuple(x UInt32, y Nullable(Int32))))
    ENGINE = MergeTree ORDER BY pk
    SETTINGS index_granularity = $granularity, index_granularity_bytes = 10485760,
      enable_mixed_granularity_parts = 1, min_rows_for_wide_part = 1000000,
      min_bytes_for_wide_part = 104857600, min_level_for_wide_part = 0,
      compress_marks = 0, compress_primary_key = 0, write_final_mark = 1,
      write_marks_for_substreams_in_compact_parts = 1, min_compress_block_size = $min_block,
      max_compress_block_size = $max_block, ratio_of_defaults_for_sparse_serialization = 1.0,
      default_compression_codec = 'LZ4', serialization_info_version = 'with_types',
      propagate_types_serialization_versions_to_nested_types = true,
      nullable_serialization_version = 'basic';
    INSERT INTO native_items
    SELECT number, CAST(arrayMap(i -> (
      toUInt32(number + i),
      if((number + i) % 5 = 0, CAST(NULL AS Nullable(Int32)),
         toNullable(toInt32(i) - toInt32(number)))
    ), range(toUInt32($length))) AS Array(Tuple(x UInt32, y Nullable(Int32))))
    FROM numbers(8192) SETTINGS max_threads = 1, max_insert_threads = 1;
  "
  "$clickhouse" local --path "$store" --query 'CHECK TABLE native_items' > "$dir/check.tsv"
  [[ $(cut -f2 "$dir/check.tsv") == 1 ]] || { echo "CHECK TABLE failed" >&2; exit 1; }
  "$clickhouse" local --path "$store" --query 'SELECT items FROM native_items ORDER BY pk FORMAT RowBinary' > "$dir/oracle.rowbinary"
  "$clickhouse" local --path "$store" --query "SELECT path FROM system.parts WHERE database = 'default' AND table = 'native_items' AND active FORMAT TabSeparatedRaw" > "$dir/part.path"
  part=$(cat "$dir/part.path")
  [[ -f "$part/data.bin" && -f "$part/data.mrk4" ]] || { echo "missing Compact MRK4 part: $part" >&2; exit 1; }
  shasum -a 256 "$part/data.bin" "$part/data.mrk4" "$dir/oracle.rowbinary" > "$dir/sha256.txt"
  case "$layout" in
    marks4) expected_bin=7496fb04194f339f7ee12820ec43c29924aaed40d1572eb0e7d862740acb53f3
      expected_mark=7eb8a4a2888715b2d5a524f1d1f773f73f97a64f6eeddfd32bbe55600381414a
      expected_oracle=96f428fe80fe2e843924fc8c4733b45d4d61d4d889a0c27b1a9095d96e0b3ca5 ;;
    marks64) expected_bin=644a8b77ff2dd2a447cb433e6a767ac3cb9f1a2862301a529781520fc486699d
      expected_mark=9672b77d1ddda021f65deb4a5898d7437bcd25d4cad13879ed0553fa602cf936
      expected_oracle=96f428fe80fe2e843924fc8c4733b45d4d61d4d889a0c27b1a9095d96e0b3ca5 ;;
    dense64) expected_bin=094426135c889ceb62c39c00528f70d1c505bb8777a142bf5b12787443747f6d
      expected_mark=3192279516ebc453160ef0577b8c709d8011a2d5adc2fd7b58dabd1f7a3eeec5
      expected_oracle=bb66666167d0ac6f9c424b6eed199f086dbe4485cf1404a3da6ddf9559a1b4b1 ;;
  esac
  actual=$(cut -d ' ' -f 1 "$dir/sha256.txt" | tr '\n' ' ')
  [[ "$actual" == "$expected_bin $expected_mark $expected_oracle " ]] || { echo "$layout hash mismatch" >&2; exit 1; }
  echo "$layout $part"
done
