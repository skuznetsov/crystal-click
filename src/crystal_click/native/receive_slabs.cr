module CrystalClick::Native
  # :nodoc:
  # Single-reader TCP/TLS input. Published intervals stay immutable until
  # the last interior slice dies, independently of the socket and its lease.
  class ReceiveSlabs < IO
    CAPACITY = 16 * 1024
    # Keep every end offset in a string window representable by UInt16.
    STRING_WINDOW = UInt16::MAX.to_i
    # Direct lanes for 8,192 or 65,536 64-bit values. Never round up a request.
    private LANE_SIZE = 64 * 1024
    private WIDE_SIZE = 512 * 1024

    # Only the allocation containing the bytes can be the lifetime token.
    # A detached Bytes would let its wrapper finalize while a slice is live.
    # Keep these objects pointer-free so GC never scans network payloads.
    {% unless flag?(:gc_none) || flag?(:wasm32) || flag?(:crystal_click_no_receive_cache) %}
      private lib Collector
        fun interior_pointers = GC_get_all_interior_pointers : Int32
      end

      private CACHE_ENABLED = Collector.interior_pointers == 1

      # One bounded, process-wide cache per exact size. No blocking or
      # allocation in the finalizer, even when all slots are occupied.
      # A collision just costs a miss. The cursors can wrap independently.
      private class Cache(T, N)
        private class Slot(U)
          @value = Atomic(U?).new(nil)

          def take : U?
            @value.swap(nil)
          end

          def offer(value : U) : Nil
            @value.compare_and_set(nil, value)
          end
        end

        @slots : Array(Slot(T))
        @read = Atomic(UInt32).new(0_u32)
        @write = Atomic(UInt32).new(0_u32)

        def initialize
          @slots = Array(Slot(T)).new(N) { Slot(T).new }
        end

        def take : Bytes
          storage = @slots[@read.add(1_u32) % N].take
          if storage
            # Finalization is one-shot. Re-arm only after exclusive checkout.
            GC.add_finalizer(storage)
          else
            storage = T.new
          end
          # The decoder sees the entire backing slice, including its tail.
          storage.bytes.fill(0_u8)
        end

        def offer(storage : T) : Nil
          @slots[@write.add(1_u32) % N].offer(storage)
        end
      end

      private class SlabStorage
        @data = uninitialized StaticArray(UInt8, CAPACITY)

        def bytes : Bytes
          @data.to_slice
        end

        def finalize : Nil
          SLABS.offer(self)
        end
      end

      private class LaneStorage
        @data = uninitialized StaticArray(UInt8, LANE_SIZE)

        def bytes : Bytes
          @data.to_slice
        end

        def finalize : Nil
          LANES.offer(self)
        end
      end

      private class WideStorage
        @data = uninitialized StaticArray(UInt8, WIDE_SIZE)

        def bytes : Bytes
          @data.to_slice
        end

        def finalize : Nil
          WIDES.offer(self)
        end
      end

      private SLABS = Cache(SlabStorage, 32).new
      private LANES = Cache(LaneStorage, 32).new
      private WIDES = Cache(WideStorage, 4).new
    {% end %}

    protected def self.storage(size : Int32) : Bytes
      {% unless flag?(:gc_none) || flag?(:wasm32) || flag?(:crystal_click_no_receive_cache) %}
        if CACHE_ENABLED
          return SLABS.take if size == CAPACITY
          return LANES.take if size == LANE_SIZE
          return WIDES.take if size == WIDE_SIZE
        end
      {% end %}
      Bytes.new(size)
    end

    getter transport : IO

    @slab : Bytes = ReceiveSlabs.storage(CAPACITY)
    # The callback can retain any filled byte, even without advancing
    # the cursor. A negative end denotes unpublished scratch.
    @published_end = -1
    @cursor = 0
    @filled = 0

    def initialize(@transport : IO)
    end

    def pending? : Bool
      @cursor < @filled
    end

    # Replace only an exhausted, published slab. The next scalar read
    # fills this window normally, including on a short transport read.
    # Use the existing 64 KiB allocation class and leave one byte unused.
    def prepare_string_window : Nil
      return unless @cursor == @slab.size && @published_end >= 0
      @slab = ReceiveSlabs.storage(LANE_SIZE)[0, STRING_WINDOW]
      @published_end = -1
      @cursor = @filled = 0
    end

    private def refill(limit : Int32 = Int32::MAX) : Bool
      if @filled == @slab.size
        # Reads into caller-owned destinations never borrowed this buffer.
        @slab = ReceiveSlabs.storage(CAPACITY) if @published_end >= 0
        @published_end = -1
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
      # Mark before yielding, even if the consumer raises or exits early.
      @published_end = @filled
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
      if size <= @slab.size - @cursor
        finish = @cursor + size
        while @filled < finish
          raise IO::EOFError.new unless refill
        end
        start = @cursor
        @cursor = finish
        @published_end = Math.max(@published_end, finish)
        return {@slab, start}
      end
      bytes = ReceiveSlabs.storage(size)
      prefix = @filled - @cursor
      bytes[0, prefix].copy_from(@slab[@cursor, prefix]) if prefix > 0
      # Reclaim only the suffix never offered to a consumer. Copying
      # the prefix does not invalidate a previous callback's view.
      # Rotate on small straddling slots. Reusing a tiny remainder for
      # every next prefix can otherwise force a transport read per slot.
      if size > @slab.size
        @filled = @cursor = Math.max(@cursor, @published_end)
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
