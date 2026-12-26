module CrystalClick
  # Exact nominal types supported by the owned batch API.
  enum ColumnType
    UInt8
    ArrayUInt8
    NullableUInt8

    def type_name : String
      case self
      in ColumnType::UInt8         then "UInt8"
      in ColumnType::ArrayUInt8    then "Array(UInt8)"
      in ColumnType::NullableUInt8 then "Nullable(UInt8)"
      end
    end
  end

  record Field, name : String, type : ColumnType do
    delegate type_name, to: type
  end

  # An ordered schema can outlive a batch without retaining its data buffers.
  class Schema
    @fields : Array(Field)

    def initialize(columns : Array(Column))
      @fields = columns.map(&.field)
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

  # Owned physical buffers. Public constructors and buffer accessors copy.
  # Array offsets are cumulative end positions, with an implicit start of 0.
  class Column
    getter field : Field
    delegate name, type, type_name, to: field

    private def initialize(@field : Field, @values : Bytes, @offsets : Array(UInt64)? = nil, @null_map : Bytes? = nil)
    end

    def self.uint8(name : String, values : Bytes) : self
      new(Field.new(name, ColumnType::UInt8), values.dup)
    end

    def self.array_uint8(name : String, offsets : Array(UInt64), values : Bytes) : self
      ends = offsets.dup
      previous = 0_u64
      ends.each do |offset|
        raise ArgumentError.new("decreasing array offsets") if offset < previous
        previous = offset
      end
      raise ArgumentError.new("array offsets do not cover values") unless previous == values.size
      new(Field.new(name, ColumnType::ArrayUInt8), values.dup, offsets: ends)
    end

    def self.nullable_uint8(name : String, null_map : Bytes, values : Bytes) : self
      raise ArgumentError.new("null map and value counts differ") unless null_map.size == values.size
      flags = null_map.dup
      raise ArgumentError.new("invalid null flag") unless flags.all? { |flag| flag <= 1 }
      new(Field.new(name, ColumnType::NullableUInt8), values.dup, null_map: flags)
    end

    def row_count : Int32
      @offsets.try(&.size) || @values.size
    end

    def value_count : Int32
      @values.size
    end

    # Includes the physical UInt8 under each NULL.
    def values : Bytes
      @values.dup
    end

    def offsets : Array(UInt64)?
      @offsets.try(&.dup)
    end

    def null_map : Bytes?
      @null_map.try(&.dup)
    end

    def [](row : Int) : UInt8 | Bytes | Nil
      raise IndexError.new unless 0 <= row < row_count
      if offsets = @offsets
        start = row == 0 ? 0 : offsets[row - 1].to_i
        @values[start, offsets[row].to_i - start].dup
      elsif (flags = @null_map) && flags[row] == 1
        nil
      else
        @values[row]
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
