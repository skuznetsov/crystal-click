module CrystalClick
  # Immutable row view over one exact Array(Nullable(UInt64)) mark. Copying a
  # view or row keeps the mark, authenticated lane owner, and any lazy legacy
  # cache alive independently of the callback batch.
  struct CompactArrayNullableUInt64View
    # Immutable values for one selected row. Iteration decodes each UInt64 from
    # its little-endian byte range and never exposes the borrowed lane itself.
    struct Row
      private ROW_BINARY_CHUNK_ITEMS =  32
      private ROW_BINARY_CHUNK_BYTES = 288 # 32 nullable markers plus 32 UInt64 payloads

      @owner : CompactArrayNullableUInt64Mark
      @first_element_index : UInt32
      @element_count : UInt32

      def initialize(
        @owner : CompactArrayNullableUInt64Mark,
        @first_element_index : UInt32,
        @element_count : UInt32,
      )
      end

      def size : Int32
        @element_count.to_i32
      end

      def [](index : Int) : UInt64?
        unless index >= 0 && index < @element_count
          raise IndexError.new("Compact Array(Nullable(UInt64)) row index is outside its view")
        end
        @owner.value_at(@first_element_index + index.to_u32)
      end

      def each(&block : UInt64? ->) : self
        # Keep the original checked count conversion before owner access. Public
        # Row.new accepts every UInt32 count, including values that do not fit
        # the Int32 iteration domain.
        count = @element_count.to_i32
        return self if count == 0

        owner = @owner
        if lanes = owner.row_lanes_if_valid(@first_element_index, @element_count)
          nulls_pointer = lanes[0].to_unsafe + @first_element_index.to_i
          values_pointer = lanes[1].to_unsafe + (@first_element_index.to_u64 * sizeof(UInt64).to_u64).to_i
          count.times do
            value = if nulls_pointer.value == 1_u8
                      nil
                    else
                      bytes = Slice.new(values_pointer, sizeof(UInt64), read_only: true)
                      IO::ByteFormat::LittleEndian.decode(UInt64, bytes)
                    end
            yield value
            nulls_pointer += 1
            values_pointer += sizeof(UInt64)
          end
        else
          # Preserve value_at's original per-item bounds check for manually
          # constructed invalid rows, including valid-prefix yields.
          count.times do |index|
            yield owner.value_at(@first_element_index + index.to_u32)
          end
        end
        self
      end

      def to_a : Array(UInt64?)
        values = Array(UInt64?).new(@element_count.to_i32)
        each { |value| values << value }
        values
      end

      # Emit one RowBinary Array(Nullable(UInt64)) value directly from the
      # immutable lanes. Manually constructed invalid rows retain `each`'s
      # checked prefix behavior after the outer array length has been written.
      def write_row_binary(output : IO) : Nil
        count = @element_count.to_i32
        write_array_length(output, count.to_u64)
        return nil if count == 0

        owner = @owner
        if lanes = owner.row_lanes_if_valid(@first_element_index, @element_count)
          null_pointer = lanes[0].to_unsafe + @first_element_index.to_i
          value_pointer = lanes[1].to_unsafe +
                          (@first_element_index.to_u64 * sizeof(UInt64).to_u64).to_i
          packed = uninitialized UInt8[ROW_BINARY_CHUNK_BYTES]
          packed_pointer = packed.to_unsafe
          packed_bytes = 0_i32
          packed_items = 0_i32
          count.times do
            null_flag = null_pointer.value
            packed[packed_bytes] = null_flag
            packed_bytes += 1
            if null_flag == 0_u8
              Bytes.new(value_pointer, sizeof(UInt64), read_only: true)
                .copy_to(packed_pointer + packed_bytes, sizeof(UInt64))
              packed_bytes += sizeof(UInt64)
            end
            packed_items += 1
            if packed_items == ROW_BINARY_CHUNK_ITEMS
              output.write(Bytes.new(packed_pointer, packed_bytes, read_only: true))
              packed_bytes = 0
              packed_items = 0
            end
            null_pointer += 1
            value_pointer += sizeof(UInt64)
          end
          output.write(Bytes.new(packed_pointer, packed_bytes, read_only: true)) if packed_bytes > 0
        else
          each do |value|
            if value.nil?
              output.write_byte(1_u8)
            else
              output.write_byte(0_u8)
              output.write_bytes(value.not_nil!, IO::ByteFormat::LittleEndian)
            end
          end
        end
        nil
      end

      private def write_array_length(output : IO, value : UInt64) : Nil
        remaining = value
        while remaining >= 0x80_u64
          output.write_byte((remaining & 0x7f_u64).to_u8 | 0x80_u8)
          remaining >>= 7
        end
        output.write_byte(remaining.to_u8)
        nil
      end
    end

    @owner : CompactArrayNullableUInt64Mark
    @first_row_index : Int32
    @row_count : Int32

    def initialize(
      @owner : CompactArrayNullableUInt64Mark,
      @first_row_index : Int32,
      @row_count : Int32,
    )
    end

    def size : Int32
      @row_count
    end

    def [](index : Int) : Row
      unless index >= 0 && index < @row_count
        raise IndexError.new("Compact Array(Nullable(UInt64)) row index is outside its view")
      end
      row_index = @first_row_index + index
      offsets = @owner.row_offsets
      first = offsets[row_index]
      limit = offsets[row_index + 1]
      Row.new(@owner, first, limit - first)
    end

    def each(&block : Row ->) : self
      @row_count.times do |row_index|
        yield self.[](row_index)
      end
      self
    end

    # :nodoc:
    # Exact legacy mutable rows are shared by mark and by both legacy batch
    # accessors; obtaining this slice is the sole materialization boundary.
    def legacy_rows_slice : Slice(Array(UInt64?))
      @owner.legacy_rows_slice(@first_row_index, @row_count)
    end
  end
end
