module CrystalClick
  # Retains the single detached byte owner for an exact coalesced nullable
  # array mark. Lane views never expose this mutable owner.
  class CompactArrayNullableUInt64LaneOwner
    def self.retain(payload : Bytes) : CompactArrayNullableUInt64LaneOwner
      new(payload)
    end

    private def initialize(@payload : Bytes)
    end
  end

  # Read-only views into one authenticated MRK4 Array(Nullable(UInt64)) mark.
  # The reference-only owner keeps every lane slice alive without retaining a
  # generic physical window and its shard/granule descriptor arrays.
  struct CompactArrayNullableUInt64Lanes
    getter owner : CompactArrayNullableUInt64LaneOwner
    getter column : String
    getter mark_index : Int32
    getter row_count : UInt64
    getter sizes : Bytes
    getter nulls : Bytes
    getter uint64_values : Bytes

    protected def self.from_owned_payload(
      column : String,
      mark_index : Int32,
      row_count : UInt64,
      payload : Bytes,
      sizes_offset : Int64,
      sizes_size : Int64,
      nulls_offset : Int64,
      nulls_size : Int64,
      values_offset : Int64,
      values_size : Int64,
    ) : CompactArrayNullableUInt64Lanes
      owner = CompactArrayNullableUInt64LaneOwner.retain(payload)
      new(
        owner,
        String.new(column.to_slice),
        mark_index,
        row_count,
        readonly_slice(payload, sizes_offset, sizes_size),
        readonly_slice(payload, nulls_offset, nulls_size),
        readonly_slice(payload, values_offset, values_size),
      )
    end

    private def self.readonly_slice(payload : Bytes, offset : Int64, size : Int64) : Bytes
      if offset < 0 || size < 0 || offset > payload.size.to_i64 ||
         size > payload.size.to_i64 - offset
        raise CorruptPartError.new("Compact nullable-array lane exceeds its coalesced payload")
      end
      if payload.empty?
        Bytes.new(0, read_only: true)
      else
        Bytes.new(payload.to_unsafe + offset.to_i, size.to_i, read_only: true)
      end
    end

    private def initialize(
      @owner : CompactArrayNullableUInt64LaneOwner,
      @column : String,
      @mark_index : Int32,
      @row_count : UInt64,
      @sizes : Bytes,
      @nulls : Bytes,
      @uint64_values : Bytes,
    )
      unless @sizes.read_only? && @nulls.read_only? && @uint64_values.read_only?
        raise ArgumentError.new("authenticated nullable-array lanes must be read-only")
      end
    end
  end
end
