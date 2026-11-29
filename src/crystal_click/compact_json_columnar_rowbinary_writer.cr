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
    @string_json : JSON::Builder
    @encoded_keys : Array(Tuple(String, String)?)

    def initialize
      @json_io = IO::Memory.new
      @string_json = JSON::Builder.new(@json_io)
      @encoded_keys = [] of Tuple(String, String)?
    end

    # Build the complete JSON row before writing any RowBinary bytes. An
    # encoding error leaves the output untouched and recreates the builder so
    # it can be reused; a write-side IO error can leave a partial frame.
    def write_row(output : IO, id : UInt64, batch : CompactJsonColumnarBatch, row : Int) : Nil
      unless row >= 0 && row < batch.row_count
        raise CorruptPartError.new("Compact JSON row is outside its active batch window")
      end

      begin
        @json_io.clear
        fit_key_cache!(batch.column_count)
        @json_io << '{'
        wrote_field = false
        batch.column_count.times do |index|
          column = batch.column_at(index)
          if column.nullable_uint32_lane_active?
            values = column.nullable_uint32_values
            nulls = column.nullable_uint32_nulls
            unless values.size == batch.row_count && nulls.size == batch.row_count
              raise CorruptPartError.new("Compact JSON Nullable(UInt32) lane row count differs")
            end
            append_field_name(index, column.path, wrote_field)
            wrote_field = true
            case nulls[row]
            when 0_u8 then @json_io << values[row]
            when 1_u8 then @json_io << "null"
            else           raise CorruptPartError.new("Compact JSON Nullable(UInt32) null map is malformed")
            end
          else
            column.with_cell_at(row) do |cell|
              append_field_name(index, column.path, wrote_field)
              wrote_field = true
              write_cell(cell)
            end
          end
        end
        @json_io << '}'
      rescue ex : Exception
        @json_io.clear
        @string_json = JSON::Builder.new(@json_io)
        raise ex
      end

      output.write_bytes(id, IO::ByteFormat::LittleEndian)
      write_var_uint(output, @json_io.size.to_u64)
      output.write(@json_io.to_slice)
      nil
    end

    private def fit_key_cache!(column_count : Int) : Nil
      while @encoded_keys.size > column_count
        @encoded_keys.pop
      end
      while @encoded_keys.size < column_count
        @encoded_keys << nil
      end
      nil
    end

    private def encode_key(path : String) : Tuple(String, String)
      retained_path = String.new(path.to_slice)
      io = IO::Memory.new
      json = JSON::Builder.new(io)
      json.document { json.string(retained_path) }
      {retained_path, String.new(io.to_slice)}
    end

    private def append_field_name(index : Int, path : String, wrote_field : Bool) : Nil
      @json_io << ',' if wrote_field
      cached = @encoded_keys[index]
      if cached.nil? || cached[0] != path
        # Build the paired entry before assigning it so a failed encoding
        # cannot leave a key without its matching path identity.
        cached = encode_key(path)
        @encoded_keys[index] = cached
      end
      @json_io.write(cached[1].to_slice)
      @json_io << ':'
      nil
    end

    private def write_cell(cell : CompactJsonColumnarCell) : Nil
      if bytes = cell.borrowed_string_bytes?
        write_json_string(bytes)
      else
        if value = cell.uint32_value?
          @json_io << value
        elsif value = cell.int64_value?
          @json_io << value
        else
          case bool_value = cell.bool_value?
          when Bool
            @json_io << bool_value
          else
            write_binary_value(cell.materialize)
          end
        end
      end
      nil
    end

    private def write_binary_value(value : BinaryValue) : Nil
      if value.is_null?
        @json_io << "null"
        return nil
      end

      case value.type.tag
      when BinaryDataType::TAG_UINT32
        @json_io << uint32_value(value)
      when BinaryDataType::TAG_UINT64
        @json_io << value.as_uint64
      when BinaryDataType::TAG_INT64
        @json_io << value.as_int64
      when BinaryDataType::TAG_STRING
        write_json_string(value.as_string.to_slice)
      when BinaryDataType::TAG_BOOL
        @json_io << value.as_bool
      when BinaryDataType::TAG_NULLABLE, BinaryDataType::TAG_DYNAMIC
        write_binary_value(value.child_at(0))
      else
        raise UnsupportedFormatError.new("Compact JSON row writer cannot serialize leaf #{value.type.name}")
      end
      nil
    end

    private def write_json_string(bytes : Bytes) : Nil
      if string_needs_escape?(bytes)
        @string_json.document do
          @string_json.string { |escaped| escaped.write(bytes) }
        end
      else
        @json_io << '"'
        @json_io.write(bytes)
        @json_io << '"'
      end
      nil
    end

    private def string_needs_escape?(bytes : Bytes) : Bool
      bytes.each do |byte|
        return true if byte < 0x20_u8 || byte > 0x7e_u8 || byte == 0x22_u8 || byte == 0x5c_u8
      end
      false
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
