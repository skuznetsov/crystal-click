module CrystalClick
  # Two-phase target for the exact columnar ordinary-String Dynamic lane.
  # The preflight runs before count-derived slices are allocated; output runs
  # only after all selected schedules and lane bytes have been validated.
  # :nodoc:
  struct DynamicColumnarStringTarget
    @output : CompactJsonColumnarBatch
    @column : CompactJsonColumnarColumn
    @live_rows_workspace : UInt64

    def initialize(
      @output : CompactJsonColumnarBatch,
      @column : CompactJsonColumnarColumn,
      @live_rows_workspace : UInt64,
    )
    end

    def preflight(row_count : UInt64) : Nil
      @output.validate_workspace!(active_workspace_bytes(row_count))
      nil
    end

    def emit(slices : Slice(Bytes), source_rows : Slice(Int32)) : Nil
      unless slices.size == source_rows.size
        raise CorruptPartError.new("columnar Dynamic String ranks do not match its borrowed lane")
      end
      workspace_bytes = active_workspace_bytes(slices.size.to_u64)
      slices.size.times do |rank|
        @output.append_column_cell!(
          @column,
          source_rows[rank],
          CompactJsonColumnarCell.borrowed_string(slices[rank]),
          workspace_bytes,
        )
      end
      nil
    end

    private def active_workspace_bytes(row_count : UInt64) : UInt64
      slot_bytes = sizeof(Bytes).to_u64 + sizeof(Int32).to_u64
      checked_add(@live_rows_workspace, checked_multiply(row_count, slot_bytes))
    end

    private def checked_add(left : UInt64, right : UInt64) : UInt64
      if right > UInt64::MAX - left
        raise CorruptPartError.new("columnar Dynamic String workspace overflows UInt64")
      end
      left + right
    end

    private def checked_multiply(left : UInt64, right : UInt64) : UInt64
      if left > 0_u64 && right > UInt64::MAX // left
        raise CorruptPartError.new("columnar Dynamic String workspace overflows UInt64")
      end
      left * right
    end
  end
end
