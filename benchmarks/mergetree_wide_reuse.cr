require "json"
require "crystal-click"

# Compare reopening a checked Wide numeric reader for every scan with reusing
# one reader. Both arms fill an exact-size, preallocated Slice.
module MergeTreeWideReuse
  extend self

  alias Sample = NamedTuple(
    open_ns: Int64,
    read_ns: Int64,
    verify_ns: Int64,
    iteration_ns: Int64,
    allocated_bytes: UInt64,
    gc_cycles: UInt64,
    iteration_bytes: UInt64,
    iteration_gc: UInt64,
    heap_bytes: UInt64,
  )
  alias Readings = NamedTuple(samples: Array(Sample), cpu_ns: Int64, mark_count: Int32)

  private def elapsed(start : Time::Instant) : Int64
    (Time.instant - start).total_nanoseconds.to_i64
  end

  private def validate_reader(reader, column : String, rows : UInt64, oracle_bytes : Int32, type : T.class) forall T
    unless reader.row_count == rows && reader.column_type == T.name && reader.mark_count > 0
      raise ArgumentError.new("numeric reader signature mismatch")
    end
    raise ArgumentError.new("oracle byte count does not match numeric rows") unless oracle_bytes == (rows * sizeof(T)).to_i32
  end

  private def read_sample(reader, values : Slice(T), column : String, oracle : Slice(UInt8),
                          open_ns : Int64, iteration_start : Time::Instant,
                          iteration_bytes_start : UInt64, iteration_gc_start : UInt64) : Sample forall T
    allocated_start = GC.stats.total_bytes
    gc_start = GC.prof_stats.gc_no.to_u64
    read_start = Time.instant
    reader.read_numeric_mark_range_into(column, 0, reader.mark_count, values)
    read_ns = elapsed(read_start)
    allocated_bytes = GC.stats.total_bytes - allocated_start
    gc_cycles = GC.prof_stats.gc_no.to_u64 - gc_start

    verify_start = Time.instant
    raise ArgumentError.new("RowBinary differs") unless values.to_unsafe_bytes == oracle
    verify_ns = elapsed(verify_start)
    final = GC.stats
    {
      open_ns: open_ns,
      read_ns: read_ns,
      verify_ns: verify_ns,
      iteration_ns: elapsed(iteration_start),
      allocated_bytes: allocated_bytes,
      gc_cycles: gc_cycles,
      iteration_bytes: final.total_bytes - iteration_bytes_start,
      iteration_gc: GC.prof_stats.gc_no.to_u64 - iteration_gc_start,
      heap_bytes: final.heap_size,
    }
  end

  private def fresh_scans(part : String, column : String, oracle : Slice(UInt8), rows : UInt64,
                          warmups : Int32, samples : Int32, values : Slice(T), type : T.class) : Readings forall T
    measurements = Array(Sample).new(samples)
    cpu_start = 0.0
    marks = 0
    (warmups + samples).times do |index|
      if index == warmups
        times = Process.times
        cpu_start = times.utime + times.stime
      end
      iteration_start = Time.instant
      iteration_bytes_start = GC.stats.total_bytes
      iteration_gc_start = GC.prof_stats.gc_no.to_u64
      open_start = Time.instant
      readers = CrystalClick::WidePart.open_primitive_numeric_columns(
        part, [column], verify_data_checksums: true)
      raise ArgumentError.new("primitive numeric selection rejected") unless readers && readers.size == 1
      reader = readers.first
      open_ns = elapsed(open_start)
      validate_reader(reader, column, rows, oracle.size, type)
      marks = reader.mark_count
      sample = read_sample(reader, values, column, oracle, open_ns, iteration_start,
                           iteration_bytes_start, iteration_gc_start)
      measurements << sample if index >= warmups
    end
    times = Process.times
    cpu_ns = ((times.utime + times.stime - cpu_start) * 1e9).round.to_i64
    {samples: measurements, cpu_ns: cpu_ns, mark_count: marks}
  end

  private def retained_scans(reader, column : String, oracle : Slice(UInt8), warmups : Int32,
                             samples : Int32, values : Slice(T)) : Readings forall T
    measurements = Array(Sample).new(samples)
    cpu_start = 0.0
    (warmups + samples).times do |index|
      if index == warmups
        times = Process.times
        cpu_start = times.utime + times.stime
      end
      iteration_start = Time.instant
      iteration_bytes_start = GC.stats.total_bytes
      iteration_gc_start = GC.prof_stats.gc_no.to_u64
      sample = read_sample(reader, values, column, oracle, 0_i64, iteration_start,
                           iteration_bytes_start, iteration_gc_start)
      measurements << sample if index >= warmups
    end
    times = Process.times
    cpu_ns = ((times.utime + times.stime - cpu_start) * 1e9).round.to_i64
    {samples: measurements, cpu_ns: cpu_ns, mark_count: reader.mark_count}
  end

  private def measure_fresh(part : String, column : String, oracle : Slice(UInt8), rows : UInt64,
                            warmups : Int32, samples : Int32, key : String, type : T.class) forall T
    values = Slice(T).new(rows.to_i)
    process_start = Time.instant
    initial_heap = GC.stats.heap_size
    readings = fresh_scans(part, column, oracle, rows, warmups, samples, values, type)
    {
      reader: "fresh",
      sink: "preallocated_exact_slice",
      rows: rows,
      marks: readings[:mark_count],
      bytes: oracle.size,
      sql_type: T.name,
      type_id: key,
      setup_ns: 0_i64,
      setup_allocated_bytes: 0_u64,
      setup_gc_cycles: 0_u64,
      initial_heap: initial_heap,
      cpu_ns: readings[:cpu_ns],
      process_wall_ns: elapsed(process_start),
      samples: readings[:samples],
    }
  end

  private def measure_retained(part : String, column : String, oracle : Slice(UInt8), rows : UInt64,
                               warmups : Int32, samples : Int32, key : String, type : T.class) forall T
    values = Slice(T).new(rows.to_i)
    process_start = Time.instant
    initial_heap = GC.stats.heap_size
    setup_bytes = GC.stats.total_bytes
    setup_gc = GC.prof_stats.gc_no.to_u64
    readings = nil.as(Readings?)
    setup_ns = 0_i64
    setup_allocated_bytes = 0_u64
    setup_gc_cycles = 0_u64
    CrystalClick::WidePart.open_reusable_numeric(part, column) do |reader|
      setup_ns = elapsed(process_start)
      setup_allocated_bytes = GC.stats.total_bytes - setup_bytes
      setup_gc_cycles = GC.prof_stats.gc_no.to_u64 - setup_gc
      validate_reader(reader, column, rows, oracle.size, type)
      readings = retained_scans(reader, column, oracle, warmups, samples, values)
    end
    result = readings || raise ArgumentError.new("reusable numeric scan did not run")
    {
      reader: "retained",
      sink: "preallocated_exact_slice",
      rows: rows,
      marks: result[:mark_count],
      bytes: oracle.size,
      sql_type: T.name,
      type_id: key,
      setup_ns: setup_ns,
      setup_allocated_bytes: setup_allocated_bytes,
      setup_gc_cycles: setup_gc_cycles,
      initial_heap: initial_heap,
      cpu_ns: result[:cpu_ns],
      process_wall_ns: elapsed(process_start),
      samples: result[:samples],
    }
  end

  private def measure(part, column, oracle, rows, warmups, samples, key, mode, type : T.class) forall T
    raise ArgumentError.new("unknown reader arm") unless {"fresh", "retained"}.includes?(mode)
    result = if mode == "fresh"
               measure_fresh(part, column, oracle, rows, warmups, samples, key, type)
             else
               measure_retained(part, column, oracle, rows, warmups, samples, key, type)
             end
    puts result.to_json
  end

  def run(part, column, oracle_path, rows, warmups, samples, key, mode)
    {% if flag?(:big_endian) %}
      {% raise "Wide numeric RowBinary requires a little-endian host" %}
    {% end %}
    raise ArgumentError.new("invalid iteration counts") unless rows > 0 && warmups >= 0 && samples > 0
    oracle = File.read(oracle_path).to_slice
    {% for type in [UInt8, UInt16, UInt32, UInt64, Int8, Int16, Int32, Int64, Float32, Float64] %}
      return measure(part, column, oracle, rows, warmups, samples, key, mode, {{type}}) if key == {{type.stringify.downcase}}
    {% end %}
    raise ArgumentError.new("not a primitive numeric column")
  end
end

begin
  raise ArgumentError.new("usage: mergetree_wide_reuse PART COLUMN ORACLE ROWS WARMUPS SAMPLES TYPE_ID ARM") unless ARGV.size == 8
  MergeTreeWideReuse.run(ARGV[0], ARGV[1], ARGV[2], ARGV[3].to_u64, ARGV[4].to_i, ARGV[5].to_i,
                         ARGV[6], ARGV[7])
rescue ex : Exception
  STDERR.puts "mergetree_wide_reuse: #{ex.message}"
  exit(1)
end
