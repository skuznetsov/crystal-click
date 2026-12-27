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

      # The mask indexes fully published references. A clear bit can also
      # mean a handoff is in progress. Only CAS may install a reference,
      # and only the reader that cleared a set bit may remove one. A race
      # costs a miss. Finalizers never wait, scan the slots or allocate.
      private class Slots(T, N)
        private class Slot(U)
          @value = Atomic(U?).new(nil)

          def take : U?
            @value.swap(nil)
          end

          def offer(value : U) : Bool
            @value.compare_and_set(nil, value)[1]
          end
        end

        @slots : Array(Slot(T))
        @ready = Atomic(UInt64).new(0_u64)

        def initialize
          @slots = Array(Slot(T)).new(N) { Slot(T).new }
        end

        def take : T?
          mask = @ready.get
          return if mask == 0
          # Drain high slots first, including any borrowed capacity.
          index = 63 - mask.leading_zeros_count
          bit = 1_u64 << index
          @slots[index].take if (@ready.and(~bit) & bit) != 0
        end

        def offer(value : T, limit : Int32 = N) : Bool
          vacant = ~@ready.get
          index = vacant.trailing_zeros_count
          return false if index >= limit
          unless @slots[index].offer(value)
            # One paused handoff must not hide all other vacancies.
            # Try just the next bit, without waiting for the first.
            index = (vacant & (vacant - 1)).trailing_zeros_count
            return false if index >= limit || !@slots[index].offer(value)
          end
          @ready.or(1_u64 << index)
          true
        end

        # Count and claim in one compare-and-set. An evicted object
        # leaves the cache without re-registering its finalizer.
        def trim(keep : Int32) : Bool
          mask = @ready.get
          return false if mask.popcount <= keep
          return false unless @ready.compare_and_set(mask, mask & (mask - 1))[1]
          @slots[mask.trailing_zeros_count].take
          true
        end
      end

      # Share 4 MiB between exact-size lanes. Runs of direct requests
      # hint at the next size. Only the free-unit counter enforces the
      # byte limit, even if several clients change the hint concurrently.
      private class LanePool(L, W)
        @lanes = Slots(L, 64).new
        @wide = Slots(W, 7).new
        @free = Atomic(Int32).new(64)
        @small_run = Atomic(Int32).new(0)

        private def reserve(units : Int32) : Bool
          free = @free.get
          free >= units && @free.compare_and_set(free, free - units)[1]
        end

        def offer_lane(value : L) : Nil
          return unless reserve(1)
          limit = @small_run.get == 32 ? 64 : 32
          @free.add(1) unless @lanes.offer(value, limit)
        end

        def offer_wide(value : W) : Nil
          return unless reserve(8)
          @free.add(8) unless @wide.offer(value)
        end

        # A full 64 KiB payload signals direct lane demand. A short
        # string window also uses this size class, even in wide blocks.
        # Wait for a full small working set before lending it more slots.
        # Otherwise a single small read can crowd out later wide returns
        # from the same burst, depending on finalizer order.
        def reclaim_lane : Nil
          run = @small_run.get
          @small_run.compare_and_set(run, run + 1) if run < 32
          @free.add(8) if @wide.trim(4)
        end

        def take_lane : L?
          value = @lanes.take
          @free.add(1) if value
          value
        end

        def take_wide : W?
          @small_run.set(0) unless @small_run.get == 0
          value = @wide.take
          if value
            @free.add(8)
          elsif @free.get < 8
            # On a miss, make room for one later wide return. Keep at
            # least the original small working set, even on a size switch.
            8.times do
              break unless @lanes.trim(32)
              @free.add(1)
            end
          end
          value
        end
      end

      private def self.checkout(storage : T?, type : T.class) : Bytes forall T
        if storage
          # Finalization is one-shot. Re-arm only after exclusive checkout.
          GC.add_finalizer(storage)
        else
          storage = type.new
        end
        # The decoder sees the entire backing slice, including its tail.
        storage.bytes.fill(0_u8)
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
          LANES.offer_lane(self)
        end
      end

      private class WideStorage
        @data = uninitialized StaticArray(UInt8, WIDE_SIZE)

        def bytes : Bytes
          @data.to_slice
        end

        def finalize : Nil
          LANES.offer_wide(self)
        end
      end

      private SLABS = Slots(SlabStorage, 32).new
      private LANES = LanePool(LaneStorage, WideStorage).new
    {% end %}

    protected def self.storage(size : Int32) : Bytes
      {% unless flag?(:gc_none) || flag?(:wasm32) || flag?(:crystal_click_no_receive_cache) %}
        if CACHE_ENABLED
          return checkout(SLABS.take, SlabStorage) if size == CAPACITY
          return checkout(LANES.take_lane, LaneStorage) if size == LANE_SIZE
          return checkout(LANES.take_wide, WideStorage) if size == WIDE_SIZE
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
      {% unless flag?(:gc_none) || flag?(:wasm32) || flag?(:crystal_click_no_receive_cache) %}
        LANES.reclaim_lane if size == LANE_SIZE && CACHE_ENABLED
      {% end %}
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
