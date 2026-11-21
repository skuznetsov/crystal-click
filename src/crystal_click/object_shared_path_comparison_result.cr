module CrystalClick
  # Temporary verifier result whose String values borrow the retained
  # normalized path lanes. The array belongs to the worker scratch and the
  # lanes remain retained until Copy comparison completes; borrowed spans are
  # never exposed publicly.
  struct ObjectSharedPathComparisonResult
    @rows : Array(ObjectSharedPathComparisonValue)
    @owner : BinaryBulkStreams?

    def initialize(@rows : Array(ObjectSharedPathComparisonValue), owner : BinaryBulkStreams)
      @owner = owner
    end

    def row_count : Int32
      @rows.size
    end

    def row_at(index : Int) : ObjectSharedPathComparisonValue
      @rows[index]
    end

    # End the borrowed comparison lifetime. This also releases the normalized
    # Data owner so a worker can begin its next path immediately.
    def release! : Nil
      @rows.clear
      @owner = nil
      nil
    end
  end
end
