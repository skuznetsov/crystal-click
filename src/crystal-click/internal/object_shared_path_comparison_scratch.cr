module CrystalClick
  alias ObjectSharedPathComparisonValue = BinaryValue | Bytes

  # Per-worker storage for one path's strict Copy/Data comparison. The row
  # array retains capacity across paths and marks, but never retains values
  # or borrowed Data spans after comparison completes.
  class ObjectSharedPathComparisonScratch
    @rows : Array(ObjectSharedPathComparisonValue)
    @active : Bool

    def initialize
      @rows = Array(ObjectSharedPathComparisonValue).new
      @active = false
    end

    def capacity_slots : Int32
      @rows.remaining_capacity
    end

    def size : Int32
      @rows.size
    end

    def active? : Bool
      @active
    end

    # :nodoc:
    # Replace an empty scratch buffer with an exact-capacity one after its
    # owner has preflighted this growth against the aggregate workspace limit.
    def ensure_capacity!(required_slots : Int32) : Nil
      if required_slots < 0 || @active || !@rows.empty?
        raise CorruptPartError.new("Object shared path comparison scratch cannot grow while in use")
      end
      if required_slots > @rows.remaining_capacity
        @rows = Array(ObjectSharedPathComparisonValue).new(required_slots)
      end
      nil
    end

    # :nodoc:
    def begin_use! : Array(ObjectSharedPathComparisonValue)
      if @active || !@rows.empty?
        raise CorruptPartError.new("Object shared path comparison scratch is already in use")
      end
      @active = true
      @rows
    end

    # :nodoc:
    # Array#clear zeroes the occupied slots, releasing BinaryValues and
    # borrowed Bytes references while preserving the array's high-water.
    def finish_use! : Nil
      @rows.clear
      @active = false
      nil
    end

    # :nodoc:
    def reset! : Nil
      if @active
        raise CorruptPartError.new("Object shared path comparison scratch cannot reset while in use")
      end
      @rows.clear
      nil
    end
  end
end
