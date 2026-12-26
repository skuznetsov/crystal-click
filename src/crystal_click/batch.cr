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

    def nullable? : ::Bool
      self == NullableUInt8 || self == NullableUInt64 || self == NullableString
    end

    def map? : ::Bool
      self == MapStringUInt64 || self == MapStringString
    end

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

    def [](ordinal : Int) : Field
      @fields[ordinal]
    end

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

  # Owned physical lanes. Integer and floating point lanes use the exact
  # little-endian payload. Arbitrary strings retain their byte lengths.
  class Column
    getter field : Field
    delegate name, type, type_name, to: field
    getter payload_bytes : Int64

    private def initialize(@field : Field, @values : Bytes, @offsets : Array(UInt64)? = nil,
                           @null_map : Bytes? = nil, @strings : Array(String)? = nil,
                           @keys : Array(String)? = nil)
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
        count.times do |i|
          length = strings[i].bytesize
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
      new(Field.new(name, type), values.dup, offsets.try(&.dup), null_map.try(&.dup), strings.try(&.dup), keys.try(&.dup))
    end

    def self.uint8(name : String, values : Bytes) : self
      from_buffers(name, ColumnType::UInt8, values)
    end

    def self.array_uint8(name : String, offsets : Array(UInt64), values : Bytes) : self
      from_buffers(name, ColumnType::ArrayUInt8, values, offsets)
    end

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
      def self.{{t.stringify.downcase.id}}(name : String, values : Array({{t}})) : self
        new(Field.new(name, ColumnType::{{t}}), pack(values))
      end
    {% end %}

    def self.bool(name : String, values : Array(Bool)) : self
      new(Field.new(name, ColumnType::Bool), Bytes.new(values.size) { |i| values[i] ? 1_u8 : 0_u8 })
    end

    def self.string(name : String, values : Array(String)) : self
      new(Field.new(name, ColumnType::String), Bytes.empty, strings: values.dup)
    end

    def self.nullable_string(name : String, values : Array(String?)) : self
      flags = Bytes.new(values.size) { |i| values[i].nil? ? 1_u8 : 0_u8 }
      new(Field.new(name, ColumnType::NullableString), Bytes.empty, null_map: flags, strings: values.map { |v| v || "" })
    end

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

    def self.array_uint64(name : String, rows : Array(Array(UInt64))) : self
      ends, values = flatten(rows)
      new(Field.new(name, ColumnType::ArrayUInt64), pack(values), offsets: ends)
    end

    def self.array_string(name : String, rows : Array(Array(String))) : self
      ends, values = flatten(rows)
      new(Field.new(name, ColumnType::ArrayString), Bytes.empty, offsets: ends, strings: values)
    end

    def self.map_string_uint64(name : String, rows : Array(Array(Tuple(String, UInt64)))) : self
      ends, pairs = flatten(rows)
      new(Field.new(name, ColumnType::MapStringUInt64), pack(pairs.map(&.[1])), offsets: ends, keys: pairs.map(&.[0]))
    end

    def self.map_string_string(name : String, rows : Array(Array(Tuple(String, String)))) : self
      ends, pairs = flatten(rows)
      new(Field.new(name, ColumnType::MapStringString), Bytes.empty, offsets: ends, strings: pairs.map(&.[1]), keys: pairs.map(&.[0]))
    end

    def row_count : Int32
      @offsets.try(&.size) || value_count
    end

    def value_count : Int32
      @strings.try(&.size) || @values.size // type.width
    end

    # Fixed-width value bytes including physical slots under NULL.
    def values : Bytes
      @values.dup
    end

    def offsets : Array(UInt64)?
      @offsets.try(&.dup)
    end

    def null_map : Bytes?
      @null_map.try(&.dup)
    end

    # :nodoc:
    def each_string(& : String ->) : Nil
      @keys.try &.each { |s| yield s }
      @strings.try &.each { |s| yield s }
    end

    private def unpack(index : Int, target : T.class) : T forall T
      IO::ByteFormat::LittleEndian.decode(T, @values[index * sizeof(T), sizeof(T)])
    end

    def [](row : Int)
      raise IndexError.new unless 0 <= row < row_count
      return nil if (flags = @null_map) && flags[row] == 1
      if ends = @offsets
        first = row == 0 ? 0 : ends[row - 1].to_i
        size = ends[row].to_i - first
        case type
        when ColumnType::ArrayUInt8  then return @values[first, size].dup
        when ColumnType::ArrayUInt64 then return Array(UInt64).new(size) { |i| unpack(first + i, UInt64) }
        when ColumnType::ArrayString then return @strings.not_nil![first, size]
        when ColumnType::MapStringUInt64
          return Array.new(size) { |i| {@keys.not_nil![first + i], unpack(first + i, UInt64)} }
        when ColumnType::MapStringString
          return Array.new(size) { |i| {@keys.not_nil![first + i], @strings.not_nil![first + i]} }
        end
      end
      case type
      when ColumnType::UInt8, ColumnType::NullableUInt8   then @values[row]
      when ColumnType::UInt64, ColumnType::NullableUInt64 then unpack(row, UInt64)
      when ColumnType::String, ColumnType::NullableString then @strings.not_nil![row]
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

    def initialize(columns : Array(Column))
      raise ArgumentError.new("a batch needs at least one column") if columns.empty?
      @columns = columns.dup
      @row_count = @columns.first.row_count
      unless @columns.all? { |column| column.row_count == @row_count }
        raise ArgumentError.new("column row counts differ")
      end
      @schema = Schema.new(@columns)
    end

    def column_count : Int32
      @columns.size
    end

    def [](ordinal : Int) : Column
      @columns[ordinal]
    end

    def [](name : String) : Column
      @columns[@schema.index(name)]
    end

    def each_column(& : Column ->) : Nil
      @columns.each { |column| yield column }
    end
  end
end
