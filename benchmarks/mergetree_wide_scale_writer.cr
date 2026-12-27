require "crystal-click"

# The writer runs in its own process, shared by both reader implementations.
# Every version has a new, private table root. No file in a published part
# is ever opened for writing again.
module WideScaleWriter
  extend self

  ROWS  = 65536
  TABLE = "db/store/683/68325f38-b63b-45ed-b8c9-8a7d815fe47e"

  private def now_ns
    raise "clock_gettime" unless LibC.clock_gettime(LibC::CLOCK_MONOTONIC, out ts) == 0
    ts.tv_sec.to_i64 * 1_000_000_000_i64 + ts.tv_nsec.to_i64
  end

  def run(root : String, oracle : String, mode : String)
    {% if flag?(:big_endian) %}
      {% raise "WideScaleWriter uses little-endian UInt64" %}
    {% end %}
    raise "expected seed or stream" unless {"seed", "stream"}.includes?(mode)
    keys = Slice(UInt64).new(ROWS) { |i| i.to_u64 }
    values = Slice(UInt64).new(ROWS)
    bytes = File.read(oracle).to_slice
    raise "wrong UInt64 oracle length" unless bytes.size == values.to_unsafe_bytes.size
    bytes.copy_to(values.to_unsafe_bytes)
    last = values[-1]
    stop = File.join(root, "stop")
    STDOUT.sync = true
    256.times do |version|
      # Bind the last value to the generation so a stale read cannot pass.
      values[-1] = last ^ version.to_u64
      table = File.join(root, version.to_s, TABLE)
      Dir.mkdir_p(table)
      start = now_ns
      CrystalClick::WidePartWriter.write_uint64_typed_pair(
        File.join(table, "all_1_1_0"), "pk", keys, "v", values, rows_per_mark: ROWS)
      finish = now_ns
      puts "#{version} #{start} #{finish}"
      return if mode == "seed" || File.exists?(stop)
      # Keep the disk and CPU cost bounded on a shared two-vCPU machine.
      sleep 6.milliseconds
      return if File.exists?(stop)
    end
    raise "writer exceeded the bounded publication window"
  end
end

raise "usage: writer ROOT UINT64_ORACLE seed|stream" unless ARGV.size == 3
WideScaleWriter.run(ARGV[0], ARGV[1], ARGV[2])
