module CrystalClick
  module WidePartWriter
    # Validates staged String and Nullable(String) payloads while receiving
    # private writer helpers through synchronous callbacks.
    private class StagedTypedStringPartValidator
      def self.validate_scalar(
        stage : String,
        key_name : String,
        value_name : String,
        keys : Slice(UInt64),
        values : Slice(String),
        rows_per_mark : Int32,
        checked_mark_count : Proc(Int32, Int32, Int32),
        & : Int32 -> Bool
      ) : Nil
        checksums = PartChecksums.open(stage)
        checksums.entries.each_key do |name|
          checksums.validate_selected_entries(stage, name)
        end

        mark_count = checked_mark_count.call(keys.size, rows_per_mark)
        unless yield mark_count
          validate_serial(stage, key_name, value_name, keys, values, rows_per_mark, mark_count)
        end

        index = PrimaryKeyIndex.open(stage, mark_count, checksums)
        expected_index = Array(UInt64).new(mark_count + 1)
        row = 0
        while row < keys.size
          expected_index << keys[row]
          row += rows_per_mark
        end
        expected_index << keys.last
        raise CorruptPartError.new("staged primary index differs from input") unless index.keys == expected_index
        nil
      end

      private def self.validate_serial(stage, key_name, value_name, keys, values, rows_per_mark, mark_count) : Nil
        key_part = WidePart.open(stage, key_name)
        value_part = WidePart.open_typed(stage, value_name)
        raise CorruptPartError.new("staged key row count does not match") unless key_part.row_count == keys.size.to_u64
        raise CorruptPartError.new("staged String row count does not match") unless value_part.row_count == values.size.to_u64
        raise CorruptPartError.new("staged String column type does not match") unless value_part.column_type == "String"

        expected_mark_rows = Array(UInt64).new(mark_count)
        start = 0
        if value_part.sized_string?
          # Read the staged files independently of the encoder. Borrow the
          # decoded keys only for this mark, including the short last mark.
          key_part.each_packed_string_pair_slices(key_name, value_part, value_name, WidePart::MAX_STRING_RANGE_BYTES) do |decoded_keys, packed, mark_index|
            rows = {rows_per_mark, keys.size - start}.min
            raise CorruptPartError.new("staged String marks do not match") unless rows > 0
            raise CorruptPartError.new("staged String marks do not match") unless mark_index == expected_mark_rows.size
            unless decoded_keys.size == rows && packed.size == rows
              raise CorruptPartError.new("staged String marks do not match")
            end
            expected_mark_rows << rows.to_u64
            unless decoded_keys.to_unsafe_bytes == keys[start, rows].to_unsafe_bytes
              raise CorruptPartError.new("staged String stream readback differs from input")
            end
            unless packed.matches_input?(values[start, rows])
              raise CorruptPartError.new("staged String stream readback differs from input")
            end
            start += rows
          end
          raise CorruptPartError.new("staged String row count does not match") unless start == keys.size
        else
          while start < keys.size
            rows = {rows_per_mark, keys.size - start}.min
            expected_mark_rows << rows.to_u64
            mark_index = expected_mark_rows.size - 1
            expected_keys = key_part.read_uint64_mark_range(key_name, mark_index, 1)
            expected_values = value_part.read_string_mark_range(value_name, mark_index, 1)
            rows.times do |offset|
              unless expected_keys[offset] == keys[start + offset] && expected_values[offset] == values[start + offset]
                raise CorruptPartError.new("staged String stream readback differs from input")
              end
            end
            start += rows
          end
        end
        raise CorruptPartError.new("staged key marks do not match") unless key_part.mark_row_counts == expected_mark_rows
        raise CorruptPartError.new("staged String marks do not match") unless value_part.mark_row_counts == expected_mark_rows
      end

      def self.validate_keys(stage, key_name, keys, rows) : Nil
        key_part = WidePart.open(stage, key_name)
        raise CorruptPartError.new("staged key row count does not match") unless key_part.row_count == keys.size.to_u64
        raise CorruptPartError.new("staged key marks do not match") unless key_part.mark_row_counts == rows
        start = 0
        seen = 0
        key_part.each_packed_uint64_mark(key_name) do |decoded, index|
          unless index == seen && index < rows.size && decoded.size.to_u64 == rows[index]
            raise CorruptPartError.new("staged String marks do not match")
          end
          unless decoded.to_unsafe_bytes == keys[start, decoded.size].to_unsafe_bytes
            raise CorruptPartError.new("staged String stream readback differs from input")
          end
          start += decoded.size
          seen += 1
        end
        raise CorruptPartError.new("staged key marks do not match") unless seen == rows.size && start == keys.size
      end

      def self.validate_values(stage, value_name, values, rows) : Nil
        value_part = WidePart.open_typed(stage, value_name)
        raise CorruptPartError.new("staged String row count does not match") unless value_part.row_count == values.size.to_u64
        raise CorruptPartError.new("staged String column type does not match") unless value_part.column_type == "String"
        raise CorruptPartError.new("staged String marks do not match") unless value_part.mark_row_counts == rows
        start = 0
        seen = 0
        # This writer always emits a length stream. Do not reinterpret a
        # damaged stage as inline-length Strings.
        raise CorruptPartError.new("missing staged String sizes") unless value_part.sized_string?
        value_part.each_packed_string_mark(value_name, WidePart::MAX_STRING_RANGE_BYTES) do |packed, index|
          unless index == seen && index < rows.size && packed.size.to_u64 == rows[index]
            raise CorruptPartError.new("staged String marks do not match")
          end
          unless packed.matches_input?(values[start, packed.size])
            raise CorruptPartError.new("staged String stream readback differs from input")
          end
          start += packed.size
          seen += 1
        end
        raise CorruptPartError.new("staged String row count does not match") unless seen == rows.size && start == values.size
      end

      def self.validate_nullable(
        stage : String,
        key_name : String,
        value_name : String,
        keys : Slice(UInt64),
        values : Slice(String?),
        rows_per_mark : Int32,
        checked_mark_count : Proc(Int32, Int32, Int32),
        validate_primary_index : Proc(String, PartChecksums, Slice(UInt64), Int32, Int32, Nil),
      ) : Nil
        checksums = PartChecksums.open(stage)
        checksums.entries.each_key { |name| checksums.validate_selected_entries(stage, name) }

        mark_count = checked_mark_count.call(keys.size, rows_per_mark)
        key_part = WidePart.open(stage, key_name)
        value_part = WidePart.open_typed(stage, value_name)
        raise CorruptPartError.new("staged key row count does not match") unless key_part.row_count == keys.size.to_u64
        raise CorruptPartError.new("staged Nullable(String) row count does not match") unless value_part.row_count == values.size.to_u64
        raise CorruptPartError.new("staged Nullable(String) type does not match") unless value_part.column_type == "Nullable(String)"

        expected_mark_rows = Array(UInt64).new(mark_count)
        start = 0
        while start < keys.size
          rows = {rows_per_mark, keys.size - start}.min
          mark_index = expected_mark_rows.size
          expected_mark_rows << rows.to_u64
          expected_keys = key_part.read_uint64_mark_range(key_name, mark_index, 1)
          expected_values = value_part.read_nullable_string_mark_range(value_name, mark_index, 1)
          rows.times do |offset|
            unless expected_keys[offset] == keys[start + offset] && expected_values[offset] == values[start + offset]
              raise CorruptPartError.new("staged Nullable(String) stream readback differs from input")
            end
          end
          start += rows
        end
        raise CorruptPartError.new("staged key marks do not match") unless key_part.mark_row_counts == expected_mark_rows
        raise CorruptPartError.new("staged Nullable(String) marks do not match") unless value_part.mark_row_counts == expected_mark_rows

        validate_primary_index.call(stage, checksums, keys, rows_per_mark, mark_count)
        nil
      end
    end
  end
end
