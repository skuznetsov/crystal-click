require "./compact_scan_frame_decoder"

module CrystalClick
  # :nodoc:
  # Consecutive disjoint marks can share only the final frame of the prior
  # range. Keep one owned decoded frame, never a view into a live mapping.
  class CompactScanFrameCursor
    include CompactScanFrameDecoder
    @index : CompressedFrameIndex?
    @fingerprint : CompressedFrameFingerprint?
    @decoded : Bytes?

    def initialize(@budget : CompressedStreamBudget, @index : CompressedFrameIndex? = nil)
      @fingerprint = nil
      @decoded = nil
    end

    # The caller supplies the current live mapping. Cached bytes never escape
    # this object; each result is a detached allocation.
    def read(data : Bytes, start : Int64, finish : Int64, budget : CompressedStreamBudget) : Bytes
      unless @budget.same?(budget)
        raise ArgumentError.new("Compact scan frame cursor requires its original transport budget")
      end
      index = if previous = @index
                previous.refresh_for_cursor(data, budget.limits, budget)
              else
                CompressedFrameIndex.new(data, budget.limits, budget)
              end
      @index = index
      read_bound(data, index, start, finish, budget)
    end
  end
end
