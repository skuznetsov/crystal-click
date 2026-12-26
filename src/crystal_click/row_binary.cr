# Headerless RowBinary streams using an explicit ordered schema.
# Readers and writers use caller-owned IO and enforce per-batch limits.
module CrystalClick::RowBinary
  # Headerless, default RowBinary for the same nominal types as Batch.
  #
  # Arrays and maps carry a VarUInt length per row. Map entries remain ordered
  # pairs. A NULL has a flag but no wire value. Its owned physical slot is
  # initialized to zero or the empty string.
  #
  # Limits apply independently to each returned or written batch. The byte
  # limit bounds both wire bytes and the materialized lanes (including one
  # pointer per String), and the element limit covers arrays and maps together.
  # The caller owns the IO. An IO or decoding failure retires the reader.
  class Reader
    include Enumerable(Batch)

    # Ordered schema used to interpret every row.
    getter schema : Schema
    @finished = false
    @failed = false
    @pending : UInt8? = nil

    # The schema is supplied out of band. Each read returns at most batch_rows
    # rows, further bounded by limits.max_rows. EOF between rows is clean.
    def initialize(@io : IO, @schema : Schema, @batch_rows : Int32 = 8192,
                   @limits : Native::Limits = Native::Limits.new)
      raise ArgumentError.new("batch_rows must be positive") unless @batch_rows > 0
      Layout.check_schema(@schema, @limits)
    end

    # Consume the remaining stream, yielding detached batches. A break leaves
    # the next row unread. Exceptions from the block do not retire the reader.
    def each(& : Batch ->) : Nil
      while batch = read
        yield batch
      end
    end

    # Read a complete batch or return nil at EOF. No part of a failed batch
    # is published. A failed reader cannot be reused.
    def read : Batch?
      raise Native::FormatError.new("RowBinary reader failed earlier") if @failed
      return nil if @finished

      target = Math.min(@batch_rows, @limits.max_rows)
      if target == 0
        if @io.read_byte
          raise Native::LimitError.new("RowBinary row limit exceeded")
        end
        @finished = true
        return nil
      end
      wire = Layout.budget(@limits)
      expanded = Layout.budget(@limits)
      columns = Array(ColumnBuilder).new(@schema.size) do |i|
        ColumnBuilder.new(@schema[i])
      end
      rows = 0
      while rows < target
        first = @io.read_byte
        if first.nil?
          @finished = true
          break
        end
        @pending = first
        columns.each { |column| read_cell(column, wire, expanded) }
        rows += 1
      end
      return nil if rows == 0
      Batch.new(columns.map(&.finish))
    rescue ex : IO::EOFError
      @failed = true
      raise Native::FormatError.new("truncated RowBinary row", cause: ex)
    rescue ex
      @failed = true
      raise ex
    end

    private def read_byte(wire : Native::BlockBudget) : UInt8
      wire.charge_bytes(1)
      if byte = @pending
        @pending = nil
        byte
      else
        @io.read_byte || raise IO::EOFError.new
      end
    end

    private def read_varuint(wire : Native::BlockBudget) : UInt64
      value = 0_u64
      10.times do |group|
        byte = read_byte(wire)
        if group == 9 && byte > 1
          raise Native::FormatError.new("RowBinary VarUInt overflow")
        end
        value |= (byte.to_u64 & 0x7f) << (group * 7)
        if byte < 0x80
          if group > 0 && byte == 0
            raise Native::FormatError.new("noncanonical RowBinary VarUInt")
          end
          return value
        end
      end
      raise Native::FormatError.new("RowBinary VarUInt overflow")
    end

    private def read_bytes(size : Int32, wire : Native::BlockBudget) : Bytes
      wire.charge_bytes(size.to_i64)
      bytes = Bytes.new(size)
      return bytes if size == 0
      if first = @pending
        @pending = nil
        bytes[0] = first
        @io.read_fully(bytes[1, size - 1])
      else
        @io.read_fully(bytes)
      end
      bytes
    end

    private def read_string(wire : Native::BlockBudget, expanded : Native::BlockBudget) : String
      size = read_varuint(wire)
      raise Native::LimitError.new("RowBinary string exceeds Int32") if size > Int32::MAX
      expanded.charge_bytes(sizeof(Pointer(Void)).to_i64 + size.to_i64)
      String.new(read_bytes(size.to_i, wire))
    end

    private def read_scalar(column : ColumnBuilder, wire : Native::BlockBudget,
                            expanded : Native::BlockBudget) : Nil
      type = column.type
      if type.width == 0
        column.append_string(read_string(wire, expanded))
      else
        expanded.charge_bytes(type.width.to_i64)
        bytes = read_bytes(type.width, wire)
        if type == ColumnType::Bool && bytes[0] > 1
          raise Native::FormatError.new("invalid RowBinary boolean")
        end
        column.append_bytes(bytes)
      end
    end

    private def read_cell(column : ColumnBuilder, wire : Native::BlockBudget,
                          expanded : Native::BlockBudget) : Nil
      type = column.type
      if type.offsets?
        expanded.charge_bytes(8)
        count = read_varuint(wire)
        wire.charge_elements(count)
        # Each element needs at least one wire byte and one materialized
        # value. Reject impossible lengths before reading or allocating any
        # child slots, including the map keys.
        width = type.width == 0 ? sizeof(Pointer(Void)) : type.width
        expanded.check_bytes(count.to_i64 * (width + (type.map? ? sizeof(Pointer(Void)) : 0)))
        wire_width = type.width == 0 ? 1 : type.width
        wire.check_bytes(count.to_i64 * (wire_width + (type.map? ? 1 : 0)))
        count.to_i.times do
          column.append_key(read_string(wire, expanded)) if type.map?
          read_scalar(column, wire, expanded)
        end
        column.end_array(count)
      elsif type.nullable?
        expanded.charge_bytes(1)
        flag = read_byte(wire)
        raise Native::FormatError.new("invalid RowBinary null flag") if flag > 1
        column.append_null(flag)
        if flag == 1
          if type.width == 0
            expanded.charge_bytes(sizeof(Pointer(Void)).to_i64)
            column.append_string("")
          else
            expanded.charge_bytes(type.width.to_i64)
            column.append_bytes(Bytes.new(type.width, 0_u8))
          end
        else
          read_scalar(column, wire, expanded)
        end
      else
        read_scalar(column, wire, expanded)
      end
    end
  end

  # Writes headerless batches using a fixed, ordered schema. Validation and
  # encoding finish before the first sink write. A sink failure may leave a
  # prefix visible and retires the writer. The caller owns and flushes the IO.
  class Writer
    # Ordered schema required by every write.
    getter schema : Schema
    @failed = false

    # Bind the exact schema and limits for all subsequent writes.
    def initialize(@io : IO, @schema : Schema, @limits : Native::Limits = Native::Limits.new)
      Layout.check_schema(@schema, @limits)
    end

    # Append one batch. Schema or limit rejection leaves the sink untouched
    # and the writer reusable. A zero-row batch emits no bytes.
    def write(batch : Batch) : Nil
      raise Native::FormatError.new("RowBinary writer failed earlier") if @failed
      raise Native::FormatError.new("RowBinary schema changed") unless batch.schema == @schema
      @limits.check_shape(batch.column_count, batch.row_count)
      output = encode(batch)
      begin
        @io.write(output.to_slice) unless output.size == 0
      rescue ex
        @failed = true
        raise ex
      end
    end

    private def encode(batch : Batch) : IO::Memory
      # Check the size of the physical lanes before copying them. In
      # particular, a rejected large batch must not allocate its full payload.
      slots = Layout.budget(@limits)
      elements = Layout.budget(@limits)
      batch.each_column do |column|
        type = column.type
        slots.charge_bytes(column.row_count.to_i64 * 8) if type.offsets?
        elements.charge_elements(column.value_count.to_u64) if type.offsets?
        slots.charge_bytes(column.row_count.to_i64) if type.nullable?
        width = type.width == 0 ? sizeof(Pointer(Void)) : type.width
        slots.charge_bytes(column.value_count.to_i64 * width)
        slots.charge_bytes(column.value_count.to_i64 * sizeof(Pointer(Void))) if type.map?
      end
      wire = Layout.budget(@limits)
      expanded = Layout.budget(@limits)
      columns = Array(ColumnData).new(batch.column_count) { |i| ColumnData.new(batch[i]) }
      output = IO::Memory.new
      batch.row_count.times do |row|
        columns.each { |column| write_cell(output, column, row, wire, expanded) }
      end
      output
    end

    private def write_bytes(output : IO, bytes : Bytes, wire : Native::BlockBudget) : Nil
      wire.charge_bytes(bytes.size.to_i64)
      output.write(bytes)
    end

    private def write_varuint(output : IO, value : UInt64, wire : Native::BlockBudget) : Nil
      while value >= 0x80
        wire.charge_bytes(1)
        output.write_byte(((value & 0x7f) | 0x80).to_u8)
        value >>= 7
      end
      wire.charge_bytes(1)
      output.write_byte(value.to_u8)
    end

    private def write_string(output : IO, text : String, wire : Native::BlockBudget,
                             expanded : Native::BlockBudget) : Nil
      expanded.charge_bytes(sizeof(Pointer(Void)).to_i64 + text.bytesize)
      write_varuint(output, text.bytesize.to_u64, wire)
      write_bytes(output, text.to_slice, wire)
    end

    private def write_scalar(output : IO, column : ColumnData, index : Int32,
                             wire : Native::BlockBudget, expanded : Native::BlockBudget) : Nil
      if column.type.width == 0
        write_string(output, column.text(index), wire, expanded)
      else
        width = column.type.width
        expanded.charge_bytes(width.to_i64)
        write_bytes(output, column.values[index * width, width], wire)
      end
    end

    private def write_cell(output : IO, column : ColumnData, row : Int32,
                           wire : Native::BlockBudget, expanded : Native::BlockBudget) : Nil
      type = column.type
      if type.offsets?
        expanded.charge_bytes(8)
        first = row == 0 ? 0_u64 : column.offsets.not_nil![row - 1]
        last = column.offsets.not_nil![row]
        count = last - first
        wire.charge_elements(count)
        write_varuint(output, count, wire)
        count.to_i.times do |i|
          index = (first + i.to_u64).to_i
          write_string(output, column.key(index), wire, expanded) if type.map?
          write_scalar(output, column, index, wire, expanded)
        end
      elsif type.nullable?
        expanded.charge_bytes(1)
        flag = column.nulls.not_nil![row]
        wire.charge_bytes(1)
        output.write_byte(flag)
        if flag == 1
          expanded.charge_bytes(type.width == 0 ? sizeof(Pointer(Void)).to_i64 : type.width.to_i64)
        else
          write_scalar(output, column, row, wire, expanded)
        end
      else
        write_scalar(output, column, row, wire, expanded)
      end
    end
  end

  # :nodoc:
  private module Layout
    # Crystal's IO::Memory and array/slice indices are Int32. Keep both
    # accounting domains within the representable size even with larger limits.
    def self.budget(limits : Native::Limits) : Native::BlockBudget
      bounded = Native::Limits.new(max_array_elements: limits.max_array_elements,
        max_block_bytes: Math.min(limits.max_block_bytes, Int32::MAX.to_i64))
      Native::BlockBudget.new(bounded)
    end

    def self.check_schema(schema : Schema, limits : Native::Limits) : Nil
      limits.check_shape(schema.size, 0)
      types = ColumnType.values
      schema.size.times do |i|
        field = schema[i]
        limits.check_name(field.name.bytesize)
        raise UnsupportedFormatError.new("unsupported RowBinary type at column #{i}") unless types.includes?(field.type)
      end
    end
  end

  # :nodoc:
  private class ColumnBuilder
    getter type : ColumnType
    @values = IO::Memory.new
    @nulls = IO::Memory.new
    @offsets = [] of UInt64
    @strings = [] of String
    @keys = [] of String
    @elements = 0_u64

    def initialize(@field : Field)
      @type = @field.type
    end

    def append_bytes(bytes : Bytes) : Nil
      @values.write(bytes)
    end

    def append_string(text : String) : Nil
      @strings << text
    end

    def append_key(text : String) : Nil
      @keys << text
    end

    def append_null(flag : UInt8) : Nil
      @nulls.write_byte(flag)
    end

    def end_array(count : UInt64) : Nil
      @elements += count
      @offsets << @elements
    end

    def finish : Column
      Column.from_buffers(@field.name, @type, @values.to_slice,
        @type.offsets? ? @offsets : nil, @type.nullable? ? @nulls.to_slice : nil,
        @type.width == 0 ? @strings : nil, @type.map? ? @keys : nil)
    end
  end

  # :nodoc:
  private class ColumnData
    getter type : ColumnType
    getter values : Bytes
    getter offsets : Array(UInt64)?
    getter nulls : Bytes?
    @strings = [] of String

    def initialize(column : Column)
      @type = column.type
      @values = column.values
      @offsets = column.offsets
      @nulls = column.null_map
      column.each_string { |text| @strings << text }
      @count = column.value_count
    end

    def key(index : Int32) : String
      @strings[index]
    end

    def text(index : Int32) : String
      @strings[(@type.map? ? @count : 0) + index]
    end
  end
end
