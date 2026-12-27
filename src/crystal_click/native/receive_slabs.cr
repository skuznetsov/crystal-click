module CrystalClick::Native
  # :nodoc:
  # Single-reader TCP/TLS input. Only bytes that have never been published
  # may be overwritten. A view keeps its GC allocation alive independently
  # of the socket, its pool lease and every subsequent receive. No free list.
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

    private def refill(limit : Int32 = CAPACITY) : Bool
      if @filled == CAPACITY
        # Callers consume the entire slab before rotating it.
        @slab = Bytes.new(CAPACITY)
        @cursor = @filled = 0
      end
      window = @slab + @filled
      window = window[0, limit] if window.size > limit
      n = @transport.read(window)
      @filled += n
      n > 0
    end

    # A prediction only bounds one transport read. The normal decoder
    # handles short reads, a different header and the actual lane size.
    def prefetch_at_most(size : Int32) : Nil
      raise IO::EOFError.new unless pending? || refill(size)
    end

    # The decoder can consume a run without reading ahead. It may only
    # publish complete slots inside this window and must not perform IO
    # until it returns the new cursor.
    def consume_buffered(& : Bytes, Int32, Int32 -> Int32) : Nil
      finish = yield @slab, @cursor, @filled
      raise IndexError.new unless @cursor <= finish <= @filled
      @cursor = finish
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
      buffer, start = take_region(size)
      buffer[start, size]
    end

    # Return the actual allocation and position for the compact string index.
    # The index only publishes the admitted interval, never the unused tail.
    def take_region(size : Int32) : Tuple(Bytes, Int32)
      if size <= CAPACITY - @cursor
        finish = @cursor + size
        while @filled < finish
          raise IO::EOFError.new unless refill
        end
        start = @cursor
        @cursor = finish
        return {@slab, start}
      end
      bytes = Bytes.new(size)
      prefix = @filled - @cursor
      bytes[0, prefix].copy_from(@slab[@cursor, prefix]) if prefix > 0
      # The prefix was copied, never published from this slab. Reclaim
      # just that suffix. All earlier borrowed intervals remain untouched.
      # Rotate on small straddling slots. Reusing a tiny remainder for
      # every next prefix can otherwise force a transport read per slot.
      if size > CAPACITY
        @filled = @cursor
      else
        @cursor = @filled
      end
      @transport.read_fully(bytes + prefix)
      {bytes, 0}
    end

    def write(slice : Bytes) : Nil
      @transport.write(slice)
    end

    def flush : Nil
      @transport.flush
    end
  end
end
