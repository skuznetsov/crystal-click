require "spec"
require "../../src/crystal-click/formats"

module CrystalClick
  # Check the buffers passed to IO#write, before any sink-side buffering.
  private class RetainedOutput < IO
    getter shared_bytes = 0
    getter output = IO::Memory.new

    def initialize(@input : String)
    end

    def read(slice : Bytes) : Int32
      raise "unexpected read"
    end

    def write(slice : Bytes) : Nil
      start = @input.to_unsafe.address
      if start <= slice.to_unsafe.address < start + @input.bytesize
        slice.read_only?.should be_true
        slice.to_unsafe.address.should eq(start + @output.pos)
        @shared_bytes += slice.size
      end
      @output.write(slice)
    end
  end

  private def self.retained_block : String
    io = IO::Memory.new
    Native::Writer.new(io).write(Batch.new([
      Column.uint64("v", [0x0807060504030201_u64, 42_u64]),
      Column.nullable_uint8("n", Bytes[1, 0], Bytes[99, 10]),
      Column.array_uint8("a", [2_u64, 3_u64], Bytes[44, 55, 66]),
      Column.map_string_string("m", [[{"k", "x\0\xff"}, {"k", "z"}], [{"end", ""}]]),
      Column.string("s", ["alpha", "beta"]),
    ]))
    io.to_s
  end

  private def self.escaped_string_views : Tuple(Bytes, Bytes, Bytes)
    wire = IO::Memory.new
    values = ["a", "bc", "", "x" * 32_769, "end"]
    writer = Native::Writer.new(wire)
    writer.write(Batch.new([Column.string("s", values)]))
    writer.write(Batch.new([Column.string("s", ["replacement"])]))
    wire.rewind
    reader = Native::Reader.new(wire)
    column = reader.read.not_nil!["s"]
    reader.read.not_nil!["s"][0].should eq("replacement")
    column.string_view(1).to_unsafe.address.should eq(column.string_view(0).to_unsafe.address + 1)
    column.string_view(2).empty?.should be_true
    wire.to_slice.fill(0_u8)
    {column.string_view(1), column.string_view(3), column.string_view(4)}
  end

  describe "retained Native buffers" do
    it "keeps isolated slices across slab rollover, later reads, source mutation and GC" do
      small, large, last = escaped_string_views
      GC.collect
      small.should eq("bc".to_slice)
      large.should eq(("x" * 32_769).to_slice)
      last.should eq("end".to_slice)
      {small, large, last}.each { |view| view.read_only?.should be_true }
    end

    it "rejects every nonempty truncated prefix of a borrowed block and retires the reader" do
      wire = retained_block
      (1...wire.bytesize).each do |size|
        reader = Native::Reader.new(wire.byte_slice(0, size))
        expect_raises(Native::FormatError) { reader.read }
        reader.schema.should be_nil
        expect_raises(Native::FormatError, /failed earlier/) { reader.read }
      end
    end

    it "borrows physical lanes from immutable wire bytes without exposing writable slices" do
      wire = retained_block
      block = Native::Reader.new(wire).read.not_nil!
      views = [
        block["v"].values_view,
        block["n"].null_map_view.not_nil!,
        block["a"].values_view,
        block["m"].key_view(2),
        block["m"].string_view(0),
        block["s"].string_view(1),
      ]
      views.each do |view|
        view.read_only?.should be_true
        start = view.to_unsafe.address
        start.should be >= wire.to_unsafe.address
        (start + view.size).should be <= wire.to_unsafe.address + wire.bytesize
        expect_raises(Exception, /read-only/) { view[0] = 0_u8 }
      end
      block["v"].values.fill(0_u8)
      block["n"].null_map.not_nil!.fill(0_u8)
      block["a"].offsets.not_nil!.clear
      block["v"][0].should eq(0x0807060504030201_u64)
      block["n"][0].should be_nil
      block["a"][0].should eq(Bytes[44, 55])
      block["m"][0].should eq([{"k", "x\0\xff"}, {"k", "z"}])
      block["m"].string_view(2).empty?.should be_true
      block["s"].null_map_view.should be_nil
      expect_raises(IndexError) { block["s"].string_view(2) }
      expect_raises(ArgumentError) { block["v"].string_view(0) }
      expect_raises(ArgumentError) { block["s"].key_view(0) }
      out_io = RetainedOutput.new(wire)
      Native::Writer.new(out_io).write(block)
      out_io.output.to_slice.should eq(wire.to_slice)
      # UInt64 values, nullable flags and bytes, array ends and bytes,
      # map ends, keys and values, and the final two strings.
      out_io.shared_bytes.should eq(16 + 4 + (16 + 3) + (16 + 5 + 4) + 9)
    end

    it "keeps an escaped column and slice valid after a later failure and collection" do
      column, bytes = begin
        reader = Native::Reader.new(retained_block + retained_block + "\x01")
        first = reader.read.not_nil!
        reader.read.not_nil!
        expect_raises(Native::FormatError) { reader.read }
        {first["s"], first["v"].values_view}
      end
      GC.collect
      column[1].should eq("beta")
      bytes[0, 8].should eq(Bytes[1, 2, 3, 4, 5, 6, 7, 8])
    end

    it "isolates mutable caller IO and round-trips retained slices through RowBinary" do
      original = retained_block
      mutable = original.to_slice.dup
      block = Native::Reader.new(IO::Memory.new(mutable)).read.not_nil!
      mutable.fill(0_u8)
      block["s"].string_view(0).should eq("alpha".to_slice)
      block["m"].key_view(1).should eq("k".to_slice)
      block["m"].string_view(0).should eq("x\0\xff".to_slice)
      block["v"][1].should eq(42_u64)
      buffered = Native::Reader.new(original).read.not_nil!
      a, b = IO::Memory.new, IO::Memory.new
      RowBinary::Writer.new(a, block.schema).write(block)
      RowBinary::Writer.new(b, block.schema).write(buffered)
      b.to_slice.should eq(a.to_slice)
    end
  end
end
