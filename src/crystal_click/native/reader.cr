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
    # Revision 54429 has the S1 column layout after BlockInfo. A packet
    # requires a block, including an explicit 0/0 marker. EOF is truncation.
    def read_packet_block : Batch?
      read_block(packet: true)
    end

    private def read_block(*, packet : Bool) : Batch?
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

    private def read_column(budget : BlockBudget, name : String, type : ColumnType, rows : Int32) : Column
      case type
      in ColumnType::UInt8
        Column.uint8(name, read_buffer(budget, rows))
      in ColumnType::NullableUInt8
        flags = read_buffer(budget, rows)
        raise FormatError.new("invalid Native null flag") unless flags.all? { |flag| flag <= 1 }
        Column.nullable_uint8(name, flags, read_buffer(budget, rows))
      in ColumnType::ArrayUInt8
        budget.charge_bytes(rows.to_i64 * 8)
        offsets = ArrayOffsets.read(@io, rows)
        count = offsets.last? || 0_u64
        budget.charge_elements(count)
        Column.array_uint8(name, offsets, read_buffer(budget, count.to_i))
      end
    end
  end
end
