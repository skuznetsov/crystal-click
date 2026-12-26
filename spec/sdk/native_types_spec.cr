require "spec"
require "../../src/crystal-click/formats"

module CrystalClick
  describe "wider Native columns" do
    it "preserves exact integers, byte strings, ordered duplicate keys and nulls" do
      pairs = [{"a", UInt64::MAX}, {"a", 42_u64}]
      raw = String.new(Bytes[0, 255, 127])
      batch = Batch.new([
        Column.uint64("id", [UInt64::MAX, 0_u64]),
        Column.string("s", [raw, ""]),
        Column.map_string_uint64("m", [pairs, [] of Tuple(String, UInt64)]),
        Column.nullable_string("n", [nil, raw]),
        Column.array_string("tags", [[raw, ""], [] of String]),
      ])
      pairs.clear
      io = IO::Memory.new
      Native::Writer.new(io).write(batch)
      copy = Native::Reader.new(IO::Memory.new(io.to_slice)).read.not_nil!
      copy["id"][0].should eq(UInt64::MAX)
      copy["s"][0].as(String).to_slice.should eq(Bytes[0, 255, 127])
      copy["m"][0].should eq([{"a", UInt64::MAX}, {"a", 42_u64}])
      copy["m"][0].as(Array(Tuple(String, UInt64))).clear
      copy["m"][0].as(Array(Tuple(String, UInt64))).size.should eq(2)
      copy["n"][0].should be_nil
      copy["n"][1].should eq(raw)
      copy["tags"][0].should eq([raw, ""])
      copy["tags"][1].should eq([] of String)
    end

    it "accounts for string lengths, null slots, map keys and offsets before emitting bytes" do
      strings = ["a" * 127, "b" * 128]
      nullable = Column.from_buffers("n", ColumnType::NullableString, Bytes.empty,
        null_map: Bytes[1, 0], strings: strings)
      strings.clear
      nullable[0].should be_nil
      nullable[1].should eq("b" * 128)
      nullable.prefix_bytes(0).should eq(0)
      nullable.prefix_bytes(1).should eq(129)
      nullable.payload_bytes.should eq(260)
      map = Column.map_string_string("m", [[{"", "x"}, {"", "y"}], [] of Tuple(String, String)])
      map.prefix_bytes(1).should eq(14)
      map.payload_bytes.should eq(22)
      batch = Batch.new([nullable, map])
      io = IO::Memory.new
      Native::Writer.new(io).write(batch)
      exact = Native::Limits.new(max_block_bytes: io.size.to_i64, max_array_elements: 2,
        max_expanded_bytes: 4096_i64)
      copy = Native::Reader.new(IO::Memory.new(io.to_slice), exact).read.not_nil!
      again = IO::Memory.new
      Native::Writer.new(again, exact).write(copy)
      again.to_slice.should eq(io.to_slice)
      [Native::Limits.new(max_block_bytes: io.size.to_i64 - 1, max_expanded_bytes: 4096_i64), Native::Limits.new(max_array_elements: 1)].each do |limit|
        target = IO::Memory.new
        expect_raises(Native::LimitError) { Native::Writer.new(target, limit).write(batch) }
        target.size.should eq(0)
        expect_raises(Native::LimitError) { Native::Reader.new(IO::Memory.new(io.to_slice), limit).read }
      end
    end

    it "rejects corrupt physical lanes and enormous lengths before reading their bodies" do
      expect_raises(ArgumentError) { Column.from_buffers("x", ColumnType::Bool, Bytes[2]) }
      expect_raises(ArgumentError) { Column.from_buffers("x", ColumnType::UInt64, Bytes[1]) }
      expect_raises(ArgumentError) do
        Column.from_buffers("x", ColumnType::MapStringString, Bytes.empty, [1_u64], strings: ["v"], keys: [] of String)
      end
      bad = IO::Memory.new("0101017804426f6f6c02".hexbytes)
      expect_raises(Native::FormatError, /boolean/) { Native::Reader.new(bad).read }
      oversized = IO::Memory.new("0101017806537472696e678080808004".hexbytes)
      expect_raises(Native::LimitError, /byte limit/) { Native::Reader.new(oversized).read }
    end
  end
end
