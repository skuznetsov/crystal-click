require "./string_lane"

module CrystalClick
  # The wire name is nominal, even for physically identical representations.
  enum ColumnType
    UInt8
    ArrayUInt8
    NullableUInt8
    UInt16
    UInt32
    UInt64
    UInt128
    Int8
    Int16
    Int32
    Int64
    Int128
    Float32
    Float64
    Bool
    String
    NullableString
    NullableUInt64
    ArrayString
    ArrayUInt64
    MapStringUInt64
    MapStringString

    # Return the canonical ClickHouse type name used in Native headers.
    def type_name : ::String
      case self
      when ArrayUInt8      then "Array(UInt8)"
      when ArrayUInt64     then "Array(UInt64)"
      when ArrayString     then "Array(String)"
      when NullableUInt8   then "Nullable(UInt8)"
      when NullableUInt64  then "Nullable(UInt64)"
      when NullableString  then "Nullable(String)"
      when MapStringUInt64 then "Map(String, UInt64)"
      when MapStringString then "Map(String, String)"
      else                      to_s
      end
    end

    # True when values have a separate null-flag lane.
    def nullable? : ::Bool
      self == NullableUInt8 || self == NullableUInt64 || self == NullableString
    end

    # True when the column contains ordered key and value pairs.
    def map? : ::Bool
      self == MapStringUInt64 || self == MapStringString
    end

    # True when row ends index a flattened array or map lane.
    def offsets? : ::Bool
      map? || self == ArrayUInt8 || self == ArrayUInt64 || self == ArrayString
    end

    # Fixed value bytes per element. Strings are length-prefixed separately.
    def width : ::Int32
      case self
      in UInt8, Int8, Bool, ArrayUInt8, NullableUInt8                         then 1
      in UInt16, Int16                                                        then 2
      in UInt32, Int32, Float32                                               then 4
      in UInt64, Int64, Float64, ArrayUInt64, NullableUInt64, MapStringUInt64 then 8
      in UInt128, Int128                                                      then 16
      in String, ArrayString, NullableString, MapStringString                 then 0
      end
    end
  end

  # A column name and its exact ClickHouse type at one schema position.
  # Names may repeat. Use the ordinal to distinguish duplicate names.
  record Field, name : String, type : ColumnType do
    delegate type_name, to: type
  end

  # An ordered schema can outlive a batch without retaining its data buffers.
  class Schema
    @fields : Array(Field)

    # Copy ordered metadata from columns without retaining their values.
    def initialize(columns : Array(Column))
      @fields = columns.map(&.field)
    end

    # Declare an ordered schema without allocating a dummy data batch. This
    # is required for headerless RowBinary input. Names may repeat by ordinal.
    def initialize(fields : Array(Field))
      raise ArgumentError.new("a schema needs at least one field") if fields.empty?
      @fields = fields.dup
    end

    # Materialize an owned zero-row header, preserving all nested lanes and
    # duplicate names. Useful when a query yields metadata without any rows.
    def empty_batch : Batch
      Batch.new(@fields.map do |field|
        type = field.type
        Column.from_buffers(field.name, type, Bytes.empty,
          offsets: type.offsets? ? [] of UInt64 : nil,
          null_map: type.nullable? ? Bytes.empty : nil,
          strings: type.width == 0 ? [] of String : nil,
          keys: type.map? ? [] of String : nil)
      end)
    end

    def_equals_and_hash @fields
    delegate size, to: @fields

    # Return the field at this ordinal. Negative indices count from the end.
    def [](ordinal : Int) : Field
      @fields[ordinal]
    end

    # Find a unique name. Raises KeyError for missing or duplicate names.
    def index(name : String) : Int32
      found = nil
      @fields.each_with_index do |field, i|
        next unless field.name == name
        raise KeyError.new("ambiguous column #{name.inspect}") if found
        found = i
      end
      found || raise KeyError.new("unknown column #{name.inspect}")
    end
  end

  # Owned or retained physical lanes. Integer and floating point lanes use the
  # exact little-endian payload. A column can outlive its batch and reader.
  # Read-only views share the backing storage. Retaining one can pin the whole
  # input slab. Use the detached accessors for independent mutable copies.
  #
  # With Native TCP and TLS, a live slice (even a sub-slice) keeps its
  # receive storage alive across later queries and client shutdown. There
  # is no release call. Keep the Slice itself if native code uses a pointer.
  # A short string can pin a 16 KiB slab or a 64 KiB buffer in a long
  # string lane. A value spanning windows can have its own allocation.
  # To cache a small part of a large lane, use `column.string_view(i).dup`
  # or `column.values_view[start, count].dup` and drop the original views.
  # The SDK may recycle unreachable 16, 64 and 512 KiB buffers after GC.
  class Column
    getter field : Field
    delegate name, type, type_name, to: field
    getter payload_bytes : Int64
    @row_count : Int32
    @value_count : Int32

    # :nodoc:
    # Wire offsets need not be aligned on a machine word. Decode in place.
    struct WireOffsets
      include Indexable(UInt64)
      getter bytes : Bytes

      def initialize(@bytes : Bytes)
        raise ArgumentError.new("invalid offset lane") unless @bytes.size % 8 == 0
      end

      def size : Int32
        @bytes.size // 8
      end

      def unsafe_fetch(index : Int) : UInt64
        IO::ByteFormat::LittleEndian.decode(UInt64, @bytes[index * 8, 8])
      end
    end

    private alias Strings = Array(String) | StringLane
    private alias Ends = Array(UInt64) | WireOffsets

    # Retain the allocation base as well as interior pointers, even if only
    # one column escapes the callback. A live slice pins its receive storage.
    private def initialize(@field : Field, @values : Bytes, @offsets : Ends? = nil,
                           @null_map : Bytes? = nil, @strings : Strings? = nil,
                           @keys : Strings? = nil, @backing : String? = nil)
      # Lane sizes cannot change after construction. Resolve the different
      # internal representations once, outside the per-cell bounds check.
      @value_count = @strings.try(&.size) || @values.size // type.width
      @row_count = @offsets.try(&.size) || @value_count
      @payload_bytes = prefix_bytes(row_count)
    end

    # :nodoc:
    # Account for a completed prefix if a row callback fails mid-batch.
    def prefix_bytes(rows : Int32) : Int64
      raise IndexError.new unless 0 <= rows <= row_count
      count = rows
      size = 0_i64
      if offsets = @offsets
        count = rows == 0 ? 0 : offsets[rows - 1].to_i
        size += rows.to_i64 * 8
      end
      size += rows if @null_map
      size += count.to_i64 * type.width
      {@keys, @strings}.each do |strings|
        next unless strings
        if strings.is_a?(StringLane) && count == strings.size
          size += strings.wire_bytes
          next
        end
        count.times do |i|
          length = bytes_of(strings[i]).size
          size += length.to_i64 + 1
          while length >= 128
            size += 1
            length >>= 7
          end
        end
      end
      size
    end

    # :nodoc:
    # Validate the relationship between all lanes, including under NULL.
    def self.from_buffers(name : String, type : ColumnType, values : Bytes,
                          offsets : Array(UInt64)? = nil, null_map : Bytes? = nil,
                          strings : Array(String)? = nil, keys : Array(String)? = nil) : self
      validate_lanes(type, values, offsets, null_map, strings, keys)
      new(Field.new(name, type), values.dup, offsets.try(&.dup), null_map.try(&.dup), strings.try(&.dup), keys.try(&.dup))
    end

    # :nodoc:
    # Decoder-only ownership transfer. Destinations are fresh private allocations
    # or read-only slices of backing. No producer may mutate them after this call.
    def self.from_owned(name : String, type : ColumnType, values : Bytes,
                        offsets : Ends?, null_map : Bytes?, strings : Strings?, keys : Strings?,
                        backing : String? = nil) : self
      validate_lanes(type, values, offsets, null_map, strings, keys)
      new(Field.new(name, type), values, offsets, null_map, strings, keys, backing)
    end

    private def self.validate_lanes(type, values, offsets, null_map, strings, keys) : Nil
      width = type.width
      unless type.offsets? == !offsets.nil? && type.nullable? == !null_map.nil? &&
             type.map? == !keys.nil? && (width == 0) == !strings.nil?
        raise ArgumentError.new("wrong buffers for #{type.type_name}")
      end
      if width == 0 ? !values.empty? : values.size % width != 0
        raise ArgumentError.new("invalid physical value size")
      end
      count = strings.try(&.size) || values.size // width
      raise ArgumentError.new("map key count mismatch") if keys && keys.size != count
      if offsets
        previous = 0_u64
        offsets.each do |offset|
          raise ArgumentError.new("decreasing array offsets") if offset < previous
          previous = offset
        end
        raise ArgumentError.new("array offsets do not cover values") unless previous == count
      end
      if null_map
        raise ArgumentError.new("null map and value counts differ") unless null_map.size == count
        raise ArgumentError.new("invalid null flag") unless null_map.all? { |flag| flag <= 1 }
      end
      if type == ColumnType::Bool && !values.all? { |byte| byte <= 1 }
        raise ArgumentError.new("invalid boolean")
      end
    end

    # Copy one byte per row into an owned UInt8 column.
    def self.uint8(name : String, values : Bytes) : self
      from_buffers(name, ColumnType::UInt8, values)
    end

    # Copy flattened bytes and cumulative row ends. Ends must be monotone and
    # the last must equal the number of bytes.
    def self.array_uint8(name : String, offsets : Array(UInt64), values : Bytes) : self
      from_buffers(name, ColumnType::ArrayUInt8, values, offsets)
    end

    # Copy equal-length flags and values. Flags must be 0 or 1 and values
    # include a physical slot for every NULL row.
    def self.nullable_uint8(name : String, null_map : Bytes, values : Bytes) : self
      from_buffers(name, ColumnType::NullableUInt8, values, null_map: null_map)
    end

    private def self.pack(values : Array(T)) : Bytes forall T
      width = sizeof(T)
      buffer = Bytes.new(values.size * width)
      values.each_with_index do |value, i|
        IO::ByteFormat::LittleEndian.encode(value, buffer[i * width, width])
      end
      buffer
    end

    {% for t in [UInt16, UInt32, UInt64, UInt128, Int8, Int16, Int32, Int64, Int128, Float32, Float64] %}
      # Encode each value as an owned little-endian fixed-width slot.
      def self.{{t.stringify.downcase.id}}(name : String, values : Array({{t}})) : self
        new(Field.new(name, ColumnType::{{t}}), pack(values))
      end
    {% end %}

    # Encode each Boolean as one owned byte.
    def self.bool(name : String, values : Array(Bool)) : self
      new(Field.new(name, ColumnType::Bool), Bytes.new(values.size) { |i| values[i] ? 1_u8 : 0_u8 })
    end

    # Copy the array of immutable strings, preserving arbitrary byte content.
    def self.string(name : String, values : Array(String)) : self
      new(Field.new(name, ColumnType::String), Bytes.empty, strings: values.dup)
    end

    # Build a null map and string slots, using an empty physical slot for NULL.
    def self.nullable_string(name : String, values : Array(String?)) : self
      flags = Bytes.new(values.size) { |i| values[i].nil? ? 1_u8 : 0_u8 }
      new(Field.new(name, ColumnType::NullableString), Bytes.empty, null_map: flags, strings: values.map { |v| v || "" })
    end

    # Build a null map and little-endian slots, using zero for NULL.
    def self.nullable_uint64(name : String, values : Array(UInt64?)) : self
      flags = Bytes.new(values.size) { |i| values[i].nil? ? 1_u8 : 0_u8 }
      new(Field.new(name, ColumnType::NullableUInt64), pack(values.map { |v| v || 0_u64 }), null_map: flags)
    end

    private def self.flatten(rows : Array(Array(T))) forall T
      values = [] of T
      ends = rows.map do |row|
        values.concat(row)
        values.size.to_u64
      end
      {ends, values}
    end

    # Flatten rows into little-endian values and cumulative row ends.
    def self.array_uint64(name : String, rows : Array(Array(UInt64))) : self
      ends, values = flatten(rows)
      new(Field.new(name, ColumnType::ArrayUInt64), pack(values), offsets: ends)
    end

    # Flatten string rows while preserving order and empty arrays.
    def self.array_string(name : String, rows : Array(Array(String))) : self
      ends, values = flatten(rows)
      new(Field.new(name, ColumnType::ArrayString), Bytes.empty, offsets: ends, strings: values)
    end

    # Flatten ordered key/value pairs. Repeated keys remain distinct.
    def self.map_string_uint64(name : String, rows : Array(Array(Tuple(String, UInt64)))) : self
      ends, pairs = flatten(rows)
      new(Field.new(name, ColumnType::MapStringUInt64), pack(pairs.map(&.[1])), offsets: ends, keys: pairs.map(&.[0]))
    end

    # Flatten ordered string pairs. Repeated keys and raw bytes are preserved.
    def self.map_string_string(name : String, rows : Array(Array(Tuple(String, String)))) : self
      ends, pairs = flatten(rows)
      new(Field.new(name, ColumnType::MapStringString), Bytes.empty, offsets: ends, strings: pairs.map(&.[1]), keys: pairs.map(&.[0]))
    end

    # Number of logical rows, including NULL and empty-array rows.
    def row_count : Int32
      @row_count
    end

    # Number of physical value slots after flattening arrays and maps.
    def value_count : Int32
      @value_count
    end

    # Return detached fixed-width bytes, including physical slots under NULL.
    def values : Bytes
      @values.dup
    end

    # Return detached cumulative row ends, or nil for non-nested columns.
    def offsets : Array(UInt64)?
      @offsets.try { |ends| ends.is_a?(WireOffsets) ? ends.to_a : ends.dup }
    end

    # Return detached null flags, or nil for non-nullable columns.
    def null_map : Bytes?
      @null_map.try(&.dup)
    end

    # Borrow the read-only little-endian value lane, including slots under
    # NULL. String payloads have a separate variable-width lane.
    def values_view : Bytes
      readonly(@values)
    end

    # Borrow the read-only null flags, or nil for a non-nullable column.
    def null_map_view : Bytes?
      @null_map.try { |flags| readonly(flags) }
    end

    # Return the bytes of a physical string slot without building a String.
    # Array and Map slots are flattened. Inspect null_map_view for NULLs.
    # The Native decoder keeps equal-width values by stride and uses
    # segment-relative ends for varying lengths. This accessor shares the
    # payload. Logical String access can allocate a new String each time.
    # Raises ArgumentError for a non-string value lane and IndexError for
    # an invalid slot. The read-only slice can outlive this column.
    def string_view(slot : Int) : Bytes
      lane = @strings || raise ArgumentError.new("column has no string values")
      bytes_of(lane[slot])
    end

    # Borrow one flattened Map key as read-only bytes. Duplicate keys and
    # input order are preserved. Raises ArgumentError for a non-Map column.
    def key_view(slot : Int) : Bytes
      lane = @keys || raise ArgumentError.new("column has no map keys")
      bytes_of(lane[slot])
    end

    # Yield read-only string payloads in physical slot order without building
    # Strings. For a full scan this visits each Native segment once. Use
    # `#string_view` for random access. Array and Map values are flattened.
    # Nullable strings include the payload under each NULL. Check `#null_map_view`
    # to distinguish those slots. A slice may outlive the query and column.
    # Raises ArgumentError if the column has no string value lane.
    def each_string_view(& : Bytes ->) : Nil
      lane = @strings || raise ArgumentError.new("column has no string values")
      lane.each { |value| yield bytes_of(value) }
    end

    # Yield read-only Map key payloads in flattened order, including duplicates.
    # Use `#offsets` to locate row boundaries and `#key_view` for random access.
    # Like `#each_string_view`, each traversal is independent and the slices may
    # outlive the column. Raises ArgumentError for a non-Map column.
    def each_key_view(& : Bytes ->) : Nil
      lane = @keys || raise ArgumentError.new("column has no map keys")
      lane.each { |value| yield bytes_of(value) }
    end

    private def readonly(bytes : Bytes) : Bytes
      Bytes.new(bytes.to_unsafe, bytes.size, read_only: true)
    end

    private def bytes_of(value : String | Bytes) : Bytes
      value.is_a?(String) ? value.to_slice : readonly(value)
    end

    private def text(value : String | Bytes) : String
      value.is_a?(String) ? value : String.new(value)
    end

    # :nodoc:
    def each_string(& : String ->) : Nil
      @keys.try &.each { |s| yield text(s) }
      @strings.try &.each { |s| yield text(s) }
    end

    private def unpack(index : Int, target : T.class) : T forall T
      IO::ByteFormat::LittleEndian.decode(T, @values[index * sizeof(T), sizeof(T)])
    end

    # Decode one logical value. NULL returns nil and array/map results are
    # detached. Raises IndexError for an out-of-range row.
    def [](row : Int)
      raise IndexError.new unless 0 <= row < row_count
      return nil if (flags = @null_map) && flags[row] == 1
      if ends = @offsets
        first = row == 0 ? 0 : ends[row - 1].to_i
        size = ends[row].to_i - first
        case type
        when ColumnType::ArrayUInt8  then return @values[first, size].dup
        when ColumnType::ArrayUInt64 then return Array(UInt64).new(size) { |i| unpack(first + i, UInt64) }
        when ColumnType::ArrayString then return Array(String).new(size) { |i| text(@strings.not_nil![first + i]) }
        when ColumnType::MapStringUInt64
          return Array.new(size) { |i| {text(@keys.not_nil![first + i]), unpack(first + i, UInt64)} }
        when ColumnType::MapStringString
          return Array.new(size) { |i| {text(@keys.not_nil![first + i]), text(@strings.not_nil![first + i])} }
        end
      end
      case type
      when ColumnType::UInt8, ColumnType::NullableUInt8   then @values[row]
      when ColumnType::UInt64, ColumnType::NullableUInt64 then unpack(row, UInt64)
      when ColumnType::String, ColumnType::NullableString then text(@strings.not_nil![row])
      when ColumnType::Bool                               then @values[row] == 1
      when ColumnType::UInt16                             then unpack(row, UInt16)
      when ColumnType::UInt32                             then unpack(row, UInt32)
      when ColumnType::UInt128                            then unpack(row, UInt128)
      when ColumnType::Int8                               then unpack(row, Int8)
      when ColumnType::Int16                              then unpack(row, Int16)
      when ColumnType::Int32                              then unpack(row, Int32)
      when ColumnType::Int64                              then unpack(row, Int64)
      when ColumnType::Int128                             then unpack(row, Int128)
      when ColumnType::Float32                            then unpack(row, Float32)
      when ColumnType::Float64                            then unpack(row, Float64)
      else                                                     raise ArgumentError.new("missing array offsets")
      end
    end
  end

  # One or more equal-length, ordered columns. Duplicate names require ordinals.
  class Batch
    getter schema : Schema
    getter row_count : Int32
    @columns : Array(Column)

    # Snapshot the column list and validate equal row counts. Empty lists or
    # unequal lengths raise ArgumentError. Columns may have duplicate names.
    def initialize(columns : Array(Column))
      raise ArgumentError.new("a batch needs at least one column") if columns.empty?
      @columns = columns.dup
      @row_count = @columns.first.row_count
      unless @columns.all? { |column| column.row_count == @row_count }
        raise ArgumentError.new("column row counts differ")
      end
      @schema = Schema.new(@columns)
    end

    # Number of columns in ordinal order.
    def column_count : Int32
      @columns.size
    end

    # Return the column at this ordinal. Negative indices count from the end.
    def [](ordinal : Int) : Column
      @columns[ordinal]
    end

    # Return a uniquely named column. Missing or duplicate names raise KeyError.
    def [](name : String) : Column
      @columns[@schema.index(name)]
    end

    # Yield columns in schema order, including repeated names.
    def each_column(& : Column ->) : Nil
      @columns.each { |column| yield column }
    end
  end
end
