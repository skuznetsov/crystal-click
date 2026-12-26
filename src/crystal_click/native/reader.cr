module CrystalClick::Native
  # Single-pass, standalone Native input. Each successful read owns a complete
  # block. The caller owns the IO and must discard the stream after an error.
  class Reader
    include Enumerable(Batch)

    private MAX_TYPE_BYTES = ColumnType.values.max_of(&.type_name.bytesize)

    getter schema : Schema?
    @finished = false
    @failed = false

    def initialize(@io : IO, @limits : Limits = Limits.new)
    end

    def each(& : Batch ->) : Nil
      while batch = read
        yield batch
      end
    end

    def read : Batch?
      read_block(packet: false)
    end

    # :nodoc:
    # A TCP packet requires a block, including an explicit 0/0 marker.
    # At 54459 each column also declares its serialization before any data.
    def read_packet_block(*, custom_serialization : Bool = false) : Batch?
      read_block(packet: true, custom_serialization: custom_serialization)
    end

    private def read_block(*, packet : Bool, custom_serialization : Bool = false) : Batch?
      raise FormatError.new("Native reader failed earlier") if @failed
      return nil if @finished
      unless first = @io.read_byte
        raise IO::EOFError.new if packet
        @finished = true
        return nil
      end

      budget = BlockBudget.new(@limits)
      count = read_count(budget, first)
      rows = read_count(budget)
      return nil if packet && count == 0 && rows == 0
      @limits.check_shape(count, rows)
      expected = @schema
      if expected && expected.size != count
        raise FormatError.new("Native column count changed")
      end

      columns = [] of Column
      count.times do |ordinal|
        name_size = read_count(budget)
        @limits.check_name(name_size)
        name = String.new(read_buffer(budget, name_size))
        type = read_type(budget)
        if custom_serialization
          budget.charge_bytes(1)
          flag = @io.read_byte || raise IO::EOFError.new
          raise UnsupportedFormatError.new("custom Native serialization") unless flag == 0
        end
        if expected && expected[ordinal] != Field.new(name, type)
          raise FormatError.new("Native schema changed at column #{ordinal}")
        end
        columns << read_column(budget, name, type, rows)
      end
      batch = Batch.new(columns)
      @schema ||= batch.schema
      batch
    rescue ex : IO::EOFError
      @failed = true
      raise FormatError.new("truncated Native block", cause: ex)
    rescue ex
      @failed = true
      raise ex
    end

    # Every count in this profile indexes a Crystal array or slice. Stop at
    # the first group that cannot belong to a canonical nonnegative Int32.
    private def read_count(budget : BlockBudget, first : UInt8? = nil) : Int32
      value = 0
      shift = 0
      loop do
        budget.charge_bytes(1)
        byte = first || @io.read_byte || raise IO::EOFError.new
        first = nil
        if shift == 28 && byte > 7
          raise LimitError.new("Native VarUInt exceeds Int32")
        end
        value |= (byte.to_i & 0x7f) << shift
        if byte < 0x80
          raise FormatError.new("noncanonical Native VarUInt") if shift > 0 && byte == 0
          return value
        end
        shift += 7
      end
    end

    private def read_buffer(budget : BlockBudget, size : Int32) : Bytes
      budget.charge_bytes(size.to_i64)
      bytes = Bytes.new(size)
      @io.read_fully(bytes)
      bytes
    end

    private def read_type(budget : BlockBudget) : ColumnType
      size = read_count(budget)
      if size > MAX_TYPE_BYTES
        raise UnsupportedFormatError.new("unsupported Native type name length #{size}")
      end
      name = String.new(read_buffer(budget, size))
      ColumnType.each do |type|
        return type if name == type.type_name
      end
      raise UnsupportedFormatError.new("unsupported Native type #{name.inspect}")
    end

    private def read_strings(budget : BlockBudget, count : Int32) : Array(String)
      # At least one length byte per element, even for empty strings.
      budget.check_bytes(count.to_i64)
      Array(String).new(count) do
        size = read_count(budget)
        String.new(read_buffer(budget, size))
      end
    end

    private def read_column(budget : BlockBudget, name : String, type : ColumnType, rows : Int32) : Column
      count = rows
      if type.offsets?
        budget.charge_bytes(rows.to_i64 * 8)
        offsets = ArrayOffsets.read(@io, rows)
        last = offsets.last? || 0_u64
        budget.charge_elements(last)
        count = last.to_i
      end
      if type.nullable?
        flags = read_buffer(budget, rows)
        raise FormatError.new("invalid Native null flag") unless flags.all? { |flag| flag <= 1 }
      end
      width = type.width
      size = count.to_i64 * width
      raise LimitError.new("Native value buffer exceeds Int32") if size > Int32::MAX
      if type.map?
        budget.check_bytes(count.to_i64 * (1 + Math.max(1, width)))
        keys = read_strings(budget, count)
      end
      strings = read_strings(budget, count) if width == 0
      values = read_buffer(budget, size.to_i)
      if type == ColumnType::Bool && !values.all? { |byte| byte <= 1 }
        raise FormatError.new("invalid Native boolean")
      end
      Column.from_buffers(name, type, values, offsets, flags, strings, keys)
    end
  end
end
