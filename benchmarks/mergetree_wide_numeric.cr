require "json"
require "../src/crystal-click"

# Secondary control for the Wide generic path. Use the production numeric
# range API with the same checksum policy and a single buffered RowBinary sink.
module MergeTreeWideNumeric
  extend self

  private def elapsed(start : Time::Instant)
    (Time.instant - start).total_nanoseconds.to_i64
  end

  private def scan(reader, column, output, type : T.class) forall T
    values = reader.read_numeric_mark_range(column, 0, reader.mark_count, type)
    started = Time.instant
    output.write(Slice.new(values.to_unsafe, values.size).to_unsafe_bytes)
    {values.size, elapsed(started)}
  end

  def run(part, column, oracle_path, rows, warmups, samples, key)
    {% if flag?(:big_endian) %}
      {% raise "Wide numeric RowBinary requires a little-endian host" %}
    {% end %}
    raise ArgumentError.new("invalid iteration counts") unless rows > 0 && warmups >= 0 && samples > 0
    oracle = File.read(oracle_path).to_slice
    sql_type = ""
    measurements = Array(NamedTuple(open_ns: Int64, read_ns: Int64, write_ns: Int64, scan_ns: Int64, allocated_bytes: UInt64, gc_cycles: UInt64)).new
    (warmups + samples).times do |index|
      start = Time.instant
      readers = CrystalClick::WidePart.open_primitive_numeric_columns(part, [column], verify_data_checksums: true)
      raise ArgumentError.new("primitive numeric selection rejected") unless readers && readers.size == 1
      reader = readers.first
      open_ns = elapsed(start)
      sql_type = reader.column_type
      raise ArgumentError.new("numeric row or type mismatch") unless reader.row_count == rows && sql_type.downcase == key
      output = IO::Memory.new(oracle.size)
      bytes = GC.stats.total_bytes
      gc = GC.prof_stats.gc_no.to_u64
      start = Time.instant
      count, write_ns = case sql_type
                        when "UInt8"   then scan(reader, column, output, UInt8)
                        when "UInt16"  then scan(reader, column, output, UInt16)
                        when "UInt32"  then scan(reader, column, output, UInt32)
                        when "UInt64"  then scan(reader, column, output, UInt64)
                        when "Int8"    then scan(reader, column, output, Int8)
                        when "Int16"   then scan(reader, column, output, Int16)
                        when "Int32"   then scan(reader, column, output, Int32)
                        when "Int64"   then scan(reader, column, output, Int64)
                        when "Float32" then scan(reader, column, output, Float32)
                        when "Float64" then scan(reader, column, output, Float64)
                        else                raise ArgumentError.new("not a primitive numeric column")
                        end
      scan_ns = elapsed(start)
      allocated = GC.stats.total_bytes - bytes
      cycles = GC.prof_stats.gc_no.to_u64 - gc
      raise ArgumentError.new("RowBinary differs") unless count == rows && output.to_slice == oracle
      if index >= warmups
        measurements << {open_ns: open_ns, read_ns: scan_ns - write_ns, write_ns: write_ns, scan_ns: scan_ns,
                         allocated_bytes: allocated, gc_cycles: cycles}
      end
    end
    puts({samples: measurements, rows: rows, bytes: oracle.size, reader: "wide_numeric", sql_type: sql_type, type_id: key}.to_json)
  end
end

begin
  raise ArgumentError.new("usage: mergetree_wide_numeric PART COLUMN ORACLE ROWS WARMUPS SAMPLES TYPE_ID") unless ARGV.size == 7
  MergeTreeWideNumeric.run(ARGV[0], ARGV[1], ARGV[2], ARGV[3].to_u64, ARGV[4].to_i, ARGV[5].to_i, ARGV[6])
rescue ex : Exception
  STDERR.puts "mergetree_wide_numeric: #{ex.message}"
  exit(1)
end
