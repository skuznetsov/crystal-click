require "./errors"
require "./batch"

module CrystalClick
  # A Crystal type cannot be mapped exactly to the result schema.
  # The error can also indicate a missing, ambiguous or changed record field.
  class MappingError < Error
  end

  # Exact mappings only. Strings retain their bytes, and maps retain entry order
  # and duplicate keys through arrays of tuples.
  module Mapping
    # Return the ClickHouse type name for a supported Crystal type. Nullable
    # types retain their wrapper and maps use arrays of ordered pairs.
    # Raise MappingError for types without an exact mapping.
    def self.type_name(type : T.class) : String forall T
      {% if T == UInt8 %}
        "UInt8"
      {% elsif T == UInt16 %}
        "UInt16"
      {% elsif T == UInt32 %}
        "UInt32"
      {% elsif T == UInt64 %}
        "UInt64"
      {% elsif T == UInt128 %}
        "UInt128"
      {% elsif T == Int8 %}
        "Int8"
      {% elsif T == Int16 %}
        "Int16"
      {% elsif T == Int32 %}
        "Int32"
      {% elsif T == Int64 %}
        "Int64"
      {% elsif T == Int128 %}
        "Int128"
      {% elsif T == Float32 %}
        "Float32"
      {% elsif T == Float64 %}
        "Float64"
      {% elsif T == Bool %}
        "Bool"
      {% elsif T == String %}
        "String"
      {% elsif T == UInt8? %}
        "Nullable(UInt8)"
      {% elsif T == UInt64? %}
        "Nullable(UInt64)"
      {% elsif T == String? %}
        "Nullable(String)"
      {% elsif T == Bytes || T == Array(UInt8) %}
        "Array(UInt8)"
      {% elsif T == Array(String) %}
        "Array(String)"
      {% elsif T == Array(UInt64) %}
        "Array(UInt64)"
      {% elsif T == Array(Tuple(String, UInt64)) %}
        "Map(String, UInt64)"
      {% elsif T == Array(Tuple(String, String)) %}
        "Map(String, String)"
      {% else %}
        raise MappingError.new("unsupported Crystal type #{T}")
      {% end %}
    end

    # Check the field's nominal ClickHouse type against the Crystal type.
    # Equal physical widths do not make different types interchangeable.
    def self.check(field : Field, type : T.class) : Nil forall T
      expected = type_name(type)
      unless field.type_name == expected
        raise MappingError.new("column #{field.name.inspect} is #{field.type_name}, expected #{expected}")
      end
    end

    # Read a row after checking the column's exact type. An out-of-range row
    # raises IndexError and a type mismatch raises MappingError.
    def self.read(column : Column, index : Int32, type : T.class) : T forall T
      check(column.field, type)
      read_unchecked(column, index, type)
    end

    # :nodoc:
    # Call only after checking the field against the target type.
    def self.read_unchecked(column : Column, index : Int32, type : T.class) : T forall T
      {% if T == Array(UInt8) %}
        column[index].as(Bytes).to_a
      {% elsif T == UInt8 || T == UInt16 || T == UInt32 || T == UInt64 || T == UInt128 ||
                 T == Int8 || T == Int16 || T == Int32 || T == Int64 || T == Int128 ||
                 T == Float32 || T == Float64 %}
        # Binding established the exact type. Decode the little-endian wire
        # lane directly, including unaligned starts inside a receive slab.
        raise IndexError.new unless 0 <= index < column.row_count
        IO::ByteFormat::LittleEndian.decode(T, column.values_view[index * sizeof(T), sizeof(T)])
      {% elsif T == Bool || T == String ||
                 T == UInt8? || T == UInt64? || T == String? || T == Bytes ||
                 T == Array(String) || T == Array(UInt64) ||
                 T == Array(Tuple(String, UInt64)) || T == Array(Tuple(String, String)) %}
        column[index].as(T)
      {% else %}
        raise MappingError.new("unsupported Crystal type #{T}")
      {% end %}
    end
  end

  # A typed view keeps the owned column alive independently of the batch.
  class TypedColumn(T)
    include Enumerable(T)

    # Bind a column to an exact Crystal type, checking the schema immediately.
    def initialize(@column : Column, type : T.class)
      Mapping.check(@column.field, type)
    end

    # Number of rows in the underlying column, including NULLs.
    def size : Int32
      @column.row_count
    end

    # Read one row, rejecting negative and out-of-range indices. Fixed-width
    # numeric types decode directly from the retained little-endian lane.
    # Nullable values still consult the null map before decoding a slot.
    def [](index : Int) : T
      raise IndexError.new unless 0 <= index < size
      Mapping.read_unchecked(@column, index.to_i32, T)
    end

    # Yield values in row order using the exact type checked at binding.
    def each(& : T ->) : Nil
      size.times { |index| yield self[index] }
    end
  end

  # A row retains its batch. Name lookup rejects ambiguous aliases.
  struct Row
    getter batch : Batch
    getter index : Int32

    # Retain the batch and validate the zero-based row index.
    def initialize(@batch : Batch, index : Int)
      raise IndexError.new unless 0 <= index < @batch.row_count
      @index = index.to_i32
    end

    # Read this row's value by column name or ordinal. A duplicate name is
    # ambiguous and must be addressed by ordinal.
    def [](selector : String | Int)
      @batch[selector][@index]
    end

    # Read a value with an exact Crystal type. A mismatched field raises
    # MappingError before the value is read.
    def get(selector : String | Int, type : T.class) : T forall T
      Mapping.read(@batch[selector], @index, type)
    end
  end

  class Batch
    # Bind one column to an exact Crystal type. Name lookup rejects duplicates.
    # The returned view retains the column's owned data.
    def column(selector : String | Int, type : T.class) : TypedColumn(T) forall T
      TypedColumn(T).new(self[selector], type)
    end

    # Return a view of the zero-based row, retaining this batch.
    def row(index : Int) : Row
      Row.new(self, index)
    end

    # Yield rows in order. A zero-row batch yields nothing.
    def each_row(& : Row ->) : Nil
      row_count.times { |index| yield row(index) }
    end
  end

  # Bind a record to an ordered schema once. Every batch must retain that
  # schema, including batches with no rows.
  class RecordMapper(T)
    @indices : Array(Int32)

    # Bind every instance variable of T by its field name. The schema must
    # contain exactly those fields with matching types and unambiguous names.
    def initialize(@schema : Schema)
      @indices = [] of Int32
      begin
        {% for field in T.instance_vars %}
          index = @schema.index({{field.name.stringify}})
          Mapping.check(@schema[index], {{field.type}})
          @indices << index
        {% end %}
      rescue ex : KeyError
        raise MappingError.new(ex.message || "invalid record schema")
      end
      unless @indices.size == @schema.size
        raise MappingError.new("record and result have different field counts")
      end
    end

    # Construct one record in the bound schema. Reject a changed schema or an
    # out-of-range row before reading the column values.
    def read(batch : Batch, row : Int32) : T
      unless batch.schema.same?(@schema) || batch.schema == @schema
        raise MappingError.new("batch schema differs from bound record schema")
      end
      raise IndexError.new unless 0 <= row < batch.row_count
      read_unchecked(batch, row)
    end

    # :nodoc:
    # The execution owner checks schema drift once per block and supplies
    # indices from that block. Avoid comparing the whole header per row.
    def read_unchecked(batch : Batch, row : Int32) : T
      {% begin %}
        T.new(
          {% for field, index in T.instance_vars %}
            Mapping.read_unchecked(batch[@indices[{{index}}]], row, {{field.type}}),
          {% end %}
        )
      {% end %}
    end
  end
end
