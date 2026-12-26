require "json"
require "../../src/crystal-click/formats"

# Encode strings as bytes and floats as bit patterns. JSON text alone cannot
# preserve invalid UTF-8, NaN payloads or negative zero.
def emit_value(json : JSON::Builder, value) : Nil
  case value
  when Nil
    json.null
  when Bool
    json.bool(value)
  when Int
    json.string(value.to_s)
  when Float32
    json.string(value.unsafe_as(UInt32).to_s(16).rjust(8, '0'))
  when Float64
    json.string(value.unsafe_as(UInt64).to_s(16).rjust(16, '0'))
  when String
    json.string(value.to_slice.hexstring)
  when Slice(UInt8), Array
    json.array { value.each { |item| emit_value(json, item) } }
  when Tuple
    json.array { value.each { |item| emit_value(json, item) } }
  else
    raise "unexpected value type"
  end
end

class ShortReadIO < IO
  def initialize(@source : IO, @limit : Int32)
    raise "short-read limit must be positive" unless @limit > 0
  end

  def read(slice : Bytes) : Int32
    @source.read(slice[0, Math.min(slice.size, @limit)])
  end

  def write(slice : Bytes) : Nil
    raise "read-only stream"
  end
end

def array_uint8(name : String, rows : Array(Array(UInt8))) : CrystalClick::Column
  offsets = [] of UInt64
  flat = [] of UInt8
  rows.each do |row|
    flat.concat(row)
    offsets << flat.size.to_u64
  end
  CrystalClick::Column.array_uint8(name, offsets, Bytes.new(flat.size) { |i| flat[i] })
end

# All values below are independent Crystal literals. Keep this fixture separate
# from the SQL and RowBinary controls in check_native_types.py.
def fixture(start : Int32, count : Int32) : CrystalClick::Batch
  u8 = [0_u8, 255_u8, 42_u8, 7_u8, 128_u8]
  a8 = [[0_u8, 255_u8], [] of UInt8, [1_u8, 2_u8, 3_u8], [255_u8], [] of UInt8]
  n8_flags = [1_u8, 0_u8, 0_u8, 1_u8, 0_u8]
  n8_values = [91_u8, 7_u8, 0_u8, 19_u8, 255_u8]
  u16 = [0_u16, UInt16::MAX, 1_u16, 32768_u16, 42_u16]
  u32 = [0_u32, UInt32::MAX, 1_u32, 2147483648_u32, 42_u32]
  u64 = [0_u64, UInt64::MAX, 1_u64, 9223372036854775808_u64, 42_u64]
  u128 = [0_u128, UInt128::MAX, 1_u128, 1_u128 << 127, 42_u128]
  i8 = [Int8::MIN, Int8::MAX, 0_i8, -1_i8, 1_i8]
  i16 = [Int16::MIN, Int16::MAX, 0_i16, -1_i16, 1_i16]
  i32 = [Int32::MIN, Int32::MAX, 0_i32, -1_i32, 1_i32]
  i64 = [Int64::MIN, Int64::MAX, 0_i64, -1_i64, 1_i64]
  i128 = [Int128::MIN, Int128::MAX, 0_i128, -1_i128, 1_i128]
  f32 = [0_u32, 0x80000000_u32, 0x7fc01234_u32, 0x7f800000_u32, 1_u32].map(&.unsafe_as(Float32))
  f64 = [0_u64, 0x8000000000000000_u64, 0x7ff8000000001234_u64, 0xfff0000000000000_u64, 1_u64].map(&.unsafe_as(Float64))
  bool = [false, true, true, false, true]
  str = ["", "\x00a\xff", "\xc3\xa9", "\x80\x00\xfe", "abc"]
  ns = [nil, "", "\x00\xff", nil, "x"] of String?
  nu = [nil, 0_u64, UInt64::MAX, nil, 42_u64] of UInt64?
  as_ = [[] of String, ["", "a"], ["\xff", "\x00"], [] of String, ["z"]]
  au = [[] of UInt64, [0_u64, UInt64::MAX], [1_u64], [] of UInt64, [42_u64, 1_u64 << 63]]
  mu = [[] of Tuple(String, UInt64), [{"x", 0_u64}, {"x", UInt64::MAX}],
        [{"", 1_u64}, {"\xff", 2_u64}], [] of Tuple(String, UInt64), [{"a", 42_u64}]]
  ms = [[] of Tuple(String, String), [{"x", ""}, {"x", "\x00\xff"}],
        [{"", "\x80"}, {"\xff", "v"}], [] of Tuple(String, String), [{"a", "b"}]]

  CrystalClick::Batch.new([
    CrystalClick::Column.uint8("u8", Bytes.new(count) { |i| u8[start + i] }),
    array_uint8("a8", a8[start, count]),
    CrystalClick::Column.nullable_uint8("n8", Bytes.new(count) { |i| n8_flags[start + i] },
      Bytes.new(count) { |i| n8_values[start + i] }),
    CrystalClick::Column.uint16("u16", u16[start, count]),
    CrystalClick::Column.uint32("u32", u32[start, count]),
    CrystalClick::Column.uint64("u64", u64[start, count]),
    CrystalClick::Column.uint128("u128", u128[start, count]),
    CrystalClick::Column.int8("i8", i8[start, count]),
    CrystalClick::Column.int16("i16", i16[start, count]),
    CrystalClick::Column.int32("i32", i32[start, count]),
    CrystalClick::Column.int64("i64", i64[start, count]),
    CrystalClick::Column.int128("i128", i128[start, count]),
    CrystalClick::Column.float32("f32", f32[start, count]),
    CrystalClick::Column.float64("f64", f64[start, count]),
    CrystalClick::Column.bool("b", bool[start, count]),
    CrystalClick::Column.string("s", str[start, count]),
    CrystalClick::Column.nullable_string("ns", ns[start, count]),
    CrystalClick::Column.nullable_uint64("nu", nu[start, count]),
    CrystalClick::Column.array_string("as", as_[start, count]),
    CrystalClick::Column.array_uint64("au", au[start, count]),
    CrystalClick::Column.map_string_uint64("mu", mu[start, count]),
    CrystalClick::Column.map_string_string("ms", ms[start, count]),
  ])
end

# Read with a separately declared schema. The fixture below provides names and
# types only. Its values are independent of ClickHouse and Python controls.
def read_rows(limit : Int32) : Nil
  schema = fixture(0, 0).schema
  CrystalClick::RowBinary::Reader.new(ShortReadIO.new(STDIN, limit), schema, limit).each do |batch|
    line = JSON.build do |json|
      json.object do
        json.field "schema" do
          json.array do
            batch.column_count.times do |i|
              json.array do
                json.string(batch[i].name)
                json.string(batch[i].type_name)
              end
            end
          end
        end
        json.field "rows" do
          json.array do
            batch.row_count.times do |row|
              json.array do
                batch.column_count.times { |i| emit_value(json, batch[i][row]) }
              end
            end
          end
        end
      end
    end
    puts line
  end
end

def reject_row(type_name : String) : Nil
  type = CrystalClick::ColumnType.values.find { |v| v.type_name == type_name } || raise "unknown type"
  schema = CrystalClick::Schema.new([CrystalClick::Field.new("v", type)])
  reader = CrystalClick::RowBinary::Reader.new(ShortReadIO.new(STDIN, 1), schema)
  begin
    reader.read
  rescue ex : CrystalClick::Native::FormatError
    begin
      reader.read
    rescue CrystalClick::Native::FormatError
      return
    end
    raise "reader was reusable after failure"
  end
  raise "malformed input was accepted"
end

case ARGV[0]?
when "read"
  read_rows(ARGV[1].to_i)
when "write"
  writer = CrystalClick::RowBinary::Writer.new(STDOUT, fixture(0, 0).schema)
  writer.write(fixture(0, 3))
  writer.write(fixture(3, 0))
  writer.write(fixture(3, 2))
  STDOUT.flush
when "reject"
  reject_row(ARGV[1])
else
  raise "usage: row_binary_probe read LIMIT | write | reject TYPE"
end
