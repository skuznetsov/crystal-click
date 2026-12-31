require "crystal-click"
require "weak_ref"
require "file_utils"

# A conservative collector may retain individual objects. Detect a
# large retained sample, with a strong reference as the positive control.
# Run each mode in its own process, outside the insert benchmark.
# Even "idle" can trip this alarm. Compare repeated runs before
# attributing an observation to a particular writer or worker.
class CrystalClick::PartWriterInfrastructure::StreamEncoding
  class_property caller = Fiber.current.object_id
  class_property other = 0

  def self.encode_lz4_record_frame(raw : Bytes, workspace : LZ4Workspace) : Bytes
    self.other += 1 if Fiber.current.object_id != caller
    previous_def
  end
end

module CrystalClick::WidePartWriter
  class_property control : Array(String)?

  # A parked encoder must not pin an entire merge mark. Keep a strong
  # control outside this stack frame and observe the String behind the slice.
  @[NoInline]
  def self.retention_frame(mode)
    values = Array(String).new(16) { |i| (97 + i).chr.to_s * ((2 + i % 2) * 1024 * 1024) }
    self.control = values if mode == "frame-held"
    weak = WeakRef.new(values)
    refs = values.map { |value| WeakRef.new(value) }
    unless mode == "frame-idle"
      workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
      8.times do |i|
        frames = MergeStringFrames.new(values[2 * i].to_slice, values[2 * i + 1].to_slice)
        raise "frame dispatch" unless try_encode_merge_pair(frames, workspace)
      end
    end
    {weak, refs}
  end

  @[NoInline]
  def self.retention_sample(part, mode)
    n = 65536
    keys = Slice(UInt64).new(n) { |i| i.to_u64 }
    values = Array(String).new(n) { |i| i.to_s.rjust(1024, 'x') }
    self.control = values if mode == "held"
    weak = WeakRef.new(values)
    refs = (0...n).step(257).map { |i| WeakRef.new(values[i]) }.to_a
    unless mode == "idle"
      @@string_worker_busy.set(1) if mode == "serial"
      write_uint64_string_pair(part, "k", keys, "v", values.to_unsafe.to_slice(n), 4096)
    end
    {weak, refs}
  ensure
    @@string_worker_busy.set(0)
  end
end

@[NoInline]
def scrub_stack(index)
  scratch = uninitialized UInt64[8192]
  Intrinsics.memset(scratch.to_unsafe.as(Void*), 0_u8, LibC::SizeT.new(sizeof(typeof(scratch))), true)
  scratch[index]
end

alias Enc = CrystalClick::PartWriterInfrastructure::StreamEncoding
Enc.caller = Fiber.current.object_id
name = File.tempname("retention-probe")
mode = ARGV[0]? || ""
frame = {"frame", "frame-held", "frame-idle"}.includes?(mode)
held = {"held", "frame-held"}.includes?(mode)
abort "expected idle, serial, parallel, held, frame, frame-held or frame-idle" unless frame || {"idle", "serial", "parallel", "held"}.includes?(mode)
begin
  weak, refs = if frame
                 CrystalClick::WidePartWriter.retention_frame(mode)
               else
                 CrystalClick::WidePartWriter.retention_sample(name, mode)
               end
  5.times { |i| raise "stack" unless scrub_stack(i).zero?; GC.collect }
  alive = refs.count { |w| w.value }
  puts "#{mode} worker_marks=#{Enc.other} array_alive=#{!!weak.value} live_strings=#{alive}/#{refs.size}"
  expected = frame ? (mode == "frame-idle" ? 0 : 8) : ({"parallel", "held"}.includes?(mode) ? 16 : 0)
  puts "last_pair_alive=#{refs.last(2).map { |w| !!w.value }}" if frame
  raise "dispatch" unless Enc.other == expected
  # Leave room for occasional conservative roots. The original regression
  # kept every sampled String alive in each Linux ARM64 debug run.
  alarm = !held && (weak.value || alive > refs.size // 16)
  raise "control" if held && (!weak.value || alive != refs.size)
ensure
  FileUtils.rm_rf(name)
end
abort "retention alarm in #{mode} after five collections", 2 if alarm
