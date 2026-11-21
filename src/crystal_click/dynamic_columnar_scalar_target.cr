module CrystalClick
  # Output target for the exact columnar ordinary-String Dynamic lane and the
  # narrow mixed String/Int64 scalar profile. Preflight runs before lane slices
  # are allocated; mixed output starts only after all schedules and lane bytes
  # have been validated.
  # :nodoc:
  struct DynamicColumnarScalarTarget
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
      @output.validate_workspace!(active_string_workspace_bytes(row_count))
      nil
    end

    def emit(slices : Slice(Bytes), source_rows : Slice(Int32)) : Nil
      unless slices.size == source_rows.size
        raise CorruptPartError.new("columnar Dynamic String ranks do not match its borrowed lane")
      end
      workspace_bytes = active_string_workspace_bytes(slices.size.to_u64)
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

    # The mixed scalar path walks validated schedules twice instead of keeping
    # a row map for either lane, so its only count-derived scratch is the two
    # decoded lane slices.
    def preflight_mixed(string_count : UInt64, int64_count : UInt64) : UInt64
      workspace_bytes = active_mixed_workspace_bytes(string_count, int64_count)
      @output.validate_workspace!(workspace_bytes)
      workspace_bytes
    end

    def emit_string(row : Int, bytes : Bytes, workspace_bytes : UInt64) : Nil
      @output.append_column_cell!(
        @column,
        row,
        CompactJsonColumnarCell.borrowed_string(bytes),
        workspace_bytes,
      )
      nil
    end

    def emit_int64(row : Int, value : Int64, workspace_bytes : UInt64) : Nil
      @output.append_column_cell!(
        @column,
        row,
        CompactJsonColumnarCell.int64(value),
        workspace_bytes,
      )
      nil
    end

    private def active_string_workspace_bytes(row_count : UInt64) : UInt64
      slot_bytes = sizeof(Bytes).to_u64 + sizeof(Int32).to_u64
      checked_add(@live_rows_workspace, checked_multiply(row_count, slot_bytes))
    end

    private def active_mixed_workspace_bytes(string_count : UInt64, int64_count : UInt64) : UInt64
      string_bytes = checked_multiply(string_count, sizeof(Bytes).to_u64)
      int64_bytes = checked_multiply(int64_count, sizeof(Int64).to_u64)
      checked_add(@live_rows_workspace, checked_add(string_bytes, int64_bytes))
    end

    private def checked_add(left : UInt64, right : UInt64) : UInt64
      if right > UInt64::MAX - left
        raise CorruptPartError.new("columnar Dynamic scalar workspace overflows UInt64")
      end
      left + right
    end

    private def checked_multiply(left : UInt64, right : UInt64) : UInt64
      if left > 0_u64 && right > UInt64::MAX // left
        raise CorruptPartError.new("columnar Dynamic scalar workspace overflows UInt64")
      end
      left * right
    end
  end
end
