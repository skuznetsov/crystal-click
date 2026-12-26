require "spec"
require "../../src/crystal-click/formats"

private module RowBinaryFixture
  extend self

  # Two rows, with repeated names and duplicate map keys. NULL omits its
  # physical slot on the wire. All bytes are specified independently.
  def batch : CrystalClick::Batch
    CrystalClick::Batch.new([
      CrystalClick::Column.uint8("x", Bytes[7, 255]),
      CrystalClick::Column.nullable_uint8("x", Bytes[1, 0], Bytes[99, 4]),
      CrystalClick::Column.array_uint64("a", [[1_u64, UInt64::MAX], [] of UInt64]),
      CrystalClick::Column.map_string_string("m", [[{"k", "v"}, {"k", "\x00\xff"}], [] of Tuple(String, String)]),
    ])
  end

  def bytes : Bytes
    ("0701020100000000000000ffffffffffffffff02016b0176016b0200ff" +
      "ff00040000").hexbytes
  end

  class ShortInput < IO
    def initialize(@source : IO)
    end

    def read(slice : Bytes) : Int32
      return 0 if slice.empty?
      @source.read(slice[0, 1])
    end

    def write(slice : Bytes) : Nil
      raise IO::Error.new("read only")
    end
  end

  class BrokenSink < IO
    getter calls = 0

    def read(slice : Bytes) : Int32
      raise IO::Error.new("write only")
    end

    def write(slice : Bytes) : Nil
      @calls += 1
      raise IO::Error.new("sink failed after a prefix")
    end
  end

  class BrokenInput < IO
    getter calls = 0

    def read(slice : Bytes) : Int32
      @calls += 1
      raise IO::Error.new("source failed")
    end

    def write(slice : Bytes) : Nil
      raise IO::Error.new("read only")
    end
  end
end

module CrystalClick
  describe RowBinary do
    it "reads and writes independent row-wise bytes with owned nulls and duplicate keys" do
      batch = RowBinaryFixture.batch
      io = IO::Memory.new
      writer = RowBinary::Writer.new(io, batch.schema)
      writer.schema.should eq(batch.schema)
      writer.write(batch)
      io.to_slice.should eq(RowBinaryFixture.bytes)

      reader = RowBinary::Reader.new(RowBinaryFixture::ShortInput.new(IO::Memory.new(RowBinaryFixture.bytes)), batch.schema, 1)
      reader.schema.should eq(batch.schema)
      first = reader.read.not_nil!
      first.row_count.should eq(1)
      first[0][0].should eq(7_u8)
      first[1][0].should be_nil
      first[1].values.should eq(Bytes[0])
      first[2][0].should eq([1_u64, UInt64::MAX])
      first[3][0].should eq([{"k", "v"}, {"k", "\x00\xff"}])
      expect_raises(KeyError, /ambiguous/) { first["x"] }
      second = reader.read.not_nil!
      second[0][0].should eq(255_u8)
      second[1][0].should eq(4_u8)
      second[2][0].should eq([] of UInt64)
      second[3][0].should eq([] of Tuple(String, String))
      first[3][0].as(Array(Tuple(String, String))).clear
      first[3][0].should eq([{"k", "v"}, {"k", "\x00\xff"}])
      reader.read.should be_nil
      reader.read.should be_nil
    end

    it "supports empty streams, zero-row writes, enumeration and early break" do
      batch = Batch.new([Column.uint8("n", Bytes[1, 2, 3])])
      io = IO::Memory.new
      writer = RowBinary::Writer.new(io, batch.schema)
      writer.write(Batch.new([Column.uint8("n", Bytes.empty)]))
      io.size.should eq(0)
      writer.write(batch)
      io.rewind
      reader = RowBinary::Reader.new(io, batch.schema, 2)
      reader.each do |part|
        part.row_count.should eq(2)
        break
      end
      reader.to_a.map(&.row_count).should eq([1])
      RowBinary::Reader.new(IO::Memory.new, batch.schema).read.should be_nil
      expect_raises(ArgumentError) { RowBinary::Reader.new(io, batch.schema, 0) }
    end

    it "rejects truncated rows without publishing their prefix and retires the reader" do
      schema = Schema.new([Field.new("s", ColumnType::String)])
      reader = RowBinary::Reader.new(IO::Memory.new("0161037879".hexbytes), schema, 2)
      expect_raises(Native::FormatError, /truncated/) { reader.read }
      expect_raises(Native::FormatError, /failed earlier/) { reader.read }

      # A prior complete batch remains valid when a later row fails.
      reader = RowBinary::Reader.new(IO::Memory.new("0161037879".hexbytes), schema, 1)
      first = reader.read.not_nil!
      expect_raises(Native::FormatError, /truncated/) { reader.read }
      first[0][0].should eq("a")
    end

    it "rejects every truncated prefix of a complete multi-column row" do
      # The first row ends before the second row's ff byte. A boundary at
      # exactly a complete row is a valid end of a headerless stream.
      batch = RowBinaryFixture.batch
      first_row_size = RowBinaryFixture.bytes.size - 5
      (1...first_row_size).each do |size|
        prefix = RowBinaryFixture.bytes[0, size]
        reader = RowBinary::Reader.new(IO::Memory.new(prefix), batch.schema)
        expect_raises(Native::FormatError, /truncated/) { reader.read }
      end
      reader = RowBinary::Reader.new(IO::Memory.new(RowBinaryFixture.bytes[0, first_row_size]), batch.schema)
      reader.read.not_nil!.row_count.should eq(1)
      reader.read.should be_nil
    end

    it "handles multi-byte lengths and arbitrary string bytes" do
      strings = ["\x00\xff" * 64, "x" * 16_384]
      batch = Batch.new([Column.array_string("a", [strings])])
      io = IO::Memory.new
      RowBinary::Writer.new(io, batch.schema).write(batch)
      io.to_slice[0, 3].should eq(Bytes[2, 0x80, 1])
      io.to_slice[131, 3].should eq(Bytes[0x80, 0x80, 1])
      io.rewind
      result = RowBinary::Reader.new(RowBinaryFixture::ShortInput.new(io), batch.schema).read.not_nil!
      result[0][0].should eq(strings)
    end

    it "rejects invalid flags, booleans and noncanonical or overflowing lengths" do
      [
        {ColumnType::NullableUInt8, "02"},
        {ColumnType::Bool, "02"},
        {ColumnType::String, "8000"},
        {ColumnType::ArrayString, "ffffffffffffffffff02"},
        {ColumnType::String, "80808080808080808080"},
      ].each do |type, hex|
        schema = Schema.new([Field.new("v", type)])
        reader = RowBinary::Reader.new(IO::Memory.new(hex.hexbytes), schema)
        expect_raises(Native::FormatError) { reader.read }
        expect_raises(Native::FormatError, /failed earlier/) { reader.read }
      end
    end

    it "checks lengths, aggregate elements and expanded slots before allocation" do
      limits = Native::Limits.new(max_array_elements: 2, max_block_bytes: 128_i64)
      schema = Schema.new([Field.new("a", ColumnType::ArrayString), Field.new("b", ColumnType::ArrayUInt8)])
      reader = RowBinary::Reader.new(IO::Memory.new("020001780100".hexbytes), schema, 1, limits)
      expect_raises(Native::LimitError, /element/) { reader.read }

      # A declared count whose minimum representation exceeds the budget is
      # rejected immediately, even without any child payload.
      schema = Schema.new([Field.new("a", ColumnType::ArrayUInt64)])
      limits = Native::Limits.new(max_array_elements: 100, max_block_bytes: 32_i64)
      expect_raises(Native::LimitError, /byte/) do
        RowBinary::Reader.new(IO::Memory.new(Bytes[10]), schema, 1, limits).read
      end

      schema = Schema.new([Field.new("s", ColumnType::String)])
      expect_raises(Native::LimitError) do
        RowBinary::Reader.new(IO::Memory.new("ffffffffffffffffff01".hexbytes), schema, limits: limits).read
      end
      schema = Schema.new([Field.new("n", ColumnType::NullableUInt64)])
      limits = Native::Limits.new(max_block_bytes: 8_i64)
      expect_raises(Native::LimitError, /byte/) do
        RowBinary::Reader.new(IO::Memory.new(Bytes[1]), schema, limits: limits).read
      end
      expect_raises(Native::LimitError) do
        RowBinary::Reader.new(IO::Memory.new(Bytes[1]), schema, limits: Native::Limits.new(max_rows: 0)).read
      end
    end

    it "preflights schema and limits without touching the sink and permits a later valid write" do
      batch = Batch.new([Column.string("s", ["abc", "def"])])
      io = IO::Memory.new
      writer = RowBinary::Writer.new(io, batch.schema, Native::Limits.new(max_block_bytes: 12_i64))
      expect_raises(Native::LimitError) { writer.write(batch) }
      expect_raises(Native::FormatError, /schema/) do
        writer.write(Batch.new([Column.string("other", ["a"])]))
      end
      io.size.should eq(0)
      writer.write(Batch.new([Column.string("s", ["a"])]))
      io.to_slice.should eq(Bytes[1, 'a'.ord.to_u8])
    end

    it "retires on IO failures, including an error on the first read" do
      batch = Batch.new([Column.uint8("x", Bytes[1])])
      sink = RowBinaryFixture::BrokenSink.new
      writer = RowBinary::Writer.new(sink, batch.schema)
      expect_raises(IO::Error) { writer.write(batch) }
      expect_raises(Native::FormatError, /failed earlier/) { writer.write(batch) }
      sink.calls.should eq(1)

      input = RowBinaryFixture::BrokenInput.new
      reader = RowBinary::Reader.new(input, batch.schema)
      expect_raises(IO::Error) { reader.read }
      expect_raises(Native::FormatError, /failed earlier/) { reader.read }
      input.calls.should eq(1)
    end

    it "applies schema limits on construction and limits batch rows" do
      schema = Schema.new([Field.new("long", ColumnType::UInt8)])
      limits = Native::Limits.new(max_name_bytes: 3)
      expect_raises(Native::LimitError) { RowBinary::Reader.new(IO::Memory.new, schema, limits: limits) }
      expect_raises(Native::LimitError) { RowBinary::Writer.new(IO::Memory.new, schema, limits) }
      unsupported = Schema.new([Field.new("x", ColumnType.new(999))])
      expect_raises(UnsupportedFormatError) { RowBinary::Reader.new(IO::Memory.new, unsupported) }
      expect_raises(UnsupportedFormatError) { RowBinary::Writer.new(IO::Memory.new, unsupported) }
      limits = Native::Limits.new(max_rows: 1)
      reader = RowBinary::Reader.new(IO::Memory.new(Bytes[1, 2]), schema, limits: limits)
      reader.map(&.row_count).should eq([1, 1])
    end
  end
end
