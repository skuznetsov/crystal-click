require "spec"
require "../../src/crystal-click/formats"

private module NativeFixture
  # Produced by ClickHouse local, independently of the SDK. See SDD 02.
  def self.reference : Bytes
    ("020201610c41727261792855496e7438" +
      "29020000000000000004000000000000" +
      "0000010102016e0f4e756c6c61626c65" +
      "2855496e74382901000707").hexbytes
  end

  def self.batch : CrystalClick::Batch
    CrystalClick::Batch.new([
      CrystalClick::Column.array_uint8("a", [2_u64, 4_u64], Bytes[0, 1, 1, 2]),
      CrystalClick::Column.nullable_uint8("n", Bytes[1, 0], Bytes[7, 7]),
    ])
  end

  def self.stream(*blocks : Bytes) : IO::Memory
    io = IO::Memory.new
    blocks.each { |block| io.write(block) }
    io.rewind
    io
  end

  def self.encode(batch : CrystalClick::Batch) : Bytes
    io = IO::Memory.new
    CrystalClick::Native::Writer.new(io).write(batch)
    io.to_slice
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

    def write(slice : Bytes) : Nil
      @calls += 1
      raise IO::Error.new("sink failure") if @calls == 3
    end

    def read(slice : Bytes) : Int32
      raise IO::Error.new("write only")
    end
  end

  class CountingIO < IO
    getter reads = 0
    getter writes = 0

    def initialize(@io : IO)
    end

    def read(slice : Bytes) : Int32
      @reads += 1
      @io.read(slice)
    end

    def write(slice : Bytes) : Nil
      @writes += 1
      @io.write(slice)
    end
  end
end

module CrystalClick
  describe Native do
    it "reads the ClickHouse reference including the physical value under NULL" do
      reader = Native::Reader.new(IO::Memory.new(NativeFixture.reference))
      batch = reader.read.not_nil!
      batch.row_count.should eq(2)
      batch.column_count.should eq(2)
      batch[0].type_name.should eq("Array(UInt8)")
      batch["a"][0].should eq(Bytes[0, 1])
      batch[0][1].should eq(Bytes[1, 2])
      batch["n"][0].should be_nil
      batch[1][1].should eq(7_u8)
      batch[1].values.should eq(Bytes[7, 7])
      reader.read.should be_nil
    end

    it "writes the ClickHouse reference from owned columns" do
      NativeFixture.encode(NativeFixture.batch).should eq(NativeFixture.reference)
    end

    it "transfers offsets in bulk and checks ordering across buffer boundaries" do
      values = Bytes.new(2049) { |i| (i % 256).to_u8 }
      ends = Array(UInt64).new(values.size) { |i| (i + 1).to_u64 }
      batch = Batch.new([Column.array_uint8("a", ends, values)])
      memory = IO::Memory.new
      io = NativeFixture::CountingIO.new(memory)
      Native::Writer.new(io).write(batch)
      memory.rewind
      actual = Native::Reader.new(io).read.not_nil!["a"]
      actual.offsets.should eq(ends)
      actual.values.should eq(values)
      io.writes.should be < 64
      io.reads.should be < 64

      # First end of the second 8 KiB buffer drops below the previous end.
      offset_start = memory.size - values.size - ends.size * 8
      memory.to_slice[offset_start + 1024 * 8, 8].fill(0)
      memory.rewind
      expect_raises(Native::FormatError, /decreasing/) { Native::Reader.new(memory).read }
    end
  end

  describe Batch do
    it "snapshots every mutable input and returns detached physical buffers and array cells" do
      values = Bytes[8, 9]
      offsets = [0_u64, 2_u64]
      flags = Bytes[0, 1]
      columns = [Column.uint8("k", values), Column.array_uint8("a", offsets, values),
                 Column.nullable_uint8("n", flags, values)]
      batch = Batch.new(columns)
      columns.clear
      values.fill(0)
      offsets.clear
      flags.fill(0)
      batch["a"][1].as(Bytes).fill(0)
      batch["a"].offsets.not_nil!.clear
      batch["n"].null_map.not_nil!.fill(0)
      batch.each_column { |column| column.values.fill(0) }

      batch.column_count.should eq(3)
      batch["k"][0].should eq(8_u8)
      batch[1][0].should eq(Bytes.empty)
      batch[1][1].should eq(Bytes[8, 9])
      batch["n"][1].should be_nil
      batch["n"].values.should eq(Bytes[8, 9])
      expect_raises(IndexError) { batch["a"][-1] }
      expect_raises(IndexError) { batch["a"][2] }
    end

    it "retains repeated names by ordinal and refuses ambiguous or missing lookups" do
      columns = [Column.uint8("x", Bytes[1]), Column.uint8("x", Bytes[2])]
      batch = Native::Reader.new(IO::Memory.new(NativeFixture.encode(Batch.new(columns)))).read.not_nil!
      batch[0][0].should eq(1_u8)
      batch[1][0].should eq(2_u8)
      batch.schema[1].should eq(Field.new("x", ColumnType::UInt8))
      expect_raises(KeyError, /ambiguous/) { batch["x"] }
      expect_raises(KeyError, /unknown/) { batch["X"] }
    end

    it "rejects inconsistent physical columns and batches at construction" do
      expect_raises(ArgumentError) { Column.array_uint8("a", [2_u64, 1_u64], Bytes[1]) }
      expect_raises(ArgumentError) { Column.array_uint8("a", [1_u64], Bytes[1, 2]) }
      expect_raises(ArgumentError) { Column.array_uint8("a", Array(UInt64).new, Bytes[1]) }
      expect_raises(ArgumentError) { Column.array_uint8("a", [UInt64::MAX], Bytes.empty) }
      expect_raises(ArgumentError) { Column.nullable_uint8("n", Bytes[2], Bytes[0]) }
      expect_raises(ArgumentError) { Column.nullable_uint8("n", Bytes[1], Bytes.empty) }
      expect_raises(ArgumentError) { Batch.new([] of Column) }
      expect_raises(ArgumentError) { Batch.new([Column.uint8("a", Bytes[1]), Column.uint8("b", Bytes.empty)]) }
    end
  end

  describe Native::Reader do
    it "distinguishes an empty stream from a zero-row block with a schema" do
      empty = Native::Reader.new(IO::Memory.new)
      empty.read.should be_nil
      empty.schema.should be_nil
      empty.to_a.should be_empty

      batch = Batch.new([Column.uint8("k", Bytes.empty),
                         Column.array_uint8("a", Array(UInt64).new, Bytes.empty),
                         Column.nullable_uint8("n", Bytes.empty, Bytes.empty)])
      stream = NativeFixture.stream(NativeFixture.encode(batch))
      reader = Native::Reader.new(stream)
      reader.schema.should be_nil
      reader.read.not_nil!.row_count.should eq(0)
      reader.schema.should eq(batch.schema)
      reader.read.should be_nil
      stream.closed?.should be_false
      expect_raises(Native::FormatError) { Native::Reader.new(IO::Memory.new(Bytes[0, 0])).read }
    end

    it "handles multi-byte counts and byte lengths even at one byte per read" do
      name = "я" * 64
      batch = Batch.new([Column.uint8(name, Bytes.new(128) { |i| i.to_u8 })])
      encoded = NativeFixture.encode(batch)
      encoded[0, 5].should eq(Bytes[1, 128, 1, 128, 1])
      limits = Native::Limits.new(max_name_bytes: 128, max_block_bytes: encoded.size.to_i64,
        max_expanded_bytes: 1_048_576_i64)
      reader = Native::Reader.new(NativeFixture::ShortInput.new(IO::Memory.new(encoded)), limits)
      reader.read.not_nil![name][127].should eq(127_u8)
      reader.read.should be_nil
    end

    it "keeps a retained batch intact across an early break and a differently sized block" do
      next_batch = Batch.new([Column.array_uint8("a", [0_u64], Bytes.empty),
                              Column.nullable_uint8("n", Bytes[0], Bytes[42])])
      io = NativeFixture.stream(NativeFixture.reference, NativeFixture.encode(next_batch))
      reader = Native::Reader.new(NativeFixture::ShortInput.new(io))
      first = reader.first
      second = reader.read.not_nil!
      second["a"][0].should eq(Bytes.empty)
      second["n"][0].should eq(42_u8)
      reader.read.should be_nil
      io.clear
      io.write(Bytes.new(256, 255_u8))
      first["a"][1].should eq(Bytes[1, 2])
      first["n"][0].should be_nil
      first.schema.should eq(second.schema)
    end

    it "rejects every nonempty truncated prefix before publishing a block or schema" do
      wire = NativeFixture.reference
      (1...wire.size).each do |cut|
        reader = Native::Reader.new(NativeFixture::ShortInput.new(IO::Memory.new(wire[0, cut])))
        expect_raises(Native::FormatError, /truncated/) { reader.each { fail "published at cut #{cut}" } }
        reader.schema.should be_nil
        expect_raises(Native::FormatError, /failed earlier/) { reader.read }
      end
    end

    it "publishes only the valid prefix and refuses to resynchronize after bad framing" do
      first = NativeFixture.reference
      bad = first.dup
      bad[25] = 1
      reader = Native::Reader.new(NativeFixture.stream(first, bad, first))
      seen = [] of Batch
      expect_raises(Native::FormatError, /decreasing/) { reader.each { |batch| seen << batch } }
      seen.size.should eq(1)
      seen.first["a"][1].should eq(Bytes[1, 2])
      expect_raises(Native::FormatError, /failed earlier/) { reader.read }
    end

    it "rejects an overflowing last offset before allocating or reading the elements" do
      bytes = NativeFixture.reference
      bytes[25, 8].fill(255_u8)
      io = IO::Memory.new(bytes)
      expect_raises(Native::LimitError, /element/) { Native::Reader.new(io).read }
      io.pos.should eq(33)
    end

    it "rejects invalid flags, unsupported type names, overlong and overflowing VarUInts" do
      bad = NativeFixture.reference
      bad[56] = 2
      expect_raises(Native::FormatError, /null flag/) { Native::Reader.new(IO::Memory.new(bad)).read }
      bad = NativeFixture.reference
      bad[5] = 'a'.ord.to_u8
      expect_raises(UnsupportedFormatError) { Native::Reader.new(IO::Memory.new(bad)).read }
      expect_raises(UnsupportedFormatError) { Native::Reader.new(IO::Memory.new(Bytes[1, 1, 0, 127])).read }
      expect_raises(Native::FormatError, /noncanonical/) { Native::Reader.new(IO::Memory.new(Bytes[129, 0])).read }
      [Bytes[1, 128, 128, 128, 128, 8], Bytes[255, 255, 255, 255, 255]].each do |overflow|
        expect_raises(Native::LimitError, /VarUInt/) { Native::Reader.new(IO::Memory.new(overflow)).read }
      end
    end

    it "rejects changes of name, type, order and column count in either direction" do
      batch = NativeFixture.batch
      others = [
        Batch.new([Column.array_uint8("b", [2_u64, 4_u64], batch["a"].values), batch["n"]]),
        Batch.new([Column.uint8("a", Bytes[0, 1]), batch["n"]]),
        Batch.new([batch["n"], batch["a"]]),
        Batch.new([batch["a"]]),
      ]
      others.each do |other|
        io = IO::Memory.new
        writer = Native::Writer.new(io)
        writer.write(batch)
        expect_raises(Native::FormatError) { writer.write(other) }
        io.to_slice.should eq(NativeFixture.reference)
        writer.write(batch)
        io.size.should eq(118)

        reader = Native::Reader.new(NativeFixture.stream(NativeFixture.reference, NativeFixture.encode(other)))
        reader.read.not_nil!.schema.should eq(batch.schema)
        expect_raises(Native::FormatError) { reader.read }
        reader.schema.should eq(batch.schema)
      end
    end
  end

  describe Native::Limits do
    it "charges every header and payload byte, resetting inclusive limits per block" do
      limits = Native::Limits.new(max_columns: 2, max_rows: 2, max_array_elements: 4,
        max_name_bytes: 1, max_block_bytes: 59_i64, max_expanded_bytes: 4096_i64)
      io = IO::Memory.new
      writer = Native::Writer.new(io, limits)
      2.times { writer.write(NativeFixture.batch) }
      io.size.should eq(118)
      io.rewind
      Native::Reader.new(io, limits).to_a.size.should eq(2)
      io.closed?.should be_false
    end

    it "rejects each exhausted limit in both directions before publication or output" do
      [
        Native::Limits.new(max_columns: 1),
        Native::Limits.new(max_rows: 1),
        Native::Limits.new(max_name_bytes: 0),
        Native::Limits.new(max_array_elements: 3),
        Native::Limits.new(max_block_bytes: 58_i64),
      ].each do |limits|
        io = IO::Memory.new
        writer = Native::Writer.new(io, limits)
        expect_raises(Native::LimitError) { writer.write(NativeFixture.batch) }
        writer.schema.should be_nil
        io.size.should eq(0)
        reader = Native::Reader.new(IO::Memory.new(NativeFixture.reference), limits)
        expect_raises(Native::LimitError) { reader.each { fail "over-budget batch" } }
        reader.schema.should be_nil
      end
      expect_raises(ArgumentError) { Native::Limits.new(max_rows: -1) }
    end

    it "checks declared header and offset sizes before reading those buffers" do
      limits = Native::Limits.new(max_name_bytes: 16, max_block_bytes: 32_i64,
        max_expanded_bytes: 4096_i64)
      expect_raises(Native::LimitError, /name/) { Native::Reader.new(IO::Memory.new(Bytes[1, 1, 17]), limits).read }
      header = IO::Memory.new(NativeFixture.reference[0, 17])
      expect_raises(Native::LimitError, /byte/) { Native::Reader.new(header, limits).read }
    end

    it "sums flattened elements across columns and permits retry after preflight rejection" do
      column = Column.array_uint8("a", [2_u64], Bytes[3, 4])
      batch = Batch.new([column, column])
      limits = Native::Limits.new(max_array_elements: 3)
      reader = Native::Reader.new(IO::Memory.new(NativeFixture.encode(batch)), limits)
      expect_raises(Native::LimitError, /element/) { reader.read }
      io = IO::Memory.new
      writer = Native::Writer.new(io, limits)
      expect_raises(Native::LimitError, /element/) { writer.write(batch) }
      io.size.should eq(0)
      writer.write(Batch.new([column]))
      io.size.should be > 0
    end
  end

  describe Native::Writer do
    it "propagates an IO failure and does not append after partial output" do
      io = NativeFixture::BrokenSink.new
      writer = Native::Writer.new(io)
      expect_raises(IO::Error, /sink failure/) { writer.write(NativeFixture.batch) }
      writer.schema.should be_nil
      expect_raises(Native::FormatError, /failed earlier/) { writer.write(NativeFixture.batch) }
      io.calls.should eq(3)
    end
  end
end
