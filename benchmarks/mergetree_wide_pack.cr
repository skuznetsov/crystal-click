require "json"
require "crystal-click"

# Compile this unchanged probe against the baseline and current SDK separately.
# Every call writes the same two columns to a private, previously absent path.
module WidePack
  extend self

  ROWS = 65_536

  private def monotonic_ns
    raise "clock_gettime" unless LibC.clock_gettime(LibC::CLOCK_MONOTONIC, out ts) == 0
    ts.tv_sec.to_i64 * 1_000_000_000_i64 + ts.tv_nsec.to_i64
  end

  def run(oracle : String, root : String, count : Int32)
    {% if flag?(:big_endian) %}
      {% raise "WidePack requires little-endian UInt64" %}
    {% end %}
    raise "expected 1..64 writes" unless 1 <= count <= 64
    keys = Slice(UInt64).new(ROWS) { |i| i.to_u64 }
    values = Slice(UInt64).new(ROWS)
    bytes = File.read(oracle).to_slice
    raise "wrong oracle length" unless bytes.size == values.to_unsafe_bytes.size
    bytes.copy_to(values.to_unsafe_bytes)
    writes = Array(NamedTuple(start_ns: Int64, end_ns: Int64, part: String)).new(count)
    count.times do |iteration|
      path = File.join(root, iteration.to_s)
      start = monotonic_ns
      CrystalClick::WidePartWriter.write_uint64_typed_pair(path, "pk", keys, "v", values, rows_per_mark: ROWS)
      finish = monotonic_ns
      writes << {start_ns: start, end_ns: finish, part: path}
    end
    puts({writes: writes}.to_json)
  end
end

if ARGV.size == 2 && ARGV[0] == "--verify-keys"
  keys = CrystalClick::WidePart.open_typed(ARGV[1], "pk").read_uint64("pk")
  raise "wrong key count" unless keys.size == WidePack::ROWS
  keys.each_with_index { |key, i| raise "wrong key" unless key == i.to_u64 }
else
  raise "usage: wide-pack ORACLE ROOT COUNT | --verify-keys PART" unless ARGV.size == 3
  WidePack.run(ARGV[0], ARGV[1], ARGV[2].to_i)
end
