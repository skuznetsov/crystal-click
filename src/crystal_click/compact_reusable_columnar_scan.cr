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

    # Writes into caller-owned storage. A short destination raises
    # ArgumentError and may contain a prefix. A retry starts at row zero.
    def write_row_binary(destination : Bytes) : Int32
      with_writer do
        raise ArgumentError.new("Compact destination is read only") if destination.read_only?
        written = 0_i32
        @state.marks.each do |mark|
          written += mark.write_row_binary_into(destination[written..])
        end
        written
      end
    end

    # External IO never receives a slice of reusable lane storage.
    def write_row_binary(io : IO) : Nil
      with_writer do
        @state.marks.each { |mark| mark.write_row_binary_isolated(io) }
      end
    end

    private def with_writer(& : -> T) : T forall T
      check_active!
      raise ArgumentError.new("Compact reusable scan is already writing") if @state.writing
      @state.writing = true
      begin
        yield
      ensure
        @state.writing = false
      end
    end

    private def check_active! : Nil
      raise ArgumentError.new("Compact reusable scan must be used by its owner fiber") unless Fiber.current == @state.owner
      raise ArgumentError.new("Compact reusable scan is closed") unless @state.active
      nil
    end
  end
end
