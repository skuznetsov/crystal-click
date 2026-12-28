require "crystal-click"
require "json"

# A bounded, replayable binary fixture. The first eight bytes identify
# each row. The remaining bytes come from a deterministic 32 MiB pool.
# No object has the size of a part. All byte totals refer to actual files.
module LargeMerge
  extend self

  PARTS =    4
  WIDTH = 8192
  MARK  =  256
  POOL  = 4096

  def now
    raise "clock_gettime failed" unless LibC.clock_gettime(LibC::CLOCK_MONOTONIC, out t) == 0
    t.tv_sec.to_i64 * 1_000_000_000_i64 + t.tv_nsec.to_i64
  end

  def bin_size(paths)
    paths.sum(0_i64) do |path|
      Dir.children(path).select(&.ends_with?(".bin")).sum(0_i64) { |name| File.size(File.join(path, name)) }
    end
  end

  def payload(pool, key : UInt64)
    slot = ((key &* 2654435761_u64) % POOL).to_i
    bytes = pool[slot * WIDTH, WIDTH]
    IO::ByteFormat::LittleEndian.encode(key, bytes)
    bytes
  end

  def run(root, phase, n, minimum_bytes)
    raise "bad part size" unless 1 <= n <= 100_000_000
    pool = Bytes.new(WIDTH * POOL)
    Random.new(0x4352595354414c_u64).random_bytes(pool)
    start = now
    case phase
    when "prepare"
      table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
      PARTS.times do |part|
        part_name = table.insert_stream(rows_per_mark: MARK) do |sink|
          n.times do |i|
            key = i.to_u64 * PARTS + part
            sink.append(key, payload(pool, key))
          end
        end
        puts({phase: "part", part: part_name, elapsed_ns: now - start, bin_bytes: bin_size(table.part_paths)}.to_json)
        STDOUT.flush
      end
      total = bin_size(table.part_paths)
      raise "insufficient physical input size" if total < minimum_bytes
      puts({phase: phase, elapsed_ns: now - start, input_bin_bytes: total, rows: n.to_i64 * PARTS}.to_json)
    when "merge"
      table = CrystalClick::EmbeddedMergeTreeTable.open(root)
      inputs = table.part_paths
      raise "wrong part count" unless inputs.size == PARTS
      input = bin_size(inputs)
      raise "insufficient physical input size" if input < minimum_bytes
      names = inputs.map { |path| File.basename(path) }
      start = now
      result = table.merge_parts(names, rows_per_mark: MARK)
      elapsed = now - start
      outputs = table.part_paths
      raise "unexpected active outputs" unless result == "all_1_4_1" && outputs.size == 1
      puts({phase: phase, elapsed_ns: elapsed, input_bin_bytes: input,
            output_bin_bytes: bin_size(outputs), rows: n.to_i64 * PARTS}.to_json)
    when "verify"
      table = CrystalClick::EmbeddedMergeTreeTable.open(root)
      raise "wrong output count" unless table.part_paths.size == 1
      count = 0_u64
      table.scan_typed(["pk", "v"], batch_rows: 128) do |batch|
        raise "wrong global row offset" unless batch.source_row_offset == count
        values = batch.strings_for("v")
        batch.values_for("pk", UInt64).each_with_index do |key, i|
          unless key == count && values[i].to_slice == payload(pool, key)
            raise "wrong row #{count}"
          end
          count += 1
        end
      end
      raise "wrong verified row count" unless count == n.to_u64 * PARTS
      puts({phase: phase, elapsed_ns: now - start, verified: count, output_bin_bytes: bin_size(table.part_paths)}.to_json)
    else
      raise "expected prepare, merge or verify"
    end
  end
end

raise "expected root phase rows-per-part minimum-compressed-bytes" unless ARGV.size == 4
LargeMerge.run(ARGV[0], ARGV[1], ARGV[2].to_i, ARGV[3].to_i64)
