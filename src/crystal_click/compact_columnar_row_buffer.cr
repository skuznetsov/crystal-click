module CrystalClick
  # Synchronous view of the caller's stack buffer. Neither pointer may escape
  # write_row_binary; IO receives slices only for the duration of write.
  private struct CompactColumnarRowBuffer
    CAPACITY = 4096

    def initialize(@io : IO, @buffer : Pointer(UInt8), @size : Pointer(Int32), @isolate_lanes : Bool = false)
    end

    @[AlwaysInline]
    def byte(value : UInt8) : Nil
      pos = @size.value
      if pos == CAPACITY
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
      if pos > CAPACITY - width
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
      if count >= CAPACITY
        flush
        bytes = Bytes.new(source, count, read_only: true)
        @io.write(@isolate_lanes ? bytes.dup : bytes)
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
      size = @size.value
      if size > 0
        @io.write(Bytes.new(@buffer, size, read_only: true))
        @size.value = 0
      end
    end
  end
end
