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

  # Scan-local append-only storage. Published intervals are never recycled.
  # Large requests get exact-sized owners and do not enlarge the active slab.
  class CompactColumnarIntSlab
    MAX_SLAB = 32768
    @slab : Array(Int32)
    @used : Int32
    @next_size : Int32

    def initialize(@pooled : Bool = true)
      @slab = [] of Int32
      @used = 0
      @next_size = 1024
    end

    def reserve(size : Int32) : CompactColumnarIntSpan
      raise ArgumentError.new("negative metadata extent") if size < 0
      if size == 0
        return CompactColumnarIntSpan.empty
      end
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
  end

  # Metadata and offsets use separate slabs so small schema records do not
  # fragment the larger, often similarly sized, offset tables.
  class CompactColumnarScanWorkspace
    def initialize(pooled : Bool = true)
      @metadata = CompactColumnarIntSlab.new(pooled)
      @offsets = CompactColumnarIntSlab.new(pooled)
    end

    def reserve(size : Int32) : CompactColumnarIntSpan
      @metadata.reserve(size)
    end

    def reserve_offsets(size : Int32) : CompactColumnarIntSpan
      @offsets.reserve(size)
    end
  end
end
