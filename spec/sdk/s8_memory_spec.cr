require "spec"
require "../../src/crystal-click/formats"

module CrystalClick
  describe "S8 Native allocation bounds" do
    it "bounds physical lanes, copied references and string payloads at the exact limit" do
      cases = [
        Column.uint8("u", Bytes[1, 2, 3]),
        Column.nullable_uint8("n", Bytes[1, 0, 1], Bytes[7, 8, 9]),
        Column.array_uint8("a", [2_u64, 3_u64], Bytes[1, 2, 3]),
        Column.string("s", ["", "abc", "x" * 128]),
        Column.map_string_string("m", [[{"a", "xy"}, {"b", "z"}], [{"c", ""}]]),
      ]
      cases.each do |column|
        io = IO::Memory.new
        Native::Writer.new(io).write(Batch.new([column]))
        bytes = io.to_slice
        shared = Native::AllocationBudget.new(1_000_000_i64)
        Native::Reader.new(IO::Memory.new(bytes), allocation_budget: shared).read.not_nil!
        charged = 1_000_000_i64 - shared.remaining_bytes
        # Admission copies physical values, offsets, null maps and reference
        # vectors. Check a lower bound independent of the accounting code.
        minimum = 2_i64 * column.row_count if column.type.nullable?
        lower = (minimum || 0_i64) + (column.type.offsets? ? 16_i64 * column.row_count : 0_i64)
        lower += 2_i64 * column.value_count * column.type.width
        lower += 2_i64 * column.value_count * sizeof(String) if column.type.width == 0
        lower += 2_i64 * column.value_count * sizeof(String) if column.type.map?
        charged.should be >= lower
        exact = Native::Limits.new(max_expanded_bytes: charged)
        Native::Reader.new(IO::Memory.new(bytes), exact).read.not_nil!.schema.should eq(Batch.new([column]).schema)
        short = Native::Limits.new(max_expanded_bytes: charged - 1)
        reader = Native::Reader.new(IO::Memory.new(bytes), short)
        expect_raises(Native::LimitError, /expanded/) { reader.read }
        reader.schema.should be_nil
      end
    end

    it "charges retained blocks against one shared budget and preserves earlier batches" do
      io = IO::Memory.new
      writer = Native::Writer.new(io)
      batch = Batch.new([Column.map_string_string("m", [[{"k", "v"}, {"k", ""}]])])
      writer.write(batch)
      size = io.size
      writer.write(batch)
      probe = Native::AllocationBudget.new(1_000_000_i64)
      Native::Reader.new(IO::Memory.new(io.to_slice[0, size]), allocation_budget: probe).read
      charged = 1_000_000_i64 - probe.remaining_bytes
      shared = Native::AllocationBudget.new(charged * 2 - 1)
      reader = Native::Reader.new(IO::Memory.new(io.to_slice), allocation_budget: shared)
      first = reader.read.not_nil!
      expect_raises(Native::LimitError, /expanded/) { reader.read }
      first["m"][0].should eq([{"k", "v"}, {"k", ""}])
      expect_raises(Native::FormatError, /failed earlier/) { reader.read }
      shared.remaining_bytes.should be >= 0
    end

    it "rejects declared string and map storage before attempting to read missing bodies" do
      limits = Native::Limits.new(max_block_bytes: 1_000_000_i64, max_expanded_bytes: 1100_i64)
      # String length 2000, with no bytes following the length.
      string = IO::Memory.new("0101017306537472696e67d00f".hexbytes)
      expect_raises(Native::LimitError, /expanded/) { Native::Reader.new(string, limits).read }
      io = IO::Memory.new
      pairs = Array(Tuple(String, String)).new(1000) { {"", ""} }
      Native::Writer.new(io).write(Batch.new([Column.map_string_string("m", [pairs])]))
      header_size = 2 + 2 + 1 + ColumnType::MapStringString.type_name.bytesize + 8
      input = IO::Memory.new(io.to_slice[0, header_size])
      expect_raises(Native::LimitError, /expanded/) { Native::Reader.new(input, limits).read }
    end

    it "validates budget arguments and keeps wire and expanded caps independent" do
      expect_raises(ArgumentError) { Native::AllocationBudget.new(-1_i64) }
      budget = Native::AllocationBudget.new(7_i64)
      expect_raises(ArgumentError) { budget.charge_bytes(-1_i64) }
      expect_raises(Native::LimitError) { budget.charge_bytes(8_i64) }
      budget.remaining_bytes.should eq(7)
      budget.charge_bytes(7_i64)
      budget.remaining_bytes.should eq(0)
      expect_raises(ArgumentError) { Native::Limits.new(max_expanded_bytes: -1_i64) }
      Native::Limits.new(max_block_bytes: 1100_i64).max_expanded_bytes.should eq(1100)
    end

    it "rejects a compact block whose string slots exceed the byte limit" do
      batch = Batch.new([Column.string("i", Array(String).new(1000, ""))])
      io = IO::Memory.new
      Native::Writer.new(io).write(batch)
      io.size.should eq(1012)
      reader = Native::Reader.new(IO::Memory.new(io.to_slice), Native::Limits.new(max_block_bytes: 1100_i64))
      published = 0
      expect_raises(Native::LimitError) { reader.each { published += 1 } }
      published.should eq(0)
      expect_raises(Native::FormatError, /failed earlier/) { reader.read }
    end
  end
end
