require "json"
require "../src/crystal-click"
require "./mergetree_types_compact"
require "./mergetree_types_qbit"
require "./mergetree_types_aggregate"

# Read one physical column from an immutable MergeTree part. Each scan opens
# a fresh reader and serializes every row, in part order, to a buffered sink.
module MergeTreeTypesProbe
  extend self

  struct Sample
    include JSON::Serializable

    getter open_ns : Int64
    getter scan_ns : Int64
    getter read_ns : Int64
    getter write_ns : Int64
    getter allocated_bytes : UInt64
    getter gc_cycles : UInt64

    def initialize(@open_ns, @scan_ns, @read_ns, @write_ns, @allocated_bytes, @gc_cycles)
    end
  end

  private def elapsed(started : Time::Instant) : Int64
    (Time.instant - started).total_nanoseconds.to_i64
  end

  # The physical readers validate the metadata and checksums. This dispatch
  # reads the exact declaration from the part before constructing the reader.
  private def metadata(part : String, column : String) : Tuple(String, Bool, Bool)
    path = File.join(part, "columns.txt")
    raise ArgumentError.new("columns.txt exceeds metadata limit") if File.size(path) > CrystalClick::WidePart::MAX_METADATA_FILE_BYTES
    columns = CrystalClick::WidePart.parse_columns_metadata(File.read(path))
    sql_type = columns.find { |entry| entry[0] == column }.try(&.[1]) ||
               raise(ArgumentError.new("selected column is absent from columns.txt"))
    checksums = CrystalClick::PartChecksums.open(part)
    compact = CrystalClick::CompactMarkFileAdapter.routing_candidate?(part, checksums)
    mrk4 = File.exists?(File.join(part, "data.mrk4")) || File.exists?(File.join(part, "data.cmrk4"))
    {sql_type, compact, mrk4}
  end

  # Serialize an already decoded physical value. The scalar codec handles
  # less common nominal values, including Variant, Dynamic, QBit and Geo.
  private def write_varuint(io : IO, value : UInt64) : Nil
    while value >= 0x80_u64
      io.write_byte(((value & 0x7f_u64) | 0x80_u64).to_u8)
      value >>= 7
    end
    io.write_byte(value.to_u8)
  end

  private def write_value(io : IO, value : CrystalClick::BinaryValue) : Nil
    type = value.type
    case type.tag
    when CrystalClick::BinaryDataType::TAG_ARRAY, CrystalClick::BinaryDataType::TAG_MAP,
         CrystalClick::BinaryDataType::TAG_NESTED
      count = value.element_count
      write_varuint(io, (type.tag == CrystalClick::BinaryDataType::TAG_MAP ? count // 2 : count).to_u64)
      count.times { |index| write_value(io, value.element_at(index)) }
    when CrystalClick::BinaryDataType::TAG_UNNAMED_TUPLE, CrystalClick::BinaryDataType::TAG_NAMED_TUPLE
      value.element_count.times { |index| write_value(io, value.element_at(index)) }
    when CrystalClick::BinaryDataType::TAG_NULLABLE
      if value.is_null?
        io.write_byte(1_u8)
      else
        io.write_byte(0_u8)
        write_value(io, value.child_at(0))
      end
    when CrystalClick::BinaryDataType::TAG_LOW_CARDINALITY, CrystalClick::BinaryDataType::TAG_SIMPLE_AGGREGATE,
         CrystalClick::BinaryDataType::TAG_CUSTOM
      write_value(io, value.child_at(0))
    when CrystalClick::BinaryDataType::TAG_STRING
      write_varuint(io, value.byte_size.to_u64)
      io.write(value.bytes)
    when CrystalClick::BinaryDataType::TAG_VARIANT
      if value.is_null?
        io.write_byte(0xff_u8)
      else
        io.write_byte(value.variant_index? || raise(ArgumentError.new("missing Variant index")))
        write_value(io, value.variant_child? || raise(ArgumentError.new("missing Variant child")))
      end
    when CrystalClick::BinaryDataType::TAG_DYNAMIC,
         CrystalClick::BinaryDataType::TAG_JSON, CrystalClick::BinaryDataType::TAG_QBIT,
         CrystalClick::BinaryDataType::TAG_AGGREGATE_FUNCTION
      io.write(CrystalClick::BinaryValueCodec.encode_value(value, CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS))
    else
      io.write(value.bytes)
    end
  end

  private def write_document(io : IO, document : CrystalClick::ObjectDocument, type : CrystalClick::BinaryDataType) : Nil
    entries = Array(Tuple(String, CrystalClick::BinaryValue)).new(document.path_count)
    document.path_count.times do |index|
      entries << {document.path_at(index), document.value_at(index)}
    end
    row = CrystalClick::BinaryJsonRow.new(type, entries, CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS)
    write_value(io, CrystalClick::BinaryValue.json(type, row))
  end

  private def write_storage(io : IO, value : CrystalClick::StorageColumnValue, schema : CrystalClick::StorageColumnSchema, type : CrystalClick::BinaryDataType) : Nil
    if schema.object?
      write_document(io, value.object_document, type)
    elsif schema.bulk?
      write_value(io, value.bulk_value)
    elsif schema.array?
      write_varuint(io, value.child_count.to_u64)
      value.child_count.times { |index| write_storage(io, value.child_at(index), schema.child_at(0), type.child_at(0)) }
    elsif schema.tuple?
      value.child_count.times { |index| write_storage(io, value.child_at(index), schema.child_at(index), type.child_at(index)) }
    else
      raise ArgumentError.new("unsupported recursive storage value")
    end
  end

  private def write_marks(io : IO, marks : Array(Array(CrystalClick::BinaryValue))) : UInt64
    count = 0_u64
    marks.each do |mark|
      mark.each do |value|
        write_value(io, value)
        count += 1
      end
    end
    count
  end

  private def scan(io : IO, reader : CrystalClick::BinaryBulkColumnReader | CrystalClick::CompactBinaryBulkColumnReader | CrystalClick::DynamicBulkColumnReader | CrystalClick::CompactDynamicBulkColumnReader | CrystalClick::ObjectColumnReader | CrystalClick::CompactRecursiveJsonColumnReader | CrystalClick::RecursiveStorageColumnReader | MergeTreeCompactNormalizedReader | MergeTreeCompactQBitReader | MergeTreeCompactAggregateReader, type : CrystalClick::BinaryDataType, schema : CrystalClick::StorageColumnSchema?, columnar : Bool) : Tuple(UInt64, Int64)
    case reader
    when CrystalClick::CompactBinaryBulkColumnReader
      if columnar
        count = 0_u64
        write_ns = 0_i64
        reader.each_columnar_mark(0, reader.mark_count, immutable: true) do |mark|
          started = Time.instant
          mark.write_row_binary(io)
          write_ns += elapsed(started)
          count += mark.row_count.to_u64
        end
        {count, write_ns}
      else
        marks = reader.read_marks(0, reader.mark_count)
        started = Time.instant
        count = write_marks(io, marks)
        {count, elapsed(started)}
      end
    when CrystalClick::BinaryBulkColumnReader, CrystalClick::DynamicBulkColumnReader, CrystalClick::CompactDynamicBulkColumnReader, MergeTreeCompactNormalizedReader, MergeTreeCompactQBitReader, MergeTreeCompactAggregateReader
      marks = reader.read_marks(0, reader.mark_count)
      started = Time.instant
      count = write_marks(io, marks)
      {count, elapsed(started)}
    when CrystalClick::ObjectColumnReader
      count = 0_u64
      marks = reader.read_marks(0, reader.mark_row_counts.size)
      started = Time.instant
      marks.each do |mark|
        mark.each do |document|
          write_document(io, document, type)
          count += 1
        end
      end
      {count, elapsed(started)}
    when CrystalClick::CompactRecursiveJsonColumnReader, CrystalClick::RecursiveStorageColumnReader
      count = 0_u64
      shape = schema || raise ArgumentError.new("missing recursive schema")
      marks = reader.read_marks(0, reader.mark_count)
      started = Time.instant
      marks.each do |mark|
        mark.each do |value|
          write_storage(io, value, shape, type)
          count += 1
        end
      end
      {count, elapsed(started)}
    else
      raise ArgumentError.new("unsupported reader")
    end
  end

  private alias Reader = MergeTreeCompactNormalizedReader | MergeTreeCompactQBitReader | MergeTreeCompactAggregateReader | CrystalClick::BinaryBulkColumnReader | CrystalClick::CompactBinaryBulkColumnReader | CrystalClick::DynamicBulkColumnReader | CrystalClick::CompactDynamicBulkColumnReader | CrystalClick::ObjectColumnReader | CrystalClick::CompactRecursiveJsonColumnReader | CrystalClick::RecursiveStorageColumnReader

  private def open_reader(part : String, column : String, type : CrystalClick::BinaryDataType, schema : CrystalClick::StorageColumnSchema?, compact : Bool, mrk4 : Bool) : Tuple(Reader, String, Bool)
    if type.contains_json?
      shape = schema || raise ArgumentError.new("missing JSON storage schema")
      if compact
        reader = CrystalClick::CompactRecursiveJsonColumnReader.open(part, column, shape)
        {reader.as(Reader), "compact_recursive_json", false}
      elsif type.tag == CrystalClick::BinaryDataType::TAG_JSON
        reader = CrystalClick::ObjectColumnReader.open(part, column, shape.object_schema)
        {reader.as(Reader), "wide_object", false}
      else
        reader = CrystalClick::RecursiveStorageColumnReader.open(part, column, shape)
        {reader.as(Reader), "wide_recursive_json", false}
      end
    elsif type.contains_dynamic?
      reader = compact ? CrystalClick::CompactDynamicBulkColumnReader.open(part, column, type) : CrystalClick::DynamicBulkColumnReader.open(part, column, type)
      {reader.as(Reader), compact ? "compact_dynamic" : "wide_dynamic", false}
    elsif compact && type.contains_qbit?
      reader = MergeTreeCompactQBitReader.new(part, column, type)
      {reader.as(Reader), "compact_qbit_bulk", false}
    elsif compact && type.contains_aggregate_function?
      reader = MergeTreeCompactAggregateReader.new(part, column, type)
      {reader.as(Reader), "compact_aggregate_bulk", false}
    elsif compact
      # Only the ordinary numeric/recursive columnar profile admits direct
      # lane-backed RowBinary output. Other types use the owned BinaryBulk path.
      columnar = mrk4 && columnar_type?(type)
      if columnar
        begin
          reader = CrystalClick::CompactBinaryBulkColumnReader.open(part, column, type, columnar: true)
          return {reader.as(Reader), "compact_columnar", true}
        rescue ex : CrystalClick::UnsupportedFormatError
          # The physical String profile can lack the size stream required by
          # columnar decoding. Retry the ordinary typed reader below.
        end
      end
      begin
        reader = CrystalClick::CompactBinaryBulkColumnReader.open(part, column, type)
        {reader.as(Reader), "compact_binary_bulk", false}
      rescue ex : CrystalClick::UnsupportedFormatError
        reader = MergeTreeCompactNormalizedReader.new(part, column, type)
        {reader.as(Reader), "compact_normalized_bulk", false}
      end
    else
      reader = CrystalClick::BinaryBulkColumnReader.open(part, column, type)
      {reader.as(Reader), "wide_binary_bulk", false}
    end
  end

  private def columnar_type?(type : CrystalClick::BinaryDataType) : Bool
    case type.tag
    when CrystalClick::BinaryDataType::TAG_ARRAY, CrystalClick::BinaryDataType::TAG_NULLABLE
      columnar_type?(type.child_at(0))
    when CrystalClick::BinaryDataType::TAG_UNNAMED_TUPLE, CrystalClick::BinaryDataType::TAG_NAMED_TUPLE
      type.child_count > 0 && (0...type.child_count).all? { |index| columnar_type?(type.child_at(index)) }
    when CrystalClick::BinaryDataType::TAG_STRING,
         CrystalClick::BinaryDataType::TAG_UINT8, CrystalClick::BinaryDataType::TAG_UINT16,
         CrystalClick::BinaryDataType::TAG_UINT32, CrystalClick::BinaryDataType::TAG_UINT64,
         CrystalClick::BinaryDataType::TAG_INT8, CrystalClick::BinaryDataType::TAG_INT16,
         CrystalClick::BinaryDataType::TAG_INT32, CrystalClick::BinaryDataType::TAG_INT64,
         CrystalClick::BinaryDataType::TAG_FLOAT32, CrystalClick::BinaryDataType::TAG_FLOAT64
      true
    else
      false
    end
  end

  def run(part : String, column : String, oracle_path : String, expected_rows : UInt64, warmups : Int32, samples : Int32, type_id : String?) : Nil
    raise ArgumentError.new("warmups must be nonnegative and samples positive") if warmups < 0 || samples <= 0
    raise ArgumentError.new("expected rows must be positive") if expected_rows == 0_u64
    sql_type, compact, mrk4 = metadata(part, column)
    type = CrystalClick::BinaryRecursiveDataTypeNameReader.parse_canonical(sql_type) ||
           raise(ArgumentError.new("unsupported SQL type #{sql_type}"))
    schema = type.contains_json? ? CrystalClick::CompactJsonColumnAdapter.schema_for_json_declaration(sql_type) : nil
    oracle = File.read(oracle_path).to_slice
    raise ArgumentError.new("RowBinary oracle is empty") if oracle.empty?
    measurements = Array(Sample).new(samples)
    reader_name = ""
    (warmups + samples).times do |index|
      open_started = Time.instant
      reader, current_name, columnar = open_reader(part, column, type, schema, compact, mrk4)
      open_ns = elapsed(open_started)
      if index == 0
        reader_name = current_name
      elsif current_name != reader_name
        raise ArgumentError.new("reader changed across scans")
      end
      unless reader.row_count == expected_rows
        raise ArgumentError.new("reader row count differs from expected rows")
      end
      output = IO::Memory.new(oracle.size)
      allocation_start = GC.stats.total_bytes
      gc_start = GC.prof_stats.gc_no
      scan_started = Time.instant
      rows, write_ns = scan(output, reader, type, schema, columnar)
      scan_ns = elapsed(scan_started)
      allocated = GC.stats.total_bytes - allocation_start
      gc_cycles = GC.prof_stats.gc_no.to_u64 - gc_start.to_u64
      unless rows == expected_rows && output.to_slice == oracle
        raise ArgumentError.new("RowBinary differs: rows #{rows}/#{expected_rows}, bytes #{output.size}/#{oracle.size}")
      end
      measurements << Sample.new(open_ns, scan_ns, scan_ns - write_ns, write_ns, allocated, gc_cycles) if index >= warmups
    end
    puts({samples: measurements, rows: expected_rows, bytes: oracle.size, reader: reader_name, sql_type: sql_type, type_id: type_id}.to_json)
  end

  def main : Nil
    unless ARGV.size == 6 || ARGV.size == 7
      STDERR.puts "usage: mergetree_types PART COLUMN ORACLE ROWS WARMUPS SAMPLES [TYPE_ID]"
      exit(2)
    end
    run(ARGV[0], ARGV[1], ARGV[2], ARGV[3].to_u64, ARGV[4].to_i32, ARGV[5].to_i32, ARGV[6]?)
  rescue ex : Exception
    STDERR.puts "mergetree_types: #{ex.message || ex.class.name}"
    exit(1)
  end
end

MergeTreeTypesProbe.main
