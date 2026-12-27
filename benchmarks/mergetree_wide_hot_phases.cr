require "json"
require "crystal-click"

# Diagnostic only. Compile against either SDK tree. The timed production
# comparison uses the uninstrumented mergetree_wide_reuse probe.
class CrystalClick::WidePart
  def profile_checksums(data : Bytes)
    offset = 0
    until offset == data.size
      raise "checksum" unless valid_compressed_frame_checksum?(data, offset.to_i64)
      offset += CompressedBlock::CHECKSUM_SIZE + u32(data, offset + CompressedBlock::CHECKSUM_SIZE + 1).to_i
    end
  end

  class ReusableNumericReader
    def guard_only
      @source.validate!
    end

    def checksum_only
      @reader.profile_checksums(@image.bytes_for(@reader.data_path))
    end
  end
end

def elapsed(start)
  (Time.instant - start).total_nanoseconds.to_i64
end

def profile(root, type : T.class) forall T
  path = File.join(root, "wide", T.name.downcase)
  parts = Dir.glob(File.join(path, "db/store/*/*/all_1_1_0"))
  raise "expected one part" unless parts.size == 1
  part = parts.first
  oracle = File.read(File.join(path, "oracle.rowbinary")).to_slice
  dst = Slice(T).new(65536)
  raise "oracle size" unless oracle.size == dst.to_unsafe_bytes.size
  # Keep the first reads of every reader, including cache admission.
  # Time status, hashing and a comparable copy separately afterwards.
  sessions = Array.new(60) do
    scans = Array(Int64).new(64)
    start = Time.instant
    CrystalClick::WidePart.open_reusable_numeric(part, "v") do |r|
      setup = elapsed(start)
      raise "shape" unless r.mark_count == 1 && r.row_count == dst.size
      64.times do
        dst.to_unsafe_bytes[-1] = oracle[-1] ^ 1_u8
        now = Time.instant
        r.read_numeric_mark_range_into("v", 0, 1, dst)
        scans << elapsed(now)
        raise "oracle" unless dst.to_unsafe_bytes == oracle
      end
      probes = Array.new(8) do
        now = Time.instant
        r.guard_only
        guard = elapsed(now)
        now = Time.instant
        r.checksum_only
        checksum = elapsed(now)
        dst.fill(T.zero)
        now = Time.instant
        oracle.copy_to(dst.to_unsafe_bytes)
        copy = elapsed(now)
        raise "copy" unless dst.to_unsafe_bytes == oracle
        {guard: guard, checksum: checksum, copy: copy}
      end
      {setup: setup, reads: scans, probes: probes}
    end
  end
  puts({type: T.name, sessions: sessions}.to_json)
end

{% for type in [UInt8, UInt16, UInt32, UInt64, Int64, Float64] %}
  profile(File.expand_path(ARGV[0]), {{type}})
{% end %}
