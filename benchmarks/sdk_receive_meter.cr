# Opt-in diagnostics for the single-client SDK benchmark only. Keep these
# counters and the extra IO dispatch out of timing and allocation runs.
class CrystalClick::Native::ReceiveSlabs
  class_property transport_reads = 0_i64
  class_property read_copy = 0_i64
  class_property large_prefix = 0_i64
  class_property short_prefix = 0_i64
  class_property dedicated_bytes = 0_i64
  class_property slab_requests = 0_i64
  class_property slab_allocations = 0_i64
  class_property lane_requests = 0_i64
  class_property lane_allocations = 0_i64
  class_property wide_requests = 0_i64
  class_property wide_allocations = 0_i64

  def self.reset_meter : Nil
    self.transport_reads = self.read_copy = self.large_prefix = self.short_prefix = self.dedicated_bytes = 0_i64
    self.slab_requests = self.slab_allocations = self.lane_requests = self.lane_allocations = 0_i64
    self.wide_requests = self.wide_allocations = 0_i64
  end

  def self.snapshot
    {transport_reads: transport_reads, read_copy: read_copy,
     large_prefix: large_prefix, short_prefix: short_prefix, dedicated_bytes: dedicated_bytes,
     slab_requests: slab_requests, slab_allocations: slab_allocations,
     lane_requests: lane_requests, lane_allocations: lane_allocations,
     wide_requests: wide_requests, wide_allocations: wide_allocations}
  end

  # Count requests and actual constructions independently. Restrict these
  # counters to the three exact sizes handled by the cache.
  protected def self.storage(size : Int32) : Bytes
    @@slab_requests += 1 if size == CAPACITY
    @@lane_requests += 1 if size == LANE_SIZE
    @@wide_requests += 1 if size == WIDE_SIZE
    {% unless flag?(:gc_none) || flag?(:wasm32) || flag?(:crystal_click_no_receive_cache) %}
      return previous_def(size) if CACHE_ENABLED
    {% end %}
    @@slab_allocations += 1 if size == CAPACITY
    @@lane_allocations += 1 if size == LANE_SIZE
    @@wide_allocations += 1 if size == WIDE_SIZE
    previous_def(size)
  end

  {% unless flag?(:gc_none) || flag?(:wasm32) || flag?(:crystal_click_no_receive_cache) %}
    private class SlabStorage
      def initialize
        CrystalClick::Native::ReceiveSlabs.slab_allocations += 1
      end
    end

    private class LaneStorage
      def initialize
        CrystalClick::Native::ReceiveSlabs.lane_allocations += 1
      end
    end

    private class WideStorage
      def initialize
        CrystalClick::Native::ReceiveSlabs.wide_allocations += 1
      end
    end
  {% end %}

  # Include the reads made inside IO#read_fully on dedicated allocations.
  private class CountingIO < IO
    def initialize(@io : IO)
    end

    def read(slice : Bytes) : Int32
      CrystalClick::Native::ReceiveSlabs.transport_reads += 1
      @io.read(slice)
    end

    def write(slice : Bytes) : Nil
      @io.write(slice)
    end

    def flush : Nil
      @io.flush
    end
  end

  def initialize(transport : IO)
    previous_def(CountingIO.new(transport))
  end

  def read(slice : Bytes) : Int32
    n = previous_def(slice)
    @@read_copy += n
    n
  end

  def take_region(size : Int32) : Tuple(Bytes, Int32)
    prefix = @filled - @cursor
    result = previous_def(size)
    if result[0].to_unsafe != @slab.to_unsafe
      @@dedicated_bytes += size
      if size > CAPACITY
        @@large_prefix += prefix
      else
        @@short_prefix += prefix
      end
    end
    result
  end
end
