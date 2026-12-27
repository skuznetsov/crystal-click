module CrystalClick
  # Private scan storage. Blocks are never reused while any mark from the
  # current scan can be observed. Large requests bypass the retained pool.
  class CompactColumnarReusableBytes
    MAX_RETAINED = 4 * 1024 * 1024
    BLOCK_SIZE   = 64 * 1024

    def initialize
      @blocks = [] of Bytes
      @block_index = 0
      @used = 0
      @retained = 0
    end

    protected def reset! : Nil
      @block_index = 0
      @used = 0
      nil
    end

    protected def reserve(size : Int32) : Bytes
      raise ArgumentError.new("negative Compact slab extent") if size < 0
      return Bytes.new(0) if size == 0
      return Bytes.new(size) if size > MAX_RETAINED
      while @block_index < @blocks.size
        block = @blocks[@block_index]
        if size <= block.size - @used
          result = block[@used, size]
          @used += size
          return result
        end
        @block_index += 1
        @used = 0
      end
      capacity = Math.max(BLOCK_SIZE, size)
      if capacity <= MAX_RETAINED - @retained
        block = Bytes.new(capacity)
        @blocks << block
        @retained += capacity
        @used = size
        return block[0, size]
      end
      Bytes.new(size)
    end
  end
end
