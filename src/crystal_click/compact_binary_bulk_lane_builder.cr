module CrystalClick
  # Bounded writer for one normalized BinaryBulk role across a Compact
  # window, including its detached per-mark coordinate grid.
  class CompactBinaryBulkLaneBuilder
    getter role : String

    @bytes : Array(UInt8)
    @offsets : Array(UInt64)
    @borrowed_bytes : Bytes?
    @borrowed_window_owner : CompactPartPhysicalWindow?

    def initialize(@role : String, initial_offset : UInt64 = 0_u64)
      @bytes = [] of UInt8
      @offsets = [initial_offset]
      @borrowed_bytes = nil
      @borrowed_window_owner = nil
    end

    protected def enable_authenticated_window_borrow(owner : CompactPartPhysicalWindow) : Nil
      unless @borrowed_window_owner.nil? && @offsets.size == 1 && @offsets[0] == 0_u64 && @bytes.empty?
        raise ArgumentError.new("authenticated Compact event borrowing requires a fresh zero-offset lane")
      end
      @borrowed_window_owner = owner
      nil
    end

    def append(bytes : Bytes, budget : BinaryCodecBudget) : Nil
      if @borrowed_window_owner
        if !@borrowed_bytes.nil? || @offsets.size != 1
          raise CorruptPartError.new("authenticated Compact lane must contain one event append and one mark")
        end
        unless bytes.read_only?
          raise ArgumentError.new("authenticated Compact event bytes must be read-only")
        end
      end
      budget.ensure_wire_bytes(bytes.size.to_u64)
      budget.charge_wire_bytes(bytes.size.to_u64)
      if @borrowed_window_owner
        @borrowed_bytes = bytes
      else
        @bytes.concat(bytes)
      end
      nil
    end

    def append_byte(byte : UInt8, budget : BinaryCodecBudget) : Nil
      if @borrowed_window_owner
        raise CorruptPartError.new("authenticated Compact lane does not admit byte-at-a-time appends")
      end
      budget.ensure_wire_bytes(1_u64)
      budget.charge_wire_bytes(1_u64)
      @bytes << byte
      nil
    end

    def append_u64(value : UInt64, budget : BinaryCodecBudget) : Nil
      if @borrowed_window_owner
        raise CorruptPartError.new("authenticated Compact lane does not admit encoded scalar appends")
      end
      budget.ensure_wire_bytes(8_u64)
      budget.charge_wire_bytes(8_u64)
      8.times { |index| @bytes << ((value >> (index * 8)) & 0xff_u64).to_u8 }
      nil
    end

    def finish_mark : Nil
      if @borrowed_window_owner && (@borrowed_bytes.nil? || @offsets.size != 1)
        raise CorruptPartError.new("authenticated Compact lane must finish exactly one complete mark")
      end
      @offsets << data_size
      nil
    end

    def mark_count : Int32
      @offsets.size - 1
    end

    # Logical payload already appended to this lane. Workspace admission uses
    # this before appending the next slice and before detached stream copies.
    def data_size : UInt64
      (@borrowed_bytes.try(&.size.to_u64) || @bytes.size.to_u64)
    end

    def build : BinaryBulkStream
      if owner = @borrowed_window_owner
        if @borrowed_bytes.nil? || @offsets.size != 2
          raise CorruptPartError.new("authenticated Compact lane is not a complete one-mark event")
        end
        bytes = @borrowed_bytes || raise(CorruptPartError.new("authenticated Compact lane has no borrowed event bytes"))
        return BinaryBulkStream.borrow_authenticated_window_event(bytes, @offsets, owner)
      end
      bytes = Bytes.new(@bytes.to_unsafe, @bytes.size, read_only: true)
      BinaryBulkStream.new(bytes, @offsets)
    end
  end
end
