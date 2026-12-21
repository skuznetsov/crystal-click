require "./spec_helper"

class CrystalClick::CompactColumnarPlan
  def row_binary_spec_decode(streams : CrystalClick::BinaryBulkStreams, rows : UInt64) : CrystalClick::CompactColumnarMark
    decode_mark(streams, rows, CrystalClick::BinaryCodecBudget.new(limits))
  end
end

private class RowBinarySpecSink < IO
  getter bytes = IO::Memory.new
  getter calls = 0

  def initialize(@limit : Int32? = nil)
  end

  def read(slice : Bytes) : Int32
    raise IO::Error.new("write only")
  end

  def write(slice : Bytes) : Nil
    if limit = @limit
      raise IO::Error.new("sink full") if @bytes.size + slice.size > limit
    end
    @calls += 1
    @bytes.write(slice)
  end
end

private def row_binary_spec_mark(
  type : CrystalClick::BinaryDataType,
  rows : Array(CrystalClick::BinaryValue),
  profile : CrystalClick::BinaryBulkProfile,
) : CrystalClick::CompactColumnarMark
  streams = CrystalClick::BinaryBulkCodec.encode(type, [rows], profile: profile)
  plan = CrystalClick::CompactColumnarPlan.new(type, profile, CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS)
  plan.row_binary_spec_decode(streams, rows.size.to_u64)
end

describe "CompactColumnarMark recursive RowBinary output" do
  it "writes nested tuples, arrays, nullable strings and fixed bytes in row order" do
    t = CrystalClick::BinaryDataType
    v = CrystalClick::BinaryValue
    number = t.primitive("UInt32")
    string = t.primitive("String")
    nullable = t.nullable(string)
    items = t.array(nullable)
    tuple = t.tuple([number, items, string] of CrystalClick::BinaryDataType, ["n", "items", "tail"])
    nested = t.array(tuple)
    long = "x" * 128
    values = [
      v.array(nested, [
        v.tuple(tuple, [
          v.fixed(number, Bytes[0x78, 0x56, 0x34, 0x12]),
          v.array(items, [v.nullable(nullable), v.nullable(nullable, v.string(string, Bytes[0, 0xff])), v.nullable(nullable, v.string(string, Bytes.empty))] of CrystalClick::BinaryValue),
          v.string(string, long.to_slice),
        ] of CrystalClick::BinaryValue),
        v.tuple(tuple, [
          v.fixed(number, Bytes[0xff, 0, 0x80, 0x7f]),
          v.array(items, [] of CrystalClick::BinaryValue),
          v.string(string, "z".to_slice),
        ] of CrystalClick::BinaryValue),
      ] of CrystalClick::BinaryValue),
      v.array(nested, [] of CrystalClick::BinaryValue),
    ] of CrystalClick::BinaryValue
    expected = IO::Memory.new
    expected.write(Bytes[2, 0x78, 0x56, 0x34, 0x12, 3, 1, 0, 2, 0, 0xff, 0, 0, 0x80, 1])
    expected << long
    expected.write(Bytes[0xff, 0, 0x80, 0x7f, 0, 1, 0x7a, 0])
    profile = CrystalClick::BinaryBulkProfile.with_size_stream
    mark = row_binary_spec_mark(nested, values, profile)
    other = row_binary_spec_mark(nested, [] of CrystalClick::BinaryValue, profile)
    GC.collect
    sink = RowBinarySpecSink.new
    sink.write_byte(42_u8)
    mark.write_row_binary(sink)
    other.write_row_binary(sink)
    mark.write_row_binary(sink)
    wanted = IO::Memory.new
    wanted.write_byte(42_u8)
    wanted.write(expected.to_slice)
    wanted.write(expected.to_slice)
    sink.bytes.to_slice.should eq(wanted.to_slice)
    expect_raises(IO::Error, "sink full") { mark.write_row_binary(RowBinarySpecSink.new(8)) }
    retry_sink = RowBinarySpecSink.new
    mark.write_row_binary(retry_sink)
    retry_sink.bytes.to_slice.should eq(expected.to_slice)
    retry_sink.calls.should eq(1)
  end

  it "writes multi-byte array lengths and preserves numeric payloads" do
    number = CrystalClick::BinaryDataType.primitive("Int16")
    array = CrystalClick::BinaryDataType.array(number)
    values = Array(CrystalClick::BinaryValue).new(128) do |index|
      CrystalClick::BinaryValue.fixed(number, Bytes[index.to_u8, 0xff])
    end
    rows = [CrystalClick::BinaryValue.array(array, values)]
    expected = IO::Memory.new
    expected.write(Bytes[0x80, 1])
    128.times { |index| expected.write(Bytes[index.to_u8, 0xff]) }
    [CrystalClick::BinaryBulkProfile.single_stream, CrystalClick::BinaryBulkProfile.with_size_stream].each do |profile|
      mark = row_binary_spec_mark(array, rows, profile)
      actual = IO::Memory.new
      mark.write_row_binary(actual)
      actual.to_slice.should eq(expected.to_slice)
    end
  end

  it "preserves scalar roots across buffer and VarUInt boundaries" do
    string = CrystalClick::BinaryDataType.primitive("String")
    lengths = [0, 4095, 4096, 4097, 16383, 16384, 32768]
    prefixes = [
      Bytes[0], Bytes[0xff, 0x1f], Bytes[0x80, 0x20], Bytes[0x81, 0x20],
      Bytes[0xff, 0x7f], Bytes[0x80, 0x80, 1], Bytes[0x80, 0x80, 2],
    ]
    expected = IO::Memory.new
    rows = lengths.map_with_index do |length, index|
      payload = Bytes.new(length) { |offset| ((offset + index) % 251).to_u8 }
      expected.write(prefixes[index])
      expected.write(payload)
      CrystalClick::BinaryValue.string(string, payload)
    end
    mark = row_binary_spec_mark(string, rows, CrystalClick::BinaryBulkProfile.with_size_stream)
    sink = RowBinarySpecSink.new
    mark.write_row_binary(sink)
    sink.bytes.to_slice.should eq(expected.to_slice)
    expect_raises(IO::Error, "sink full") { mark.write_row_binary(RowBinarySpecSink.new(4096)) }
    again = IO::Memory.new
    mark.write_row_binary(again)
    again.to_slice.should eq(expected.to_slice)
  end

  it "writes a fixed-width scalar root without framing" do
    number = CrystalClick::BinaryDataType.primitive("UInt64")
    payloads = [Bytes[0, 1, 2, 3, 4, 5, 6, 7], Bytes[0xff, 0xfe, 0xfd, 0xfc, 0xfb, 0xfa, 0xf9, 0xf8]]
    rows = payloads.map { |payload| CrystalClick::BinaryValue.fixed(number, payload) }
    mark = row_binary_spec_mark(number, rows, CrystalClick::BinaryBulkProfile.single_stream)
    output = RowBinarySpecSink.new
    mark.write_row_binary(output)
    output.calls.should eq(1)
    output.bytes.to_slice.should eq(Bytes[0, 1, 2, 3, 4, 5, 6, 7, 0xff, 0xfe, 0xfd, 0xfc, 0xfb, 0xfa, 0xf9, 0xf8])
  end

  it "interleaves fixed fields and strings around the output buffer boundary" do
    number = CrystalClick::BinaryDataType.primitive("UInt8")
    string = CrystalClick::BinaryDataType.primitive("String")
    tuple = CrystalClick::BinaryDataType.tuple([number, string, number] of CrystalClick::BinaryDataType)
    expected = IO::Memory.new
    lengths = [4091, 4092, 4093, 4096, 4097, 8192]
    prefixes = [Bytes[0xfb, 0x1f], Bytes[0xfc, 0x1f], Bytes[0xfd, 0x1f],
                Bytes[0x80, 0x20], Bytes[0x81, 0x20], Bytes[0x80, 0x40]]
    rows = lengths.map_with_index do |length, index|
      payload = Bytes.new(length, (index + 1).to_u8)
      expected.write_byte(index.to_u8)
      expected.write(prefixes[index])
      expected.write(payload)
      expected.write_byte(0xff_u8)
      CrystalClick::BinaryValue.tuple(tuple, [
        CrystalClick::BinaryValue.fixed(number, Bytes[index.to_u8]),
        CrystalClick::BinaryValue.string(string, payload),
        CrystalClick::BinaryValue.fixed(number, Bytes[0xff]),
      ] of CrystalClick::BinaryValue)
    end
    mark = row_binary_spec_mark(tuple, rows, CrystalClick::BinaryBulkProfile.with_size_stream)
    output = RowBinarySpecSink.new
    mark.write_row_binary(output)
    output.bytes.to_slice.should eq(expected.to_slice)
  end
end
