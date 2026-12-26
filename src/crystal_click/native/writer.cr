module CrystalClick::Native
  # Writes successive standalone blocks to caller-owned IO. Schema and limit
  # failures leave the output untouched. A sink failure retires this writer.
  class Writer
    getter schema : Schema?
    @failed = false

    def initialize(@io : IO, @limits : Limits = Limits.new)
    end

    def write(batch : Batch) : Nil
      raise FormatError.new("Native writer failed earlier") if @failed
      preflight(batch)
      emit(batch)
      @schema ||= batch.schema
    end

    private def preflight(batch : Batch) : Nil
      if (schema = @schema) && schema != batch.schema
        raise FormatError.new("Native schema changed")
      end
      @limits.check_shape(batch.column_count, batch.row_count)
      budget = BlockBudget.new(@limits)
      budget.charge_bytes(count_size(batch.column_count) + count_size(batch.row_count))
      batch.each_column do |column|
        @limits.check_name(column.name.bytesize)
        budget.charge_bytes(count_size(column.name.bytesize) + column.name.bytesize)
        budget.charge_bytes(count_size(column.type_name.bytesize) + column.type_name.bytesize)
        case column.type
        when ColumnType::ArrayUInt8
          budget.charge_bytes(batch.row_count.to_i64 * 8)
          budget.charge_elements(column.value_count.to_u64)
        when ColumnType::NullableUInt8
          budget.charge_bytes(batch.row_count.to_i64)
        end
        budget.charge_bytes(column.value_count.to_i64)
      end
    end

    private def count_size(value : Int32) : Int64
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
      write_count(value.bytesize)
      @io.write(value.to_slice)
    end

    private def emit(batch : Batch) : Nil
      write_count(batch.column_count)
      write_count(batch.row_count)
      batch.each_column do |column|
        write_string(column.name)
        write_string(column.type_name)
        if offsets = column.offsets
          ArrayOffsets.write(@io, offsets)
        elsif flags = column.null_map
          @io.write(flags)
        end
        @io.write(column.values)
      end
    rescue ex
      @failed = true
      raise ex
    end
  end
end
