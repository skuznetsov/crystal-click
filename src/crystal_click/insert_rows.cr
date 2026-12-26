require "./mapping"

module CrystalClick
  # :nodoc:
  # Build owned columns using the same exact types accepted by Mapping.
  module InsertRowColumns
    def self.build(name : String, values : Array(T)) : Column forall T
      {% if T == UInt8 %}
        Column.uint8(name, Bytes.new(values.size) { |i| values[i] })
      {% elsif T == UInt16 || T == UInt32 || T == UInt64 || T == UInt128 ||
                 T == Int8 || T == Int16 || T == Int32 || T == Int64 || T == Int128 ||
                 T == Float32 || T == Float64 %}
        Column.{{T.stringify.downcase.id}}(name, values)
      {% elsif T == Bool %}
        Column.bool(name, values)
      {% elsif T == String %}
        Column.string(name, values)
      {% elsif T == UInt8? %}
        flags = Bytes.new(values.size) { |i| values[i].nil? ? 1_u8 : 0_u8 }
        slots = Bytes.new(values.size) { |i| values[i] || 0_u8 }
        Column.nullable_uint8(name, flags, slots)
      {% elsif T == UInt64? %}
        Column.nullable_uint64(name, values)
      {% elsif T == String? %}
        Column.nullable_string(name, values)
      {% elsif T == Bytes || T == Array(UInt8) %}
        ends = [] of UInt64
        bytes = [] of UInt8
        values.each do |value|
          bytes.concat(value)
          ends << bytes.size.to_u64
        end
        Column.array_uint8(name, ends, Bytes.new(bytes.size) { |i| bytes[i] })
      {% elsif T == Array(String) %}
        Column.array_string(name, values)
      {% elsif T == Array(UInt64) %}
        Column.array_uint64(name, values)
      {% elsif T == Array(Tuple(String, UInt64)) %}
        Column.map_string_uint64(name, values)
      {% elsif T == Array(Tuple(String, String)) %}
        Column.map_string_string(name, values)
      {% else %}
        raise MappingError.new("unsupported Crystal type #{T} for column #{name.inspect}")
      {% end %}
    end
  end

  class Batch
    # Convert a finite array of records or named tuples into owned columns.
    # Field order and declared types determine the schema, including nullability.
    def self.from_rows(rows : Array(T)) : Batch forall T
      raise MappingError.new("cannot infer an insert schema from empty rows") if rows.empty?
      columns = [] of Column
      {% if T < NamedTuple %}
        {% for key in T.keys %}
          values = Array({{T[key]}}).new(rows.size) { |i| rows[i][{{key.symbolize}}] }
          columns << InsertRowColumns.build({{key.stringify}}, values)
        {% end %}
      {% else %}
        {% for field in T.instance_vars %}
          {% if T.has_method?(field.name) %}
            values = Array({{field.type}}).new(rows.size) { |i| rows[i].{{field.name}} }
            columns << InsertRowColumns.build({{field.name.stringify}}, values)
          {% else %}
            raise MappingError.new("insert field #{{{field.name.stringify}}} has no accessor")
          {% end %}
        {% end %}
      {% end %}
      raise MappingError.new("an insert row needs at least one field") if columns.empty?
      new(columns)
    end
  end

  class Client
    # Mapping failures precede any dispatch. Once insert owns the batch, its
    # receipt alone describes the acknowledgement boundary.
    def insert_rows(table : String, rows : Array(T), *, ack : InsertAck) : InsertReceipt forall T
      batch = begin
        raise Native::LimitError.new("too many Native rows") if rows.size > @limits.max_rows
        Batch.from_rows(rows)
      rescue ex
        return track_receipt(InsertReceipt.not_sent(ack, ex, rows.size.to_i64))
      end
      insert(table, batch, ack: ack)
    end
  end
end
