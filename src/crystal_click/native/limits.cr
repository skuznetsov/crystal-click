module CrystalClick::Native
  class FormatError < CrystalClick::Error
  end

  class LimitError < FormatError
  end

  # Bounds apply independently to each block, including its headers.
  struct Limits
    getter max_columns : Int32
    getter max_rows : Int32
    getter max_name_bytes : Int32
    getter max_array_elements : Int32
    getter max_block_bytes : Int64

    def initialize(
      @max_columns : Int32 = 1024,
      @max_rows : Int32 = 1_048_576,
      @max_name_bytes : Int32 = 65_536,
      @max_array_elements : Int32 = 16_777_216,
      @max_block_bytes : Int64 = 64_i64 * 1024 * 1024,
    )
      if @max_columns < 0 || @max_rows < 0 || @max_name_bytes < 0 ||
         @max_array_elements < 0 || @max_block_bytes < 0
        raise ArgumentError.new("Native limits must be nonnegative")
      end
    end

    # :nodoc:
    def check_shape(columns : Int32, rows : Int32) : Nil
      raise FormatError.new("expected at least one Native column") if columns == 0
      raise LimitError.new("too many Native columns") if columns > @max_columns
      raise LimitError.new("too many Native rows") if rows > @max_rows
    end

    # :nodoc:
    def check_name(size : Int32) : Nil
      raise LimitError.new("Native column name too long") if size > @max_name_bytes
    end
  end

  # :nodoc:
  class BlockBudget
    def initialize(limits : Limits)
      @bytes = limits.max_block_bytes
      @elements = limits.max_array_elements.to_u64
    end

    def remaining_bytes : Int64
      @bytes
    end

    def check_bytes(size : Int64) : Nil
      raise LimitError.new("Native block byte limit exceeded") if size > @bytes
    end

    def charge_bytes(size : Int64) : Nil
      check_bytes(size)
      @bytes -= size
    end

    # Validate the full UInt64 before narrowing it to a Crystal buffer size.
    def charge_elements(count : UInt64) : Nil
      raise LimitError.new("Native array element limit exceeded") if count > @elements
      @elements -= count
    end
  end
end
