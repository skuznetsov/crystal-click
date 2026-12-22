module CrystalClick
  # A serial, fiber-owned scope for repeated scans of one immutable Compact
  # data file. Marks retain their own decoded lanes after the scope ends.
  class CompactColumnarMMapSession
    # Copies of a session must share the same reentry guard and expiration.
    private class State
      getter owner : Fiber
      property scanning : Bool = false
      property closed : Bool = false
      property open_scan : Proc(Int32, Int32, CompactUInt64ScanImage?)?
      property read_mark : Proc(Int32, CompactUInt64ScanImage, CompactColumnarScanWorkspace, CompactColumnarMark)?
      property finish_scan : Proc(Nil)?

      def initialize(@open_scan, @read_mark, @finish_scan)
        @owner = Fiber.current
      end
    end

    private def initialize(@state : State)
    end

    # :nodoc:
    def self.with_scan(
      open_scan : Proc(Int32, Int32, CompactUInt64ScanImage?),
      read_mark : Proc(Int32, CompactUInt64ScanImage, CompactColumnarScanWorkspace, CompactColumnarMark),
      finish_scan : Proc(Nil),
      & : CompactColumnarMMapSession -> T
    ) : T forall T
      session = new(State.new(open_scan, read_mark, finish_scan))
      begin
        yield session
      ensure
        session.invalidate!
      end
    end

    def each_columnar_mark(first_mark : Int, mark_count : Int, & : CompactColumnarMark ->) : Nil
      check_owner!
      raise ArgumentError.new("Compact mmap session is closed") if @state.closed
      raise ArgumentError.new("Compact mmap session is already scanning") if @state.scanning
      if first_mark < 0 || first_mark > Int32::MAX || mark_count < 0 || mark_count > Int32::MAX
        raise ArgumentError.new("Compact selected mark range is outside the physical grid")
      end
      @state.scanning = true
      begin
        image = @state.open_scan.not_nil!.call(first_mark.to_i32, mark_count.to_i32)
        scan_error = nil.as(Exception?)
        begin
          if image
            workspace = CompactColumnarScanWorkspace.new
            read_mark = @state.read_mark.not_nil!
            mark_count.to_i32.times do |offset|
              yield read_mark.call(first_mark.to_i32 + offset, image, workspace)
            end
          end
        rescue ex
          scan_error = ex
          raise ex
        ensure
          CompactUInt64ScanImage.close_preserving_error!(image, scan_error) if image
          @state.finish_scan.not_nil!.call unless scan_error
        end
      ensure
        @state.scanning = false
      end
      nil
    end

    protected def invalidate! : Nil
      @state.closed = true
      @state.open_scan = nil
      @state.read_mark = nil
      @state.finish_scan = nil
      nil
    end

    private def check_owner! : Nil
      unless Fiber.current == @state.owner
        raise ArgumentError.new("Compact mmap session must be used by its owner fiber")
      end
    end
  end
end
