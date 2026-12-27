# Uncompressed Native block and TCP protocol support.
module CrystalClick::Native
  # The Native stream is malformed or no longer usable after a failure.
  class FormatError < CrystalClick::Error
  end

  # A configured byte, shape or element limit was exceeded.
  class LimitError < FormatError
  end

  # Bounds apply independently to each block. Encoded and expanded bytes have
  # separate limits, with the latter defaulting to the former.
  struct Limits
    # Maximum number of columns in a block.
    getter max_columns : Int32
    # Maximum number of rows in a block.
    getter max_rows : Int32
    # Maximum byte length of one column name.
    getter max_name_bytes : Int32
    # Maximum number of flattened array elements across the block.
    getter max_array_elements : Int32
    # Maximum encoded bytes per Native block, including headers.
    getter max_block_bytes : Int64
    # Maximum logical buffer charges per decoded Native block.
    getter max_expanded_bytes : Int64

    # Set nonnegative limits for columns, rows, name bytes, flattened array
    # elements across columns and bytes. The expanded limit defaults to the
    # wire limit and covers decoder buffers independently. It is not an RSS cap.
    def initialize(
      @max_columns : Int32 = 1024,
      @max_rows : Int32 = 1_048_576,
      @max_name_bytes : Int32 = 65_536,
      @max_array_elements : Int32 = 16_777_216,
      @max_block_bytes : Int64 = 64_i64 * 1024 * 1024,
      max_expanded_bytes : Int64? = nil,
    )
      @max_expanded_bytes = max_expanded_bytes || @max_block_bytes
      if @max_columns < 0 || @max_rows < 0 || @max_name_bytes < 0 ||
         @max_array_elements < 0 || @max_block_bytes < 0 || @max_expanded_bytes < 0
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

  # A cumulative expanded-buffer budget for one or more Native readers.
  #
  # Pass the same instance to readers that retain decoded batches together,
  # such as a buffered HTTP response. Charges include temporary buffers and
  # ownership copies and are never refunded. Create a new budget for a new
  # bounded operation. A failed read may consume budget, so discard it with
  # the failed reader. Instances are intended for a single sequential owner.
  class AllocationBudget
    # Remaining logical allocation bytes, including any unspent shared allowance.
    getter remaining_bytes : Int64

    # Create a budget with a nonnegative byte allowance.
    def initialize(@remaining_bytes : Int64)
      raise ArgumentError.new("allocation budget must be nonnegative") if @remaining_bytes < 0
    end

    # Reserve bytes before allocating. Raises LimitError without changing the
    # budget if the reservation would exceed the remaining allowance.
    def charge_bytes(size : Int64) : Nil
      raise ArgumentError.new("allocation charge must be nonnegative") if size < 0
      raise LimitError.new("Native expanded byte limit exceeded") if size > @remaining_bytes
      @remaining_bytes -= size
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
