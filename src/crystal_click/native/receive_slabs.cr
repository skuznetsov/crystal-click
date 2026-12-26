module CrystalClick::Native
  # :nodoc:
  # Single-reader TCP/TLS input. Only the unfilled suffix of a slab may be
  # written. A view into a GC allocation keeps it alive independently of
  # the socket, its pool lease and every subsequent receive. No free list.
  class ReceiveSlabs < IO
    CAPACITY = 16 * 1024
    getter transport : IO

    @slab = Bytes.new(CAPACITY)
    @cursor = 0
    @filled = 0

    def initialize(@transport : IO)
    end

    def pending? : Bool
      @cursor < @filled
    end

    private def refill : Bool
      if @filled == CAPACITY
        # Callers consume the entire slab before rotating it.
        @slab = Bytes.new(CAPACITY)
        @cursor = @filled = 0
      end
      n = @transport.read(@slab + @filled)
      @filled += n
      n > 0
    end

    def read_byte : UInt8?
      return nil unless pending? || refill
      byte = @slab[@cursor]
      @cursor += 1
      byte
    end

    def read(slice : Bytes) : Int32
      return 0 if slice.empty?
      return 0 unless pending? || refill
      n = Math.min(slice.size, @filled - @cursor)
      slice[0, n].copy_from(@slab[@cursor, n])
      @cursor += n
      n
    end

    # For a contiguous lane, append fragmented reads to the same slab until
    # it is complete. If it would straddle slabs, copy only the prefix already
    # received, then receive the remainder directly into its final allocation.
    def take_bytes(size : Int32) : Bytes
      return Bytes.empty if size == 0
      if size <= CAPACITY - @cursor
        finish = @cursor + size
        while @filled < finish
          raise IO::EOFError.new unless refill
        end
        bytes = @slab[@cursor, size]
        @cursor = finish
        return bytes
      end
      bytes = Bytes.new(size)
      prefix = @filled - @cursor
      bytes[0, prefix].copy_from(@slab[@cursor, prefix]) if prefix > 0
      @cursor = @filled
      @transport.read_fully(bytes + prefix)
      bytes
    end

    def write(slice : Bytes) : Nil
      @transport.write(slice)
    end

    def flush : Nil
      @transport.flush
    end
  end
end
