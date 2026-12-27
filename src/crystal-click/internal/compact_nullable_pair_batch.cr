module CrystalClick
  # A callback-scoped ordered window over the exact Compact nullable-pair
  # scan. The key slice borrows the worker's contiguous group slab and is valid
  # only through the callback. A copied payload Row retains its detached owner.
  struct CompactNullablePairBatch
    getter row_count : Int32
    getter keys : Slice(UInt64)
    getter part_index : Int32
    getter part_row_offset : UInt64
    getter source_row_offset : UInt64

    @marks : Array(CompactNullablePairScanMark)
    @group_row_offset : Int32

    protected def initialize(
      @marks : Array(CompactNullablePairScanMark),
      keys : Slice(UInt64),
      @group_row_offset : Int32,
      @row_count : Int32,
      @part_index : Int32,
      @part_row_offset : UInt64,
      @source_row_offset : UInt64,
    )
      @keys = Slice(UInt64).new(keys.to_unsafe, keys.size, read_only: true)
      unless @row_count == @keys.size && @row_count > 0 && @group_row_offset >= 0
        raise ArgumentError.new("nullable-pair batch key window is invalid")
      end
    end

    # Return the typed, immutable payload row at this batch-relative index.
    # The row retains the owning mark after this batch value is copied.
    def payload_at(index : Int) : CompactArrayNullableUInt64View::Row
      unless index >= 0 && index < @row_count
        raise IndexError.new("Compact nullable-pair batch row index is outside its view")
      end

      group_index = @group_row_offset + index.to_i32
      mark_start = 0_i32
      @marks.each do |mark|
        mark_end = mark_start + mark.row_count.to_i32
        if group_index < mark_end
          return mark.nullable_values.view(group_index - mark_start, 1)[0]
        end
        mark_start = mark_end
      end
      raise CorruptPartError.new("Compact nullable-pair batch lost a payload row")
    end

    # Yield each UInt64 key paired with the exact immutable nullable payload
    # row. Batches can cross up to four mark owners while their key slab stays
    # contiguous and borrowed through the callback.
    def each(&block : UInt64, CompactArrayNullableUInt64View::Row ->) : self
      remaining = @row_count
      group_index = @group_row_offset
      key_index = 0
      mark_start = 0_i32
      @marks.each do |mark|
        mark_rows = mark.row_count.to_i32
        mark_end = mark_start + mark_rows
        if group_index < mark_end && remaining > 0
          within_mark = group_index > mark_start ? group_index - mark_start : 0
          take = mark_rows - within_mark
          take = remaining if take > remaining
          mark.nullable_values.view(within_mark, take).each do |row|
            yield @keys[key_index], row
            key_index += 1
          end
          group_index += take
          remaining -= take
        end
        mark_start = mark_end
      end
      raise CorruptPartError.new("Compact nullable-pair batch omitted payload rows") unless remaining == 0
      self
    end
  end
end
