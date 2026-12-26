module CrystalClick::Native
  # Writes successive standalone blocks to caller-owned IO. Schema and limit
  # failures leave the output untouched. A sink failure retires this writer.
  class Writer
    # The schema established by the first successful write, or nil before it.
    getter schema : Schema?
    @failed = false

    # Bind caller-owned output. The byte limit here applies to encoded bytes.
    def initialize(@io : IO, @limits : Limits = Limits.new)
    end

    # Append a complete block after schema and wire-limit preflight. A sink
    # failure may leave a prefix visible and retires this writer.
    def write(batch : Batch) : Nil
      write_packet_block(batch, custom_serialization: false)
    end

    # :nodoc:
    # The packet header at 54459 declares default serialization per column.
    def write_packet_block(batch : Batch, *, custom_serialization : Bool) : Nil
      raise FormatError.new("Native writer failed earlier") if @failed
      if (schema = @schema) && schema != batch.schema
        raise FormatError.new("Native schema changed")
      end
      self.class.block_bytes(batch, @limits, custom_serialization)
      emit(batch, custom_serialization)
      @schema ||= batch.schema
    end

    # :nodoc:
    def self.block_bytes(batch : Batch, limits : Limits, custom_serialization : Bool = false) : Int64
      limits.check_shape(batch.column_count, batch.row_count)
      budget = BlockBudget.new(limits)
      budget.charge_bytes(count_size(batch.column_count) + count_size(batch.row_count))
      batch.each_column do |column|
        limits.check_name(column.name.bytesize)
        budget.charge_bytes(count_size(column.name.bytesize) + column.name.bytesize)
        budget.charge_bytes(count_size(column.type_name.bytesize) + column.type_name.bytesize)
        budget.charge_elements(column.value_count.to_u64) if column.type.offsets?
        budget.charge_bytes(1) if custom_serialization
        budget.charge_bytes(column.payload_bytes)
      end
      limits.max_block_bytes - budget.remaining_bytes
    end

    private def self.count_size(value : Int32) : Int64
      size = 1_i64
      while value >= 128
        size += 1
        value >>= 7
      end
      size
    end

    private def write_count(value : Int32) : Nil
      while value >= 128
        @io.write_byte(((value & 0x7f) | 0x80).to_u8)
        value >>= 7
      end
      @io.write_byte(value.to_u8)
    end

    private def write_string(value : String) : Nil
      write_bytes(value.to_slice)
    end

    private def write_bytes(value : Bytes) : Nil
      write_count(value.size)
      @io.write(value)
    end

    private def emit(batch : Batch, custom_serialization : Bool) : Nil
      write_count(batch.column_count)
      write_count(batch.row_count)
      batch.each_column do |column|
        write_string(column.name)
        write_string(column.type_name)
        @io.write_byte(0_u8) if custom_serialization
        if offsets = column.@offsets
          if offsets.is_a?(Column::WireOffsets)
            bytes = offsets.bytes
            @io.write(Bytes.new(bytes.to_unsafe, bytes.size, read_only: true))
          else
            ArrayOffsets.write(@io, offsets)
          end
        elsif flags = column.null_map_view
          @io.write(flags)
        end
        if column.type.map?
          column.value_count.times { |i| write_bytes(column.key_view(i)) }
        end
        if column.type.width == 0
          column.value_count.times { |i| write_bytes(column.string_view(i)) }
        end
        @io.write(column.values_view)
      end
    rescue ex
      @failed = true
      raise ex
    end
  end
end
