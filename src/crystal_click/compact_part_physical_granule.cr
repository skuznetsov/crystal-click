module CrystalClick
  # Detached selected granule with ordered physical callback shards.
  class CompactPartPhysicalGranule
    getter mark : Int32
    getter row_offset : UInt64
    getter row_count : UInt64

    @shards : Array(CompactPartPhysicalShard)

    def initialize(
      mark : Int32,
      row_offset : UInt64,
      row_count : UInt64,
      shards : Array(CompactPartPhysicalShard),
    )
      @mark = mark
      @row_offset = row_offset
      @row_count = row_count
      raise ArgumentError.new("granule mark must be nonnegative") if @mark < 0
      @shards = shards.map(&.detached_copy)
    end

    private def initialize(
      @mark : Int32,
      @row_offset : UInt64,
      @row_count : UInt64,
      shards : Array(CompactPartPhysicalShard),
      take_ownership : Bool,
    )
      raise ArgumentError.new("granule mark must be nonnegative") if @mark < 0
      @shards = take_ownership ? shards : shards.map(&.detached_copy)
    end

    # The private sparse capture transfers its fresh shard roster here. Public
    # construction keeps the established deep-detach behavior.
    protected def self.from_owned_shards(
      mark : Int32,
      row_offset : UInt64,
      row_count : UInt64,
      shards : Array(CompactPartPhysicalShard),
    ) : CompactPartPhysicalGranule
      new(mark, row_offset, row_count, shards, true)
    end

    def shards : Array(CompactPartPhysicalShard)
      @shards.map(&.detached_copy)
    end

    # Namespace-protected reader path for the authenticated assembly path.
    # The returned roster is independent, while shard owners stay borrowed
    # and may be retained internally by the framer coordinate context. Callers
    # must not mutate or expose shard owners or their stream names. Public
    # shards remains a deep detached snapshot.
    protected def shards_for_authenticated_reader : Array(CompactPartPhysicalShard)
      @shards.dup
    end

    # The nullable-array reader checks and consumes the ordered roster while
    # retaining the window. Neither the roster nor its names escape the read.
    protected def shard_view_for_authenticated_reader : Slice(CompactPartPhysicalShard)
      Slice(CompactPartPhysicalShard).new(@shards.to_unsafe, @shards.size, read_only: true)
    end

    def shard_count : Int32
      @shards.size
    end

    def shard_bytes_at(index : Int) : Bytes
      @shards[index].bytes
    end

    def retained_workspace_bytes : UInt64
      bytes = instance_sizeof(CompactPartPhysicalGranule).to_u64
      bytes = checked_add(bytes, instance_sizeof(Array(CompactPartPhysicalShard)).to_u64)
      bytes = checked_add(bytes,
        checked_multiply(@shards.size.to_u64, sizeof(Pointer(CompactPartPhysicalShard)).to_u64))
      @shards.each { |shard| bytes = checked_add(bytes, shard.retained_workspace_bytes) }
      bytes
    end

    # Exact roster-and-payload comparison that does not return a shard alias
    # from the authenticated window.
    def matches_shards?(shards : Array(CompactPartPhysicalShard)) : Bool
      return false unless shards.size == @shards.size
      @shards.each_with_index do |shard, index|
        return false unless shard.same_detached_value?(shards[index])
      end
      true
    end

    def detached_copy : CompactPartPhysicalGranule
      CompactPartPhysicalGranule.new(@mark, @row_offset, @row_count, @shards)
    end

    private def checked_add(left : UInt64, right : UInt64) : UInt64
      raise CorruptPartError.new("Compact granule workspace estimate overflows UInt64") if right > UInt64::MAX - left
      left + right
    end

    private def checked_multiply(left : UInt64, right : UInt64) : UInt64
      raise CorruptPartError.new("Compact granule workspace estimate overflows UInt64") if left > 0_u64 && right > UInt64::MAX // left
      left * right
    end
  end
end
