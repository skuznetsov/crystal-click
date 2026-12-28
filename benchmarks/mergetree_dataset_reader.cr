require "crystal-click"
require "json"

# Read the same first part as the native probe during its idle control.
# Input paths belong to an immutable, retained local fixture.
def now_ns
  raise "clock_gettime failed" unless LibC.clock_gettime(LibC::CLOCK_MONOTONIC, out t) == 0
  t.tv_sec.to_i64 * 1_000_000_000_i64 + t.tv_nsec
end

class Gate
  @ready = Atomic(Int32).new(0)
  @started = Atomic(Bool).new(false)
  @failed = Atomic(Bool).new(false)

  def arrive
    @ready.add(1)
  end

  def wait
    until @started.get
      raise "aborted" if @failed.get
      sleep 100.microseconds
    end
  end

  def release
    until @ready.get == 2 || @failed.get
      sleep 100.microseconds
    end
    @started.set(true)
  end

  def abort
    @failed.set(true)
  end
end

def read_window(part, keys, gate)
  CrystalClick::WidePart.open_reusable_numeric(part, "pk") do |reader|
    raise "wrong shape" unless reader.row_count == keys.size // 8 && reader.column_type == "UInt64"
    buffer = Slice(UInt64).new(keys.size // 8)
    marks = reader.mark_count
    scan = -> {
      reader.read_numeric_mark_range_into("pk", 0, marks, buffer)
      raise "key mismatch" unless buffer.to_unsafe_bytes == keys
    }
    scan.call
    gate.arrive
    gate.wait
    t0 = now_ns
    count = 0
    loop do
      scan.call
      count += 1
      break if now_ns - t0 >= 20_000_000
    end
    {idle_scans: count, idle_ns: now_ns - t0, start_ns: t0}
  end
end

raise "expected part and oracle" unless ARGV.size == 2
keys = File.read(ARGV[1]).to_slice
raise "wrong oracle" if keys.empty? || keys.size % 8 != 0
gate = Gate.new
reports = Array(NamedTuple(idle_scans: Int32, idle_ns: Int64, start_ns: Int64)?).new(2, nil)
errors = Array(Exception?).new(2, nil)
threads = Array(Fiber::ExecutionContext::Isolated).new(2) do |i|
  Fiber::ExecutionContext::Isolated.new("reader-#{i}") do
    begin
      reports[i] = read_window(ARGV[0], keys, gate)
    rescue e
      errors[i] = e
      gate.abort
    end
  end
end
gate.release
threads.each(&.wait)
errors.each { |error| raise error if error }
puts reports.to_json
