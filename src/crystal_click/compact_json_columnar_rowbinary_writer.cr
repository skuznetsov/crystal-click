require "json"

module CrystalClick
  # Writes one flat JSON row from the admitted columns in a columnar batch.
  # Sparse missing cells are omitted, active Nullable(UInt32) lanes retain
  # explicit nulls, and borrowed Strings are consumed before this call returns.
  # Supported leaves are borrowed String, inline UInt32, Int64, and Bool cells, plus
  # owned UInt32, UInt64, Int64, String, Bool, NULL, Nullable, and Dynamic
  # scalar values.
  # This reusable writer is caller-owned and must not be shared concurrently.
  class CompactJsonColumnarRowBinaryWriter
    @json_io : IO::Memory
    @json : JSON::Builder

    def initialize
      @json_io = IO::Memory.new
      @json = JSON::Builder.new(@json_io)
    end

    # Build the complete JSON row before writing any RowBinary bytes. An
    # encoding error leaves the output untouched and recreates the builder so
    # it can be reused; a write-side IO error can leave a partial frame.
    def write_row(output : IO, id : UInt64, batch : CompactJsonColumnarBatch, row : Int) : Nil
      unless row >= 0 && row < batch.row_count
        raise CorruptPartError.new("Compact JSON row is outside its active batch window")
      end

      @json_io.clear
      begin
        @json.document do
          @json.object do
            batch.column_count.times do |index|
              column = batch.column_at(index)
              if column.nullable_uint32_lane_active?
                values = column.nullable_uint32_values
                nulls = column.nullable_uint32_nulls
                unless values.size == batch.row_count && nulls.size == batch.row_count
                  raise CorruptPartError.new("Compact JSON Nullable(UInt32) lane row count differs")
                end
                @json.field(column.path) do
                  case nulls[row]
                  when 0_u8 then @json.number(values[row])
                  when 1_u8 then @json.null
                  else           raise CorruptPartError.new("Compact JSON Nullable(UInt32) null map is malformed")
                  end
                end
              else
                column.with_cell_at(row) do |cell|
                  @json.field(column.path) { write_cell(cell) }
                end
              end
            end
          end
        end
      rescue ex : Exception
        @json_io.clear
        @json = JSON::Builder.new(@json_io)
        raise ex
      end

      output.write_bytes(id, IO::ByteFormat::LittleEndian)
      write_var_uint(output, @json_io.size.to_u64)
      output.write(@json_io.to_slice)
      nil
    end

    private def write_cell(cell : CompactJsonColumnarCell) : Nil
      if bytes = cell.borrowed_string_bytes?
        @json.string { |escaped| escaped.write(bytes) }
      else
        if value = cell.uint32_value?
          @json.number(value)
        elsif value = cell.int64_value?
          @json.number(value)
        else
          case bool_value = cell.bool_value?
          when Bool
            @json.bool(bool_value)
          else
            write_binary_value(cell.materialize)
          end
        end
      end
      nil
    end

    private def write_binary_value(value : BinaryValue) : Nil
      return @json.null if value.is_null?

      case value.type.tag
      when BinaryDataType::TAG_UINT32
        @json.number(uint32_value(value))
      when BinaryDataType::TAG_UINT64
        @json.number(value.as_uint64)
      when BinaryDataType::TAG_INT64
        @json.number(value.as_int64)
      when BinaryDataType::TAG_STRING
        @json.string(value.as_string)
      when BinaryDataType::TAG_BOOL
        @json.bool(value.as_bool)
      when BinaryDataType::TAG_NULLABLE, BinaryDataType::TAG_DYNAMIC
        write_binary_value(value.child_at(0))
      else
        raise UnsupportedFormatError.new("Compact JSON row writer cannot serialize leaf #{value.type.name}")
      end
      nil
    end

    private def uint32_value(value : BinaryValue) : UInt32
      unless value.type.tag == BinaryDataType::TAG_UINT32 && value.byte_size == 4
        raise UnsupportedFormatError.new("Compact JSON row writer expected UInt32 leaf")
      end
      result = 0_u32
      4.times { |index| result |= value.byte_at(index).to_u32 << (index * 8) }
      result
    end

    private def write_var_uint(io : IO, value : UInt64) : Nil
      remaining = value
      while remaining >= 0x80_u64
        io.write_byte(((remaining & 0x7f_u64) | 0x80_u64).to_u8)
        remaining >>= 7
      end
      io.write_byte(remaining.to_u8)
      nil
    end
  end
end
