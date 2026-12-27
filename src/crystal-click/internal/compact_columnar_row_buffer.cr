module CrystalClick
  # Synchronous view of the caller's stack buffer. Neither pointer may escape
  # write_row_binary; IO receives slices only for the duration of write.
  private struct CompactColumnarRowBuffer
    CAPACITY = 4096

    @io : IO?
    @limit : Int32 = CAPACITY

    def initialize(@io : IO, @buffer : Pointer(UInt8), @size : Pointer(Int32), @isolate_lanes : Bool = false)
    end

    def initialize(@buffer : Pointer(UInt8), @size : Pointer(Int32), @limit : Int32)
      @io = nil
      @isolate_lanes = false
    end

    # The caller writes at most row_width bytes per row, without calling IO
    # until commit_group. No borrowed pointer may survive a flush.
    def group_capacity(row_width : Int32) : Int32
      raise CorruptPartError.new("Invalid Compact row group width") unless 0 < row_width <= CAPACITY
      return (@limit - @size.value) // row_width if @io.nil?
      flush if @limit - @size.value < row_width
      (@limit - @size.value) // row_width
    end

    @[AlwaysInline]
    def group_cursor : Pointer(UInt8)
      @buffer + @size.value
    end

    @[AlwaysInline]
    def commit_group(start : Pointer(UInt8), finish : Pointer(UInt8)) : Nil
      @size.value += (finish - start).to_i32
    end

    @[AlwaysInline]
    def byte(value : UInt8) : Nil
      pos = @size.value
      if pos == @limit
        flush
        pos = 0
      end
      (@buffer + pos).value = value
      @size.value = pos + 1
    end

    def var_uint(value : UInt64) : Nil
      remaining = value
      while remaining >= 0x80_u64
        byte(((remaining & 0x7f_u64) | 0x80_u64).to_u8)
        remaining >>= 7
      end
      byte(remaining.to_u8)
    end

    # copy_from supports unaligned source and destination addresses. Fixed
    # lengths let LLVM lower each copy without a runtime memcpy dispatch.
    @[AlwaysInline]
    def scalar(source : Pointer(UInt8), width : Int32) : Nil
      pos = @size.value
      if pos > @limit - width
        flush
        pos = 0
      end
      dest = @buffer + pos
      case width
      when 1 then dest.copy_from(source, 1)
      when 2 then dest.copy_from(source, 2)
      when 4 then dest.copy_from(source, 4)
      when 8 then dest.copy_from(source, 8)
      else
        raise CorruptPartError.new("Invalid Compact columnar numeric width")
      end
      @size.value = pos + width
    end

    def copy(source : Pointer(UInt8), count : Int32) : Nil
      return if count == 0
      if @io.nil?
        pos = @size.value
        raise ArgumentError.new("Compact destination is too short") if count > @limit - pos
        (@buffer + pos).copy_from(source, count)
        @size.value = pos + count
        return
      end
      if count >= CAPACITY
        flush
        bytes = Bytes.new(source, count, read_only: true)
        @io.not_nil!.write(@isolate_lanes ? bytes.dup : bytes)
        return
      end
      pos = @size.value
      if count > CAPACITY - pos
        flush
        pos = 0
      end
      (@buffer + pos).copy_from(source, count)
      @size.value = pos + count
    end

    def flush : Nil
      raise ArgumentError.new("Compact destination is too short") if @io.nil?
      size = @size.value
      if size > 0
        @io.not_nil!.write(Bytes.new(@buffer, size, read_only: true))
        @size.value = 0
      end
    end
  end
end
