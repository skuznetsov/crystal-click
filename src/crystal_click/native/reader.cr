require "./receive_slabs"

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
    @backing : String?
    @finished = false
    @failed = false

    # Read from caller-owned IO. Each block is bounded by limits. An optional
    # shared allocation budget also bounds cumulative decoded buffers across
    # blocks and readers. Failed reads can consume that budget.
    # Mutable IO is isolated. Short strings already buffered by IO are packed
    # into private slabs after checking their lengths. On a stream the
    # reader can combine a payload and the first byte of the next length
    # in that column. A successful read stops at the exact block boundary.
    # IO may return short reads and needs no seek or stable backing store.
    def initialize(@io : IO, @limits : Limits = Limits.new, *, @allocation_budget : AllocationBudget? = nil)
    end

    # Read a frozen Native stream without copying its payload lanes. The
    # String can contain arbitrary binary data. Every returned column keeps
    # the input alive independently, including after reader failure or EOF.
    # For mutable input use the IO overload, which isolates decoded values.
    def initialize(data : String, @limits : Limits = Limits.new, *, @allocation_budget : AllocationBudget? = nil)
      @backing = data
      @io = IO::Memory.new(data)
    end

    # :nodoc:
    # HTTP checks its block ceiling before beginning the next decode.
    def buffered_end? : Bool
      io = @io.as(IO::Memory)
      io.pos == io.size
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
    def read_packet_block(*, custom_serialization : Bool = false, layout : Schema? = nil) : Batch?
      read_block(packet: true, custom_serialization: custom_serialization, layout: layout)
    end

    private def read_block(*, packet : Bool, custom_serialization : Bool = false, layout : Schema? = nil) : Batch?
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
      input = @io.as?(ReceiveSlabs)
      count.times do |ordinal|
        if input && !input.pending? && layout && layout.size == count && budget.remaining_bytes > 0
          prefetch_header(input, layout[ordinal], rows, custom_serialization)
        end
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
        bound_tail = packet && ordinal > 0 && ordinal + 1 == count && type == ColumnType::String &&
                     columns.first.values_view.size > ReceiveSlabs::CAPACITY
        columns << read_column(budget, expanded, name, type, rows, bound_tail)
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

    # A full speculative slab before a large physical lane would be
    # copied straight into its dedicated allocation. Predict only short
    # headers with one-byte name and type lengths. Always parse the wire.
    private def prefetch_header(input : ReceiveSlabs, field : Field, rows : Int32, custom : Bool) : Nil
      type = field.type
      width = type.offsets? ? 8 : (type.nullable? ? 1 : type.width)
      return if rows.to_i64 * width <= ReceiveSlabs::CAPACITY || field.name.bytesize >= 128
      input.prefetch_at_most(field.name.bytesize + field.type_name.bytesize + 2 + (custom ? 1 : 0))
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
      if input = @io.as?(ReceiveSlabs)
        return input.take_bytes(size)
      end
      if backing = @backing
        input = @io.as(IO::Memory)
        start = input.pos
        raise IO::EOFError.new if size > input.size - start
        input.pos = start + size
        return backing.to_slice[start, size]
      end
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
    # separately using the conservative compatibility charge below.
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

    # Inspect only complete, single-byte length records already buffered by IO.
    # Leave the cursor and budgets unchanged on a miss. Longer VarUInts,
    # incomplete records and IO without peek use the streaming decoder.
    private def read_short_strings(input : IO, budget : BlockBudget, expanded : AllocationBudget, count : Int32) : Column::StringLane?
      source = input.peek || return nil
      return nil if source.size < count
      available = Math.min(source.size.to_i64, budget.remaining_bytes)
      finish = 0
      nonempty = 0
      count.times do
        return nil if finish >= available
        length = source[finish].to_i
        return nil if length >= 128 || length >= available - finish
        nonempty += 1 if length > 0
        finish += length + 1
      end
      # Each record has one length byte. Only the packed payload escapes
      # mutable input. Its exact size is known before the first allocation.
      payload = finish - count
      budget.charge_bytes(finish.to_i64)
      charge_expanded(expanded, payload.to_i64 + nonempty.to_i64 * (String::HEADER_SIZE + 1))
      lane = Column::StringLane.new(count, false)
      buffer = Bytes.empty
      cursor = offset = 0
      count.times do |i|
        length = source[cursor].to_i
        if length > buffer.size - offset
          # Never pin a whole mutable block for one short escaped view.
          # A rollover wastes at most 126 bytes per full 16 KiB slab,
          # covered by the nonempty slot charges above.
          remaining = payload - (cursor - i)
          buffer = Bytes.new(Math.min(remaining, ReceiveSlabs::CAPACITY))
          offset = 0
        end
        buffer[offset, length].copy_from(source[cursor + 1, length])
        lane.append(i, buffer, offset, length)
        offset += length
        cursor += length + 1
      end
      # The next IO operation may immediately invalidate the peek.
      input.skip(finish)
      lane.wire_bytes = finish.to_i64
      lane
    end

    private def read_strings(budget : BlockBudget, expanded : AllocationBudget, count : Int32, bound_tail : Bool = false) : Column::StringLane
      # Even empty strings need one length byte. Keep the conservative S8
      # reference and payload charges independent of index compression.
      budget.check_bytes(count.to_i64)
      charge_expanded(expanded, 2_i64 * instance_sizeof(Array(String)) + count.to_i64 * Math.max(sizeof(Bytes), 2 * sizeof(String)))
      input = @io
      backing = @backing
      if input.is_a?(ReceiveSlabs)
        return read_slab_strings(input, budget, expanded, count, bound_tail)
      end
      unless backing
        if count > 0 && (packed = read_short_strings(input, budget, expanded, count))
          return packed
        end
        return read_stream_strings(input, budget, expanded, count)
      end
      before = budget.remaining_bytes
      lane = Column::StringLane.new(count, true)
      memory = input.as(IO::Memory)
      count.times do |i|
        size = read_count(budget)
        budget.charge_bytes(size.to_i64)
        charge_expanded(expanded, size.to_i64 + String::HEADER_SIZE + 1) if size > 0
        start = memory.pos
        memory.skip(size)
        lane.append(i, backing.to_slice, start, size)
      end
      lane.wire_bytes = before - budget.remaining_bytes
      lane
    end

    # Scan only complete, canonical one-byte lengths in the current slab.
    # At a split, long prefix or budget boundary the scalar decoder handles
    # exactly one slot, including its normal error and charge order.
    private def read_slab_strings(input : ReceiveSlabs, budget : BlockBudget, expanded : AllocationBudget, count : Int32, bound_tail : Bool) : Column::StringLane
      before = budget.remaining_bytes
      lane = Column::StringLane.new(count, true, compact: true)
      i = 0
      while i < count
        if input.pending?
          input.consume_buffered do |buffer, start, filled|
            stop = start + Math.min(filled - start, budget.remaining_bytes).to_i
            allowance = expanded.remaining_bytes
            if shared = @allocation_budget
              allowance = Math.min(allowance, shared.remaining_bytes)
            end
            charged = 0_i64
            pos = start
            while i < count && pos < stop
              size = buffer[pos].to_i
              break if size >= 128 || size >= stop - pos
              if size > 0
                cost = size + String::HEADER_SIZE + 1
                break if charged + cost > allowance
                charged += cost
              end
              # No refill or scalar slot can intervene inside this loop.
              # Even an empty value advances pos past its length byte.
              lane.append(i, buffer, pos + 1, size, same_segment: pos != start)
              pos += size + 1
              i += 1
            end
            budget.charge_bytes((pos - start).to_i64)
            charge_expanded(expanded, charged)
            pos
          end
          break if i == count
        end
        # Even empty strings need one byte each. Request a larger window
        # only when at least one ordinary slab of prefixes remains.
        if count - i >= ReceiveSlabs::CAPACITY && budget.remaining_bytes >= ReceiveSlabs::STRING_WINDOW
          input.prepare_string_window
        elsif bound_tail && !input.pending? && i > 0 && budget.remaining_bytes > 0
          # Limit the last refill to avoid pulling in the next large lane.
          # Estimate from complete slots, allowing room for a short header.
          # A miss only changes the read size. Never skip a prefix.
          used = before - budget.remaining_bytes
          # The product of two nonnegative Int32 values fits in Int64.
          if ReceiveSlabs::CAPACITY <= used <= Int32::MAX
            window = used * (count - i) // i + 128
            if window < ReceiveSlabs::CAPACITY
              input.prefetch_at_most(window.to_i)
              bound_tail = false
            end
          end
        end
        size = read_count(budget)
        budget.charge_bytes(size.to_i64)
        charge_expanded(expanded, size.to_i64 + String::HEADER_SIZE + 1) if size > 0
        region, start = input.take_region(size)
        lane.append(i, region, start, size)
        i += 1
      end
      lane.wire_bytes = before - budget.remaining_bytes
      lane
    end

    # Caller-owned IO cannot escape. Pack payloads in private slabs,
    # allocating only from the cumulative allowance already admitted.
    private def read_stream_strings(input : IO, budget : BlockBudget, expanded : AllocationBudget, count : Int32) : Column::StringLane
      before = budget.remaining_bytes
      lane = Column::StringLane.new(count, false)
      buffer = Bytes.empty
      offset = 0
      allowance = 0_i64
      first = nil
      count.times do |i|
        size = read_count(budget, first)
        budget.charge_bytes(size.to_i64)
        first = nil
        if size > 0
          charge = size.to_i64 + String::HEADER_SIZE + 1
          charge_expanded(expanded, charge)
          allowance += charge
          if size > buffer.size - offset
            capacity = Math.max(size, Math.min(allowance, ReceiveSlabs::CAPACITY.to_i64).to_i)
            buffer = Bytes.new(capacity)
            allowance -= capacity
            offset = 0
          end
          # Only the next slot's first length byte may share this read.
          # It occupies spare space outside the published slot. Capture
          # it by value before reusing the tail. The next read_count
          # charges it and validates any continuation bytes as usual.
          if i + 1 < count && size < buffer.size - offset && budget.remaining_bytes > 0
            input.read_fully(buffer[offset, size + 1])
            first = buffer[offset + size]
          else
            input.read_fully(buffer[offset, size])
          end
        end
        lane.append(i, buffer, offset, size)
        offset += size
      end
      lane.wire_bytes = before - budget.remaining_bytes
      lane
    end

    private def read_column(budget : BlockBudget, expanded : AllocationBudget, name : String, type : ColumnType, rows : Int32, bound_tail : Bool) : Column
      count = rows
      if type.offsets?
        # Keep the historical logical allowance, including offset scratch.
        bytes = rows.to_i64 * 8
        raise LimitError.new("Native offset buffer exceeds Int32") if bytes > Int32::MAX
        charge_expanded(expanded, 2_i64 * instance_sizeof(Array(UInt64)) + rows.to_i64 * 16 + Math.min(rows, 1024).to_i64 * 8)
        offsets = Column::WireOffsets.new(read_buffer(budget, bytes.to_i))
        previous = 0_u64
        offsets.each do |offset|
          raise FormatError.new("decreasing Native array offsets") if offset < previous
          previous = offset
        end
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
      strings = read_strings(budget, expanded, count, bound_tail) if width == 0
      # Keep the same logical ceiling for both stream and retained input.
      charge_expanded(expanded, size * 2)
      values = read_buffer(budget, size.to_i)
      if type == ColumnType::Bool && !values.all? { |byte| byte <= 1 }
        raise FormatError.new("invalid Native boolean")
      end
      Column.from_owned(name, type, values, offsets, flags, strings, keys, @backing)
    end
  end
end
