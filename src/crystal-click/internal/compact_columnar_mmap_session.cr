require "./compact_reusable_columnar_scan"

module CrystalClick
  # A serial, fiber-owned scope for repeated scans of one immutable Compact
  # data file. Marks retain their own decoded lanes after the scope ends.
  class CompactColumnarMMapSession
    # Copies of a session must share the same reentry guard and expiration.
    private class State
      getter owner : Fiber
      property scanning : Bool = false
      property closed : Bool = false
      property reusable_bytes : CompactColumnarReusableBytes?
      property reusable_workspace : CompactColumnarScanWorkspace?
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
      begin_scan!(first_mark, mark_count)
      begin
        with_scan_image(first_mark, mark_count) do |image|
          if image
            workspace = CompactColumnarScanWorkspace.new
            read_mark = @state.read_mark.not_nil!
            mark_count.to_i32.times do |offset|
              yield read_mark.call(first_mark.to_i32 + offset, image, workspace)
            end
          end
        end
      ensure
        @state.scanning = false
      end
      nil
    end

    # Read and authenticate the entire range before yielding an opaque scan.
    # The caller's immutable-file obligation is the same as for each_columnar_mark.
    def with_reusable_columnar_scan(first_mark : Int, mark_count : Int, & : CompactReusableColumnarScan -> T) : T forall T
      begin_scan!(first_mark, mark_count)
      begin
        bytes = @state.reusable_bytes ||= CompactColumnarReusableBytes.new
        workspace = @state.reusable_workspace ||= CompactColumnarScanWorkspace.new(reusable: true)
        bytes.reset!
        workspace.reset!
        marks = [] of CompactColumnarMark
        rows = 0_u64
        with_scan_image(first_mark, mark_count) do |image|
          if image
            image.bind_reusable_bytes!(bytes)
            read_mark = @state.read_mark.not_nil!
            marks = Array(CompactColumnarMark).new(mark_count.to_i32)
            mark_count.to_i32.times do |offset|
              mark = read_mark.call(first_mark.to_i32 + offset, image, workspace)
              if mark.row_count.to_u64 > UInt64::MAX - rows
                raise CorruptPartError.new("Compact scan row count overflows")
              end
              rows += mark.row_count.to_u64
              marks << mark
            end
          end
        end
        callback_error = nil.as(Exception?)
        begin
          CompactReusableColumnarScan.with_marks(marks, rows) { |scan| yield scan }
        rescue ex
          callback_error = ex
          raise ex
        ensure
          @state.finish_scan.not_nil!.call unless callback_error
        end
      ensure
        @state.reusable_workspace.try(&.release_lanes!)
        @state.scanning = false
      end
    end

    protected def invalidate! : Nil
      @state.closed = true
      @state.open_scan = nil
      @state.read_mark = nil
      @state.finish_scan = nil
      @state.reusable_bytes = nil
      @state.reusable_workspace = nil
      nil
    end

    private def begin_scan!(first_mark : Int, mark_count : Int) : Nil
      check_owner!
      raise ArgumentError.new("Compact mmap session is closed") if @state.closed
      raise ArgumentError.new("Compact mmap session is already scanning") if @state.scanning
      if first_mark < 0 || first_mark > Int32::MAX || mark_count < 0 || mark_count > Int32::MAX
        raise ArgumentError.new("Compact selected mark range is outside the physical grid")
      end
      @state.scanning = true
    end

    # Close the per-scan image and check the source before returning any
    # opaque result. The owned-mark path also calls this on nonlocal exit.
    private def with_scan_image(first_mark : Int, mark_count : Int, & : CompactUInt64ScanImage? ->) : Nil
      image = @state.open_scan.not_nil!.call(first_mark.to_i32, mark_count.to_i32)
      scan_error = nil.as(Exception?)
      begin
        yield image
      rescue ex
        scan_error = ex
        raise ex
      ensure
        CompactUInt64ScanImage.close_preserving_error!(image, scan_error) if image
        @state.finish_scan.not_nil!.call unless scan_error
      end
      nil
    end

    private def check_owner! : Nil
      unless Fiber.current == @state.owner
        raise ArgumentError.new("Compact mmap session must be used by its owner fiber")
      end
    end
  end
end
