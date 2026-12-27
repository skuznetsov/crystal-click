require "./spec_helper"

private def numeric_bulk_stream(bytes : Bytes, offsets : Array(UInt64)) : CrystalClick::BinaryBulkStreams
  CrystalClick::BinaryBulkStreams.new(offsets.size - 1, {
    "root.data" => CrystalClick::BinaryBulkStream.new(bytes, offsets),
  } of String => CrystalClick::BinaryBulkStream)
end

@[NoInline]
private def retain_interior_numeric_value : CrystalClick::BinaryValue
  bytes = Bytes.new(8 * 9000) { |index| ((index * 17 + 3) & 255).to_u8 }
  streams = numeric_bulk_stream(bytes, [0_u64, bytes.size.to_u64])
  limits = CrystalClick::BinaryCodecLimits.new(8, 100_000, 100_000, 1_000_000)
  values = CrystalClick::BinaryBulkCodec.decode(CrystalClick::BinaryDataType.primitive("UInt64"), streams, [9000_u64], limits: limits)[0]
  retained = values[8192 + 31]
  streams.stream("root.data").borrowed_slice(0, bytes.size).fill(0_u8)
  bytes.fill(0_u8)
  retained
end

describe "primitive numeric BinaryBulk roots" do
  it "preserves exact types, bits, selected marks, and detached value ownership" do
    {"UInt8" => 1, "UInt16" => 2, "UInt32" => 4, "UInt64" => 8,
     "Int8" => 1, "Int16" => 2, "Int32" => 4, "Int64" => 8,
     "Float32" => 4, "Float64" => 8}.each do |name, width|
      type = CrystalClick::BinaryDataType.primitive(name)
      bytes = Bytes.new(4 * width) { |index| ((index * 37 + 11) & 255).to_u8 }
      streams = numeric_bulk_stream(bytes, [0_u64, width.to_u64, (3 * width).to_u64, (4 * width).to_u64])
      budget = CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryCodecLimits.default)
      result = CrystalClick::BinaryBulkCodec.decode_with_budget(type, streams, [1_u64, 2_u64, 1_u64], budget, first_mark: 1, mark_count: 1)
      result.size.should eq(1)
      result[0].size.should eq(2)
      result[0].each_with_index do |value, index|
        value.type.should eq(type)
        value.bytes.should eq(bytes[(index + 1) * width, width])
        snapshot = value.bytes
        snapshot[0] ^= 0xff_u8
        value.bytes.should eq(bytes[(index + 1) * width, width])
      end
      streams.stream("root.data").borrowed_slice(width, 1)[0] ^= 0xff_u8
      result[0][0].bytes.should eq(bytes[width, width])

      limits = CrystalClick::BinaryCodecLimits.new(8, budget.node_count, 1000, budget.wire_byte_count)
      exact = CrystalClick::BinaryCodecBudget.new(limits)
      CrystalClick::BinaryBulkCodec.decode_with_budget(type, streams, [1_u64, 2_u64, 1_u64], exact, first_mark: 1, mark_count: 1)
      {exact.node_count, exact.element_count, exact.wire_byte_count}.should eq({budget.node_count, budget.element_count, budget.wire_byte_count})
      limited = CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryCodecLimits.new(8, budget.node_count - 1, 1000, budget.wire_byte_count))
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::BinaryBulkCodec.decode_with_budget(type, streams, [1_u64, 2_u64, 1_u64], limited, first_mark: 1, mark_count: 1)
      end
    end
  end

  it "rejects truncated, trailing, and malformed numeric lanes" do
    type = CrystalClick::BinaryDataType.primitive("UInt32")
    [
      numeric_bulk_stream(Bytes[1_u8, 2_u8, 3_u8], [0_u64, 3_u64]),
      numeric_bulk_stream(Bytes[1_u8, 2_u8, 3_u8, 4_u8, 5_u8], [0_u64, 5_u64]),
      numeric_bulk_stream(Bytes[1_u8, 2_u8, 3_u8, 4_u8], [1_u64, 4_u64]),
    ].each do |streams|
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::BinaryBulkCodec.decode(type, streams, [1_u64])
      end
    end
  end

  it "preserves floating NaN payloads, signed zero, and empty marks" do
    type = CrystalClick::BinaryDataType.primitive("Float32")
    bytes = Bytes[0x45_u8, 0x23_u8, 0xc1_u8, 0x7f_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x80_u8]
    streams = numeric_bulk_stream(bytes, [0_u64, 0_u64, 8_u64])
    values = CrystalClick::BinaryBulkCodec.decode(type, streams, [0_u64, 2_u64])
    values[0].should be_empty
    values[1].map(&.as_float32_bits).should eq([0x7fc12345_u32, 0x80000000_u32])
  end

  it "retains detached values across batch boundaries and collection" do
    type = CrystalClick::BinaryDataType.primitive("UInt64")
    bytes = Bytes.new(8 * 9000) { |index| ((index * 17 + 3) & 255).to_u8 }
    streams = numeric_bulk_stream(bytes, [0_u64, bytes.size.to_u64])
    limits = CrystalClick::BinaryCodecLimits.new(8, 100_000, 100_000, 1_000_000)
    values = CrystalClick::BinaryBulkCodec.decode(type, streams, [9000_u64], limits: limits)[0]
    retained = [values[0], values[4095], values[4096], values[8191], values[8192], values[8999]]
    values.clear
    streams.stream("root.data").borrowed_slice(0, bytes.size).fill(0_u8)
    GC.collect
    [0, 4095, 4096, 8191, 8192, 8999].each_with_index do |row, index|
      retained[index].bytes.should eq(bytes[row * 8, 8])
    end
  end

  it "keeps copied Bool and fixed payloads independent of writable snapshots" do
    bool = CrystalClick::BinaryValue.bool(CrystalClick::BinaryDataType.primitive("Bool"), true)
    snapshot = bool.bytes
    snapshot[0] = 0_u8
    bool.bytes.should eq(Bytes[1_u8])
    input = Bytes[1_u8, 2_u8, 3_u8, 4_u8]
    value = CrystalClick::BinaryValue.fixed(CrystalClick::BinaryDataType.primitive("UInt32"), input)
    input.fill(0_u8)
    value.bytes.should eq(Bytes[1_u8, 2_u8, 3_u8, 4_u8])
  end

  it "keeps a single interior value alive after its source and siblings are dropped" do
    retained = retain_interior_numeric_value
    3.times { GC.collect }
    expected = Bytes.new(8) { |index| ((((8192 + 31) * 8 + index) * 17 + 3) & 255).to_u8 }
    retained.bytes.should eq(expected)
  end

  it "rejects invalid or oversized numeric batches" do
    uint64 = CrystalClick::BinaryDataType.primitive("UInt64")
    expect_raises(ArgumentError) { CrystalClick::BinaryValue.each_fixed_numeric_batch(uint64, Bytes.new(7)) { } }
    expect_raises(ArgumentError) { CrystalClick::BinaryValue.each_fixed_numeric_batch(uint64, Bytes.new(32 * 1024 + 8)) { } }
    expect_raises(ArgumentError) do
      CrystalClick::BinaryValue.each_fixed_numeric_batch(CrystalClick::BinaryDataType.primitive("Bool"), Bytes[1_u8]) { }
    end
  end
end
