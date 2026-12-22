require "./compact_columnar_reusable_bytes"
require "./compact_columnar_lane_roster"

module CrystalClick
  # A retained, disjoint interval in an integer slab. The owner is explicit so
  # a detached mark remains valid after the scan workspace advances or dies.
  struct CompactColumnarIntSpan
    EMPTY_OWNER = [] of Int32

    getter size : Int32

    def self.empty : CompactColumnarIntSpan
      new(EMPTY_OWNER, 0_i32, 0_i32)
    end

    def initialize(@owner : Array(Int32), @start : Int32, @size : Int32)
    end

    def [](index : Int) : Int32
      raise IndexError.new unless index >= 0 && index < @size
      @owner[@start + index]
    end

    def []=(index : Int, value : Int32) : Int32
      raise IndexError.new unless index >= 0 && index < @size
      @owner[@start + index] = value
    end

    def subspan(start : Int32, size : Int32) : CompactColumnarIntSpan
      raise IndexError.new unless start >= 0 && size >= 0 && start <= @size && size <= @size - start
      return CompactColumnarIntSpan.empty if size == 0
      CompactColumnarIntSpan.new(@owner, @start + start, size)
    end
  end

  # Append-only within a scan. Only opaque scoped scans may reuse the
  # storage after the callback. Published mark intervals stay detached.
  class CompactColumnarIntSlab
    MAX_SLAB          =     32768
    MAX_RETAINED_INTS = 1_048_576
    @slab : Array(Int32)
    @used : Int32
    @next_size : Int32

    def initialize(@pooled : Bool = true, @reusable : Bool = false)
      @blocks = @reusable ? ([] of Array(Int32)) : nil
      @block_index = 0
      @retained = 0
      @slab = [] of Int32
      @used = 0
      @next_size = 1024
    end

    # Only the private scoped reader may reset slabs. No published view
    # may outlive that scope.
    protected def reset! : Nil
      @used = 0
      @block_index = 0
    end

    def reserve(size : Int32) : CompactColumnarIntSpan
      raise ArgumentError.new("negative metadata extent") if size < 0
      if size == 0
        return CompactColumnarIntSpan.empty
      end
      return reserve_reusable(size) if @reusable
      if !@pooled || size > MAX_SLAB
        return CompactColumnarIntSpan.new(Array(Int32).new(size, 0_i32), 0_i32, size)
      end
      if size > @slab.size - @used
        capacity = Math.max(size, @next_size)
        if size >= 1024
          capacity = Math.max(capacity, Math.min(MAX_SLAB, size.to_i64 * 2).to_i32)
        end
        @slab = Array(Int32).new(capacity, 0_i32)
        @used = 0
        @next_size = size >= 1024 ? capacity : Math.min(MAX_SLAB, @next_size * 2)
      end
      span = CompactColumnarIntSpan.new(@slab, @used, size)
      @used += size
      span
    end

    # Scoped scans may recycle blocks after all their views have expired.
    # Requests beyond the retention bound keep their own exact owner.
    private def reserve_reusable(size : Int32) : CompactColumnarIntSpan
      if size > MAX_RETAINED_INTS
        return CompactColumnarIntSpan.new(Array(Int32).new(size, 0_i32), 0_i32, size)
      end
      blocks = @blocks.not_nil!
      while @block_index < blocks.size
        block = blocks[@block_index]
        if size <= block.size - @used
          span = CompactColumnarIntSpan.new(block, @used, size)
          @used += size
          return span
        end
        @block_index += 1
        @used = 0
      end
      capacity = Math.max(1024, size)
      if capacity <= MAX_RETAINED_INTS - @retained
        block = Array(Int32).new(capacity, 0_i32)
        blocks << block
        @retained += capacity
        @used = size
        return CompactColumnarIntSpan.new(block, 0_i32, size)
      end
      CompactColumnarIntSpan.new(Array(Int32).new(size, 0_i32), 0_i32, size)
    end
  end

  # Metadata and offsets use separate slabs so small schema records do not
  # fragment the larger, often similarly sized, offset tables.
  class CompactColumnarScanWorkspace
    MAX_RETAINED_MARKS =   4096
    MAX_RETAINED_LANES = 65_536

    getter? reusable : Bool

    def initialize(pooled : Bool = true, reusable : Bool = false)
      @metadata = CompactColumnarIntSlab.new(pooled, reusable)
      @offsets = CompactColumnarIntSlab.new(pooled, reusable)
      @lane_rosters = reusable ? ([] of CompactColumnarLaneRoster) : nil
      @lane_index = 0
      @retained_lane_slots = 0
      @reusable = reusable
    end

    protected def reset! : Nil
      release_lanes!
      @metadata.reset!
      @offsets.reset!
      nil
    end

    # Only scoped scans may recycle these arrays. Release every payload
    # reference even if decoding or the consumer fails.
    protected def reserve_lanes(size : Int32) : CompactColumnarLaneRoster
      return CompactColumnarLaneRoster.new(size) unless @reusable
      rosters = @lane_rosters.not_nil!
      if roster = rosters[@lane_index]?
        if roster.lanes.size == size
          @lane_index += 1
          return roster
        end
      end
      roster = CompactColumnarLaneRoster.new(size)
      if @lane_index == rosters.size && rosters.size < MAX_RETAINED_MARKS && size <= MAX_RETAINED_LANES - @retained_lane_slots
        rosters << roster
        @retained_lane_slots += size
        @lane_index += 1
      end
      roster
    end

    protected def release_lanes! : Nil
      @lane_index.times do |index|
        @lane_rosters.not_nil![index].release!
      end
      @lane_index = 0
      nil
    end

    def reserve(size : Int32) : CompactColumnarIntSpan
      @metadata.reserve(size)
    end

    def reserve_offsets(size : Int32) : CompactColumnarIntSpan
      @offsets.reserve(size)
    end
  end
end
