# Opt-in diagnostics for the single-client SDK benchmark only. Keep these
# counters and the extra IO dispatch out of timing and allocation runs.
class CrystalClick::Native::ReceiveSlabs
  class_property transport_reads = 0_i64
  class_property read_copy = 0_i64
  class_property large_prefix = 0_i64
  class_property short_prefix = 0_i64
  class_property dedicated_bytes = 0_i64

  def self.reset_meter : Nil
    self.transport_reads = self.read_copy = self.large_prefix = self.short_prefix = self.dedicated_bytes = 0_i64
  end

  def self.snapshot
    {transport_reads: transport_reads, read_copy: read_copy,
     large_prefix: large_prefix, short_prefix: short_prefix, dedicated_bytes: dedicated_bytes}
  end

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
