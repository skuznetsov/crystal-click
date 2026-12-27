require "json"
require "crystal-click"

{% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
  {% raise "Wide scale readers require isolated execution contexts" %}
{% end %}

module MergeTreeWideScale
  extend self

  ROW_COUNT    = 65_536_u64
  WARMUP_SCANS =         24
  PART_COLUMN  = "v"

  alias WorkerReport = NamedTuple(
    start_ns: Int64,
    end_ns: Int64,
    reads: Array(Int64),
    verified: Int32,
    native_thread_id: UInt64,
  )
  alias OutputWorker = NamedTuple(
    start_ns: Int64,
    end_ns: Int64,
    reads: Array(Int64),
    verified: Int32,
  )
  alias WorkerOutcome = NamedTuple(report: WorkerReport?, error: String?)

  private class StartBarrier
    @mutex : Thread::Mutex
    @condition : Thread::ConditionVariable
    @arrived : Int32
    @released : Bool
    @aborted : String?

    def initialize(@participants : Int32)
      @mutex = Thread::Mutex.new
      @condition = Thread::ConditionVariable.new
      @arrived = 0
      @released = false
      @aborted = nil
    end

    def wait : Nil
      @mutex.synchronize do
        raise ArgumentError.new("start barrier was aborted: #{@aborted}") if @aborted

        @arrived += 1
        if @arrived == @participants
          @released = true
          @condition.broadcast
        else
          while !@released && !@aborted
            @condition.wait(@mutex)
          end
        end

        raise ArgumentError.new("start barrier was aborted: #{@aborted}") if @aborted
      end
    end

    def abort(message : String) : Nil
      @mutex.synchronize do
        unless @aborted
          @aborted = message
          @condition.broadcast
        end
      end
    end
  end

  private def monotonic_ns : Int64
    status = LibC.clock_gettime(LibC::CLOCK_MONOTONIC, out stamp)
    raise RuntimeError.new("clock_gettime(CLOCK_MONOTONIC) failed") unless status == 0
    stamp.tv_sec.to_i64 &* 1_000_000_000_i64 &+ stamp.tv_nsec.to_i64
  end

  private def native_thread_id : UInt64
    {% if flag?(:darwin) %}
      LibC.pthread_self.address.to_u64
    {% else %}
      LibC.pthread_self.to_u64
    {% end %}
  end

  private def validate_fixture(part : String, type_name : String) : Nil
    columns = File.read(File.join(part, "columns.txt"))
    expected_columns = "columns format version: 1\n2 columns:\n`pk` UInt64\n`v` #{type_name}\n"
    raise ArgumentError.new("part columns must be pk UInt64 and v #{type_name}") unless columns == expected_columns
  end

  private def validate_reader(reader, oracle : Slice(UInt8), type_name : String) : Nil
    unless reader.row_count == ROW_COUNT && reader.mark_count == 1 &&
           reader.mark_row_counts == [ROW_COUNT] && reader.column_type == type_name
      raise ArgumentError.new("Wide reader must have one 65536-row mark with v #{type_name}")
    end
    expected_bytes = ROW_COUNT * (type_name == "UInt64" ? sizeof(UInt64) : sizeof(UInt32)).to_u64
    raise ArgumentError.new("oracle byte count does not match the selected numeric column") unless oracle.size.to_u64 == expected_bytes
  end

  private def scan_once(reader, values : Slice(T), oracle : Slice(UInt8)) : Int64 forall T
    read_start = monotonic_ns
    reader.read_numeric_mark_range_into(PART_COLUMN, 0, 1, values)
    read_end = monotonic_ns
    read_ns = read_end - read_start
    raise ArgumentError.new("numeric read duration must be positive") unless read_ns > 0
    raise ArgumentError.new("RowBinary differs from oracle") unless values.to_unsafe_bytes == oracle
    read_ns
  end

  private def worker(part : String, oracle : Slice(UInt8), scan_count : Int32,
                     type_name : String, barrier : StartBarrier, type : T.class) : WorkerReport forall T
    values = Slice(T).new(ROW_COUNT.to_i)
    reads = Array(Int64).new(scan_count)
    verified = 0_i32
    thread_id = native_thread_id

    CrystalClick::WidePart.open_reusable_numeric(part, PART_COLUMN) do |reader|
      validate_reader(reader, oracle, type_name)

      WARMUP_SCANS.times do
        scan_once(reader, values, oracle)
      end

      barrier.wait
      start_ns = monotonic_ns
      scan_count.times do
        reads << scan_once(reader, values, oracle)
        verified += 1
      end
      end_ns = monotonic_ns
      raise ArgumentError.new("worker end time preceded its start time") unless end_ns > start_ns

      {
        start_ns:         start_ns,
        end_ns:           end_ns,
        reads:            reads,
        verified:         verified,
        native_thread_id: thread_id,
      }
    end
  end

  private def run_typed(part : String, oracle : Slice(UInt8), scan_count : Int32,
                        reader_count : Int32, type_name : String, type : T.class) : Nil forall T
    validate_fixture(part, type_name)
    barrier = StartBarrier.new(reader_count)
    outcomes = Array(WorkerOutcome?).new(reader_count, nil)
    contexts = Array(Fiber::ExecutionContext::Isolated).new(reader_count)
    launch_error = nil.as(Exception?)

    begin
      reader_count.times do |index|
        contexts << Fiber::ExecutionContext::Isolated.new("wide-scale-worker-#{index + 1}") do
          begin
            report = worker(part, oracle, scan_count, type_name, barrier, type)
            outcomes[index] = {report: report, error: nil}
          rescue ex : Exception
            message = "worker #{index + 1}: #{ex.class}: #{ex.message || "unknown error"}"
            barrier.abort(message)
            outcomes[index] = {report: nil, error: message}
          end
        end
      end
    rescue ex : Exception
      barrier.abort("could not start worker thread: #{ex.message || ex.class.name}")
      launch_error = ex
    ensure
      contexts.each do |context|
        begin
          context.wait
        rescue ex : Exception
          launch_error ||= ex
        end
      end
    end

    raise launch_error if launch_error

    reports = Array(OutputWorker).new(reader_count)
    thread_ids = Set(UInt64).new
    outcomes.each_with_index do |outcome, index|
      record = outcome || raise ArgumentError.new("worker #{index + 1} did not report an outcome")
      if message = record[:error]
        raise ArgumentError.new(message)
      end
      report = record[:report] || raise ArgumentError.new("worker #{index + 1} has no report")
      raise ArgumentError.new("workers did not use distinct native threads") unless thread_ids.add?(report[:native_thread_id])
      unless report[:reads].size == scan_count && report[:verified] == scan_count
        raise ArgumentError.new("worker #{index + 1} did not verify every scan")
      end
      reports << {
        start_ns: report[:start_ns],
        end_ns:   report[:end_ns],
        reads:    report[:reads],
        verified: report[:verified],
      }
    end

    puts({workers: reports}.to_json)
  end

  def run(part : String, oracle_path : String, type_name : String) : Nil
    {% if flag?(:big_endian) %}
      {% raise "Wide numeric RowBinary requires a little-endian host" %}
    {% end %}

    reader_count = ENV.fetch("SCALE_READERS", "1").to_i
    scan_count = ENV.fetch("SCALE_SCANS", "1").to_i
    raise ArgumentError.new("SCALE_READERS must be from 1 through 8") unless 1 <= reader_count <= 8
    raise ArgumentError.new("SCALE_SCANS must be from 1 through 65536") unless 1 <= scan_count <= 65_536

    oracle = File.read(oracle_path).to_slice
    case type_name
    when "UInt32"
      run_typed(part, oracle, scan_count, reader_count, type_name, UInt32)
    when "UInt64"
      run_typed(part, oracle, scan_count, reader_count, type_name, UInt64)
    else
      raise ArgumentError.new("type must be UInt32 or UInt64")
    end
  end
end

begin
  raise ArgumentError.new("usage: mac-sdk PART ORACLE UInt32|UInt64") unless ARGV.size == 3
  MergeTreeWideScale.run(ARGV[0], ARGV[1], ARGV[2])
rescue ex : Exception
  STDERR.puts "mergetree_wide_scale: #{ex.class}: #{ex.message || "unknown error"}"
  exit(1)
end
