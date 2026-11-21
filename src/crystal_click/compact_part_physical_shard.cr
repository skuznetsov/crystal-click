module CrystalClick
  # One detached logical interval belonging to a physical Compact mark slot.
  class CompactPartPhysicalShard
    getter slot_index : Int32
    getter stream_name : String?
    getter logical_start : Int64
    getter logical_end : Int64

    @bytes : Bytes

    def initialize(
      slot_index : Int32,
      stream_name : String?,
      logical_start : Int64,
      logical_end : Int64,
      bytes : Bytes,
    )
      initialize(slot_index, stream_name, logical_start, logical_end, bytes, false)
    end

    private def initialize(
      @slot_index : Int32,
      stream_name : String?,
      @logical_start : Int64,
      @logical_end : Int64,
      bytes : Bytes,
      take_ownership : Bool,
    )
      raise ArgumentError.new("physical shard slot index must be nonnegative") if @slot_index < 0
      if @logical_start < 0 || @logical_end < @logical_start
        raise ArgumentError.new("physical shard interval is invalid")
      end
      @stream_name = stream_name.try { |name| String.new(name.to_slice) }
      expected_size = @logical_end - @logical_start
      unless expected_size == bytes.size.to_i64
        raise CorruptPartError.new("Compact shard byte count differs from its logical interval")
      end
      @bytes = take_ownership ? bytes : bytes.dup
    end

    # The selected-range reader transfers a fresh read_ranges result into its
    # private authenticated sparse capture. Public construction always copies.
    protected def self.from_owned_bytes(
      slot_index : Int32,
      stream_name : String?,
      logical_start : Int64,
      logical_end : Int64,
      bytes : Bytes,
    ) : CompactPartPhysicalShard
      new(slot_index, stream_name, logical_start, logical_end, bytes, true)
    end

    # Bytes are mutable in Crystal, so callers receive an owned snapshot.
    def bytes : Bytes
      @bytes.dup
    end

    # Borrowed only by the internal framer/cursor path after sparse-capture
    # authentication. Do not return this slice from a public API.
    protected def bytes_for_authenticated_reader : Bytes
      @bytes
    end

    # Non-copying read-only byte access for authenticated provenance checks.
    def byte_at(index : Int) : UInt8
      @bytes[index]
    end

    def matches_bytes?(other : Bytes) : Bool
      return false unless other.size == @bytes.size
      other.each_with_index do |byte, index|
        return false unless byte == @bytes[index]
      end
      true
    end

    # Compares two detached shard owners without exposing either mutable
    # payload buffer. A physical window uses this to admit only the exact
    # bytes and coordinates captured by its authenticated read.
    def same_detached_value?(other : CompactPartPhysicalShard) : Bool
      @slot_index == other.@slot_index &&
        @stream_name == other.@stream_name &&
        @logical_start == other.@logical_start &&
        @logical_end == other.@logical_end &&
        @bytes == other.@bytes
    end

    # Compares an in-bounds window without exposing a mutable view of the
    # authenticated detached bytes. UInt8 Slice equality uses memcmp.
    def matches_bytes_at?(offset : Int, other : Bytes) : Bool
      return false if offset < 0 || offset > @bytes.size
      return false if other.size > @bytes.size - offset

      @bytes[offset, other.size] == other
    end

    # Logical retained-owner census for this detached shard. It counts the
    # shard object and its copied byte/name storage by logical size, not
    # allocator capacity or RSS; callers must not obtain copies through the
    # public snapshot getters to calculate it.
    def retained_workspace_bytes : UInt64
      bytes = instance_sizeof(CompactPartPhysicalShard).to_u64
      bytes = checked_add(bytes, @bytes.size.to_u64)
      if name = @stream_name
        bytes = checked_add(bytes, instance_sizeof(String).to_u64)
        bytes = checked_add(bytes, name.bytesize.to_u64)
        bytes = checked_add(bytes, 1_u64)
      end
      bytes
    end

    def detached_copy : CompactPartPhysicalShard
      CompactPartPhysicalShard.new(
        @slot_index,
        @stream_name,
        @logical_start,
        @logical_end,
        @bytes
      )
    end

    private def checked_add(left : UInt64, right : UInt64) : UInt64
      if right > UInt64::MAX - left
        raise CorruptPartError.new("Compact shard workspace estimate overflows UInt64")
      end
      left + right
    end
  end
end
