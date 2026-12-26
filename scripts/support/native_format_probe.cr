require "json"
require "../../src/crystal-click/formats"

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

# Emit ordered fields and rows for the independent Python comparisons.
def read_blocks(limit : Int32) : Nil
  CrystalClick::Native::Reader.new(ShortReadIO.new(STDIN, limit)).each do |batch|
    schema = Array.new(batch.column_count) { |i| {batch[i].name, batch[i].type_name} }
    rows = Array.new(batch.row_count) do |row|
      Array.new(batch.column_count) do |ordinal|
        value = batch[ordinal][row]
        value.is_a?(Bytes) ? value.to_a : value
      end
    end
    puts({schema: schema, rows: rows}.to_json)
  end
end

def write_fixture(fixture : String) : Nil
  writer = CrystalClick::Native::Writer.new(STDOUT)
  case fixture
  when "reference"
    writer.write(CrystalClick::Batch.new([
      CrystalClick::Column.array_uint8("a", [2_u64, 4_u64], Bytes[0, 1, 1, 2]),
      CrystalClick::Column.nullable_uint8("n", Bytes[1, 0], Bytes[7, 7]),
    ]))
  when "ragged"
    writer.write(CrystalClick::Batch.new([
      CrystalClick::Column.uint8("id", Bytes[0, 255, 42]),
      CrystalClick::Column.array_uint8("a", [2_u64, 2_u64, 5_u64], Bytes[0, 255, 1, 2, 3]),
      CrystalClick::Column.nullable_uint8("n", Bytes[1, 0, 0], Bytes[91, 7, 0]),
    ]))
    writer.write(CrystalClick::Batch.new([
      CrystalClick::Column.uint8("id", Bytes[7, 128]),
      CrystalClick::Column.array_uint8("a", [1_u64, 1_u64], Bytes[255]),
      CrystalClick::Column.nullable_uint8("n", Bytes[1, 0], Bytes[19, 255]),
    ]))
  when "schema"
    writer.write(CrystalClick::Batch.new([
      CrystalClick::Column.uint8("id", Bytes.empty),
      CrystalClick::Column.array_uint8("a", Array(UInt64).new, Bytes.empty),
      CrystalClick::Column.nullable_uint8("n", Bytes.empty, Bytes.empty),
    ]))
  when "empty"
    # No standalone Native block is written for an empty stream.
  else
    raise "unknown fixture #{fixture}"
  end
  STDOUT.flush
end

def reject_fixture : Nil
  published = false
  begin
    CrystalClick::Native::Reader.new(ShortReadIO.new(STDIN, 1)).each do |_batch|
      published = true
    end
  rescue ex : CrystalClick::Native::FormatError
    raise "invalid block was published before failure: #{ex.message}" if published
    return
  end
  raise "invalid block was accepted"
end

case ARGV[0]?
when "read"
  read_blocks(ARGV[1].to_i)
when "write"
  write_fixture(ARGV[1])
when "copy"
  writer = CrystalClick::Native::Writer.new(STDOUT)
  CrystalClick::Native::Reader.new(ShortReadIO.new(STDIN, 17)).each { |batch| writer.write(batch) }
  STDOUT.flush
when "reject"
  reject_fixture
else
  raise "usage: native_format_probe read LIMIT | write FIXTURE | copy | reject"
end
