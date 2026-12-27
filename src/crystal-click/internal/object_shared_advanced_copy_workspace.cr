module CrystalClick
  # One bounded bump slab for a single filtered Advanced JSON scan. The lease
  # remains exclusive until every callback using its borrowed Copy spans has
  # returned and all parallel workers have stopped.
  # :nodoc:
  class ObjectSharedAdvancedCopyWorkspace
    MAX_SLAB_BYTES = 512 * 1024

    @@global : ObjectSharedAdvancedCopyWorkspace = new

    @slab : Bytes?
    @offset : Int32
    @active : Bool
    @mutex : Thread::Mutex

    def self.try_acquire : ObjectSharedAdvancedCopyWorkspace?
      @@global.acquire
    end

    def self.release(workspace : ObjectSharedAdvancedCopyWorkspace, retain : Bool) : Nil
      unless workspace.same?(@@global)
        raise ArgumentError.new("inline Copy workspace lease belongs to a different slot")
      end
      workspace.release(retain)
    end

    def initialize
      @slab = nil
      @offset = 0_i32
      @active = false
      @mutex = Thread::Mutex.new
    end

    def reserve(size : UInt64) : Bytes?
      raise ArgumentError.new("inline Copy workspace is not leased") unless @active
      return Bytes.empty if size == 0_u64
      return nil if size > (MAX_SLAB_BYTES - @offset).to_u64

      slab = @slab ||= Bytes.new(MAX_SLAB_BYTES)
      offset = @offset
      @offset += size.to_i32
      Bytes.new(slab.to_unsafe + offset, size.to_i32)
    end

    # :nodoc:
    def acquire : ObjectSharedAdvancedCopyWorkspace?
      @mutex.synchronize do
        return nil if @active

        @offset = 0_i32
        @active = true
        self
      end
    end

    # :nodoc:
    def release(retain : Bool) : Nil
      @mutex.synchronize do
        raise ArgumentError.new("inline Copy workspace is not leased") unless @active
        @offset = 0_i32
        @active = false
        @slab = nil unless retain
      end
      nil
    end
  end
end
