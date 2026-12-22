module CrystalClick
  # Scoped lane bindings retain the decoded payload while a mark uses it.
  # The workspace clears both the payload and lane views when the scope ends.
  class CompactColumnarLaneRoster
    getter lanes : Array(Bytes)
    property payload : Bytes?

    def initialize(size : Int32)
      @lanes = Array(Bytes).new(size, Bytes.empty)
      @payload = nil
      @mark = nil.as(CompactColumnarMark?)
    end

    protected def decode(
      plan : CompactColumnarPlan, rows : UInt64, budget : BinaryCodecBudget,
      workspace : CompactColumnarScanWorkspace,
    ) : CompactColumnarMark
      if mark = @mark
        raise ArgumentError.new("Compact scoped mark does not match its plan") unless mark.matches_plan?(plan)
        mark.decode_scoped!(self, rows, budget, workspace)
        mark
      else
        @mark = plan.decode_mark(@lanes, self, rows, budget, workspace)
      end
    end

    protected def release! : Nil
      @mark.try(&.release_scoped!(self))
      @lanes.fill(Bytes.empty)
      @payload = nil
    end
  end
end
