require "json"
require "crystal-click"

# Vary the lifetimes of the typed destination and the RowBinary sink
# independently. Open the same checked reader on every iteration.
module MergeTreeWideOwnership
  extend self

  private def elapsed(start : Time::Instant)
    (Time.instant - start).total_nanoseconds.to_i64
  end

  private def measure(part, column, oracle, rows, warmups, samples, type : T.class) forall T
    mode = ARGV[7]
    raise ArgumentError.new("unknown ownership policy") unless {"owned", "owned_sink", "into", "into_sink"}.includes?(mode)
    reuse = mode.starts_with?("into")
    values = reuse ? Slice(T).new(rows.to_i) : Slice(T).empty
    reusable = IO::Memory.new(oracle.size) if mode.ends_with?("_sink")
    initial_heap = GC.stats.heap_size
    measurements = Array(NamedTuple(open_ns: Int64, read_ns: Int64, write_ns: Int64, scan_ns: Int64, allocated_bytes: UInt64, gc_cycles: UInt64, iteration_ns: Int64, iteration_bytes: UInt64, iteration_gc: UInt64, heap_bytes: UInt64)).new(samples)
    cpu_start = 0.0
    (warmups + samples).times do |index|
      if index == warmups
        times = Process.times
        cpu_start = times.utime + times.stime
      end
      initial_bytes = GC.stats.total_bytes
      initial_gc = GC.prof_stats.gc_no.to_u64
      iteration_start = Time.instant
      readers = CrystalClick::WidePart.open_primitive_numeric_columns(part, [column], verify_data_checksums: true)
      raise ArgumentError.new("primitive numeric selection rejected") unless readers && readers.size == 1
      reader = readers.first
      open_ns = elapsed(iteration_start)
      raise ArgumentError.new("numeric row or type mismatch") unless reader.row_count == rows && reader.column_type == T.name
      output = if sink = reusable
                 sink.clear
                 sink
               else
                 IO::Memory.new(oracle.size)
               end
      bytes = GC.stats.total_bytes
      gc = GC.prof_stats.gc_no.to_u64
      start = Time.instant
      if reuse
        reader.read_numeric_mark_range_into(column, 0, reader.mark_count, values)
      else
        array = reader.read_numeric_mark_range(column, 0, reader.mark_count, type)
        values = Slice.new(array.to_unsafe, array.size)
      end
      started = Time.instant
      output.write(values.to_unsafe_bytes)
      write_ns = elapsed(started)
      scan_ns = elapsed(start)
      iteration_ns = elapsed(iteration_start)
      final = GC.stats
      final_bytes = final.total_bytes
      final_gc = GC.prof_stats.gc_no.to_u64
      raise ArgumentError.new("RowBinary differs") unless output.to_slice == oracle
      if index >= warmups
        measurements << {open_ns: open_ns, read_ns: scan_ns - write_ns, write_ns: write_ns, scan_ns: scan_ns,
                         allocated_bytes: final_bytes - bytes, gc_cycles: final_gc - gc,
                         iteration_ns: iteration_ns, iteration_bytes: final_bytes - initial_bytes, iteration_gc: final_gc - initial_gc, heap_bytes: final.heap_size}
      end
    end
    times = Process.times
    # Batch CPU includes verification and bookkeeping, excludes warmup and JSON.
    cpu_ns = ((times.utime + times.stime - cpu_start) * 1e9).round.to_i64
    puts({cpu_ns: cpu_ns, samples: measurements, rows: rows, bytes: oracle.size, reader: mode, initial_heap: initial_heap, sql_type: T.name, type_id: T.name.downcase}.to_json)
  end

  def run(part, column, oracle_path, rows, warmups, samples, key)
    {% if flag?(:big_endian) %}
      {% raise "Wide numeric RowBinary requires a little-endian host" %}
    {% end %}
    raise ArgumentError.new("invalid iteration counts") unless rows > 0 && warmups >= 0 && samples > 0
    oracle = File.read(oracle_path).to_slice
    {% for type in [UInt8, UInt16, UInt32, UInt64, Int8, Int16, Int32, Int64, Float32, Float64] %}
      return measure(part, column, oracle, rows, warmups, samples, {{type}}) if key == {{type.stringify.downcase}}
    {% end %}
    raise ArgumentError.new("not a primitive numeric column")
  end
end

begin
  raise ArgumentError.new("usage: mergetree_wide_ownership PART COLUMN ORACLE ROWS WARMUPS SAMPLES TYPE_ID MODE") unless ARGV.size == 8
  MergeTreeWideOwnership.run(ARGV[0], ARGV[1], ARGV[2], ARGV[3].to_u64, ARGV[4].to_i, ARGV[5].to_i, ARGV[6])
rescue ex : Exception
  STDERR.puts "mergetree_wide_ownership: #{ex.message}"
  exit(1)
end
