module CrystalClick::Native
  # Single-pass, standalone Native input. Each successful read owns a complete
  # block. The caller owns the IO and must discard the stream after an error.
  class Reader
    include Enumerable(Batch)

    # Build the finite lookup once. Repeated headers should not allocate a
    # fresh canonical name for every candidate type.
    private TYPE_NAMES     = ColumnType.values.to_h { |type| {type.type_name, type} }
    private MAX_TYPE_BYTES = TYPE_NAMES.keys.max_of(&.bytesize)

    # The schema established by the first complete block, or nil before it.
    getter schema : Schema?
    @finished = false
    @failed = false

    # Read from caller-owned IO. Each block is bounded by limits. An optional
    # shared allocation budget also bounds cumulative decoded buffers across
    # blocks and readers. Failed reads can consume that budget.
    def initialize(@io : IO, @limits : Limits = Limits.new, *, @allocation_budget : AllocationBudget? = nil)
    end

    # Yield complete blocks until EOF or a nonlocal break. Consumer exceptions
    # propagate without retiring the reader.
    def each(& : Batch ->) : Nil
      while batch = read
        yield batch
      end
    end

    # Return one owned block, or nil at clean EOF. A decoding or IO failure
    # retires this reader and publishes no part of the affected block.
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
      expanded = AllocationBudget.new(@limits.max_expanded_bytes)
      count = read_count(budget, first)
      rows = read_count(budget)
      return nil if packet && count == 0 && rows == 0
      @limits.check_shape(count, rows)
      expected = @schema
      if expected && expected.size != count
        raise FormatError.new("Native column count changed")
      end

      # The block, schema, column objects and their reference arrays are
      # retained with the data. Reserve them before constructing the arrays.
      metadata = instance_sizeof(Batch) + instance_sizeof(Schema) +
                 2 * instance_sizeof(Array(Column)) + instance_sizeof(Array(Field))
      per_column = instance_sizeof(Column) + 2 * sizeof(Column) + sizeof(Field)
      charge_expanded(expanded, metadata.to_i64 + count.to_i64 * per_column)
      columns = Array(Column).new(count)
      count.times do |ordinal|
        name_size = read_count(budget)
        @limits.check_name(name_size)
        name = read_string(budget, expanded, name_size)
        type = read_type(budget, expanded)
        if custom_serialization
          budget.charge_bytes(1)
          flag = @io.read_byte || raise IO::EOFError.new
          raise UnsupportedFormatError.new("custom Native serialization") unless flag == 0
        end
        if expected && expected[ordinal] != Field.new(name, type)
          raise FormatError.new("Native schema changed at column #{ordinal}")
        end
        columns << read_column(budget, expanded, name, type, rows)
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

    private def charge_expanded(expanded : AllocationBudget, size : Int64) : Nil
      expanded.charge_bytes(size)
      @allocation_budget.try(&.charge_bytes(size))
    end

    # Read directly into the immutable string. Empty strings use the literal
    # and have no per-value allocation. The lane's reference slots are charged
    # separately, including the ownership copy in Column.from_buffers.
    private def read_string(budget : BlockBudget, expanded : AllocationBudget, size : Int32) : String
      budget.charge_bytes(size.to_i64)
      return "" if size == 0
      charge_expanded(expanded, size.to_i64 + String::HEADER_SIZE + 1)
      String.new(size) do |buffer|
        @io.read_fully(Bytes.new(buffer, size))
        {size, 0}
      end
    end

    private def read_type(budget : BlockBudget, expanded : AllocationBudget) : ColumnType
      size = read_count(budget)
      if size > MAX_TYPE_BYTES
        raise UnsupportedFormatError.new("unsupported Native type name length #{size}")
      end
      name = read_string(budget, expanded, size)
      if type = TYPE_NAMES[name]?
        return type
      end
      raise UnsupportedFormatError.new("unsupported Native type #{name.inspect}")
    end

    private def read_strings(budget : BlockBudget, expanded : AllocationBudget, count : Int32) : Array(String)
      # At least one length byte per element, even for empty strings.
      budget.check_bytes(count.to_i64)
      # One reference array is built here and one is copied into the column.
      charge_expanded(expanded, 2_i64 * instance_sizeof(Array(String)) + 2_i64 * count * sizeof(String))
      Array(String).new(count) do
        size = read_count(budget)
        read_string(budget, expanded, size)
      end
    end

    private def read_column(budget : BlockBudget, expanded : AllocationBudget, name : String, type : ColumnType, rows : Int32) : Column
      count = rows
      if type.offsets?
        budget.charge_bytes(rows.to_i64 * 8)
        # Offsets are built, copied on admission, and read through a bounded
        # scratch buffer of at most 1,024 UInt64 values.
        charge_expanded(expanded, 2_i64 * instance_sizeof(Array(UInt64)) + rows.to_i64 * 16 + Math.min(rows, 1024).to_i64 * 8)
        offsets = ArrayOffsets.read(@io, rows)
        last = offsets.last? || 0_u64
        budget.charge_elements(last)
        count = last.to_i
      end
      if type.nullable?
        charge_expanded(expanded, rows.to_i64 * 2)
        flags = read_buffer(budget, rows)
        raise FormatError.new("invalid Native null flag") unless flags.all? { |flag| flag <= 1 }
      end
      width = type.width
      size = count.to_i64 * width
      raise LimitError.new("Native value buffer exceeds Int32") if size > Int32::MAX
      if type.map?
        budget.check_bytes(count.to_i64 * (1 + Math.max(1, width)))
        keys = read_strings(budget, expanded, count)
      end
      strings = read_strings(budget, expanded, count) if width == 0
      # The input buffer and the owned copy coexist during admission.
      charge_expanded(expanded, size * 2)
      values = read_buffer(budget, size.to_i)
      if type == ColumnType::Bool && !values.all? { |byte| byte <= 1 }
        raise FormatError.new("invalid Native boolean")
      end
      Column.from_buffers(name, type, values, offsets, flags, strings, keys)
    end
  end
end
