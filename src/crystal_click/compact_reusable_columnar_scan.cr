module CrystalClick
  # Opaque, fiber-owned scan. No lane, mark, or view escapes the scope.
  class CompactReusableColumnarScan
    private class State
      getter owner : Fiber
      getter marks : Array(CompactColumnarMark)
      getter row_count : UInt64
      property active : Bool = true
      property writing : Bool = false

      def initialize(@marks, @row_count)
        @owner = Fiber.current
      end
    end

    private def initialize(@state : State)
    end

    # :nodoc:
    protected def self.with_marks(marks : Array(CompactColumnarMark), row_count : UInt64, & : CompactReusableColumnarScan -> T) : T forall T
      scan = new(State.new(marks, row_count))
      begin
        yield scan
      ensure
        scan.@state.active = false
        scan.@state.marks.clear
      end
    end

    def row_count : UInt64
      check_active!
      @state.row_count
    end

    def mark_count : Int32
      check_active!
      @state.marks.size
    end

    def mark_row_count(index : Int) : Int32
      check_active!
      raise IndexError.new unless index >= 0 && index < @state.marks.size
      @state.marks[index].row_count
    end

    # External IO never receives a slice of reusable lane storage.
    def write_row_binary(io : IO) : Nil
      check_active!
      raise ArgumentError.new("Compact reusable scan is already writing") if @state.writing
      @state.writing = true
      begin
        @state.marks.each { |mark| mark.write_row_binary_isolated(io) }
      ensure
        @state.writing = false
      end
      nil
    end

    private def check_active! : Nil
      raise ArgumentError.new("Compact reusable scan must be used by its owner fiber") unless Fiber.current == @state.owner
      raise ArgumentError.new("Compact reusable scan is closed") unless @state.active
      nil
    end
  end
end
