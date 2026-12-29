require "./spec_helper"
require "base64"

# Official ClickHouse 27.1.1.2425, MergeTree Wide parts, CODEC(T64) and
# CODEC(T64, LZ4). The vectors are complete compressed frames including the
# CityHash128 checksum. All columns were inserted from numbers() in order.
# The default T64 variant is byte transpose, UInt64 cookie 0x04.
private def t64_ch27_frame(name : String) : Bytes
  encoded = case name
            when "constant_chain"
              "reWT2izEPG2wDT9cH/Ne95ExAAAAOAAAAAKTgoIlAAAAGgAAAPALkxoAAAA4AAAABBAyVHaYutz+EDJUdpi63P4="
            when "constant_raw"
              "2f2XexZoYuBzljyrVNBt4ZMaAAAAOAAAAAQQMlR2mLrc/hAyVHaYutz+"
            when "full_chain"
              "kDA7mtrB+BD8c+K07Y/8rpFEAAAAIAAAAAKTgoI4AAAAGgIAALOTGgIAACAAAAAEAAEAIv//AgBDAAEA/xMADwEAJQ9AAP9tL4D/uQEkUAAAAAAA"
            when "full_raw"
              "ws3tUsbhMFj2F5TVp1ZzdJMaAgAAIAAAAAQAAAAAAAAAAP//////////AAEA/wAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAP8AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/wAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAP8AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAD/AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA/wAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgP8AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
            when "nine_bits_chain"
              "kF+/EIxidiGYEhfCQBPq+pHTAAAASAQAAAKTgoLHAAAA8gAAAPIFk/IAAABIBAAABAAwVHaYutz+/zEIAPF7A0yV3idwuQJLlN0mb7gBSpPcJW63AEmS2yRttv9IkdojbLX+R5DZImu0/UaP2CFqs/xFjtcgabL7RI3WH2ix+nA4HB6Px+PxQ4zVHmew+UKL1B1mr/hBitMcZa73QInSG2St9j+I0RpjrPU+h9AZYqv0PYbPGGGq8zyFzhdgqfI7hM0WX6jxOng8RwC/eIPMFV6n8DmCywABACOAPAAAAAAAAAA="
            when "nine_bits_raw"
              "GowU9L013d8w5twmW2YiRpPyAAAASAQAAAQAMFR2mLrc/v8xVHaYutz+A0yV3idwuQJLlN0mb7gBSpPcJW63AEmS2yRttv9IkdojbLX+R5DZImu0/UaP2CFqs/xFjtcgabL7RI3WH2ix+nA4HB6Px+PxQ4zVHmew+UKL1B1mr/hBitMcZa73QInSG2St9j+I0RpjrPU+h9AZYqv0PYbPGGGq8zyFzhdgqfI7hM0WX6jxOng8Ho/H4/F4g8wVXqfwOYLLAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAADwAAAAAAAAA"
            when "single_bit_chain"
              "VrFg/x55FOwoJA3fHkUjL5E5AAAACAIAAAKTgoItAAAAKgAAAPMEkyoAAAAIAgAABBAyVHaYutz+EQgAE6oBAIAAAAAAAAAAAA=="
            when "single_bit_raw"
              "5GTHTV3GQX5CTCPCkO6xv5MqAAAACAIAAAQQMlR2mLrc/hEyVHaYutz+qqqqqqqqqqoAAAAAAAAAAA=="
            else
              raise ArgumentError.new("unknown fixture")
            end
  Base64.decode(encoded)
end

private def t64_ch27_values(name : String) : Array(UInt64)
  case name
  when "constant"
    Array(UInt64).new(7, 0xfedcba9876543210_u64)
  when "single_bit"
    Array(UInt64).new(65) { |i| 0xfedcba9876543210_u64 + (i % 2).to_u64 }
  when "nine_bits"
    Array(UInt64).new(137) { |i| 0xfedcba9876543000_u64 + ((i * 73 + 3) % 512).to_u64 }
  when "full"
    [0_u64, 1_u64, 1_u64 << 63, UInt64::MAX]
  else
    raise ArgumentError.new("unknown fixture")
  end
end

private def t64_u64_bytes(values : Array(UInt64)) : Bytes
  bytes = Bytes.new(values.size * 8)
  values.each_with_index do |value, index|
    IO::ByteFormat::LittleEndian.encode(value, bytes[index * 8, 8])
  end
  bytes
end

private def t64_rechecksum(frame : Bytes) : Bytes
  digest = CrystalClick::CityHashV1.hash128(frame[16, frame.size - 16])
  IO::ByteFormat::LittleEndian.encode(digest[0], frame[0, 8])
  IO::ByteFormat::LittleEndian.encode(digest[1], frame[8, 8])
  frame
end

# Independent LZ4 literal block encoder for exercising nested invalid T64
# payloads. It deliberately emits no matches.
private def t64_literal_chain(raw : Bytes) : Bytes
  nested_data = raw[16, raw.size - 16]
  io = IO::Memory.new
  io.write_byte(({nested_data.size, 15}.min << 4).to_u8)
  if nested_data.size >= 15
    remaining = nested_data.size - 15
    while remaining >= 255
      io.write_byte(255_u8)
      remaining -= 255
    end
    io.write_byte(remaining.to_u8)
  end
  io.write(nested_data)
  lz4 = io.to_slice
  frame = Bytes.new(16 + 9 + 3 + 9 + lz4.size, 0_u8)
  frame[16] = 0x91_u8
  IO::ByteFormat::LittleEndian.encode((frame.size - 16).to_u32, frame[17, 4])
  frame[21, 4].copy_from(raw[21, 4])
  frame[25] = 2_u8
  frame[26] = 0x93_u8
  frame[27] = 0x82_u8
  frame[28] = 0x82_u8
  IO::ByteFormat::LittleEndian.encode((9 + lz4.size).to_u32, frame[29, 4])
  IO::ByteFormat::LittleEndian.encode(nested_data.size.to_u32, frame[33, 4])
  lz4.copy_to(frame[37, lz4.size])
  t64_rechecksum(frame)
end

private def t64_expect_rejection(frame : Bytes)
  error = expect_raises(Exception) { CrystalClick::CompressedBlock.decode_all(frame) }
  (error.is_a?(CrystalClick::Error) || error.is_a?(ArgumentError)).should be_true
  workspace = CrystalClick::CompressedBlock::DecodeWorkspace.new(padded_lz4: true)
  expect_raises(error.class) do
    CrystalClick::CompressedBlock.decode_frame_into(frame, 0_i64, workspace)
  end
end

# Slow, bit-addressed reference encoder. The checked-in ClickHouse frames
# below also check this oracle, independently of the production encoder.
private def t64_reference_frame(values : Array(UInt64)) : Bytes
  lo = values.min
  hi = values.max
  bits = 64 - (lo ^ hi).leading_zeros_count.to_i
  matrices = (values.size + 63) // 64
  frame = Bytes.new(25 + 17 + matrices * bits * 8, 0_u8)
  frame[16] = 0x93_u8
  IO::ByteFormat::LittleEndian.encode((frame.size - 16).to_u32, frame[17, 4])
  IO::ByteFormat::LittleEndian.encode((values.size * 8).to_u32, frame[21, 4])
  frame[25] = 4_u8
  IO::ByteFormat::LittleEndian.encode(lo, frame[26, 8])
  IO::ByteFormat::LittleEndian.encode(hi, frame[34, 8])

  full = bits // 8
  extra = bits % 8
  values.each_with_index do |value, index|
    base = 42 + (index // 64) * bits * 8
    row = index % 64
    full.times do |byte|
      frame[base + byte * 64 + row] = (value >> (byte * 8)).to_u8!
    end
    extra.times do |bit|
      if ((value >> (full * 8 + bit)) & 1_u64) != 0
        offset = base + full * 64 + bit * 8 + row // 8
        frame[offset] |= (1_u8 << (row % 8))
      end
    end
  end
  t64_rechecksum(frame)
end

describe "ClickHouse 27.1 UInt64 T64 byte transpose" do
  it "decodes independent T64 and T64/LZ4 frames including constant, tail and full-width values" do
    {"constant", "single_bit", "nine_bits"}.each do |name|
      {"raw", "chain"}.each do |codec|
        frame = t64_ch27_frame("#{name}_#{codec}")
        frame[16].should eq(codec == "raw" ? 0x93_u8 : 0x91_u8)
        t64_rechecksum(frame.dup).should eq(frame)
        expected = t64_u64_bytes(t64_ch27_values(name))
        CrystalClick::CompressedBlock.decode_all(frame).should eq(expected)
        CrystalClick::CompressedBlock.decode_all(t64_literal_chain(frame)).should eq(expected) if codec == "raw"
      end
    end
    {"full_raw", "full_chain"}.each do |name|
      frame = t64_ch27_frame(name)
      t64_rechecksum(frame.dup).should eq(frame)
      CrystalClick::CompressedBlock.decode_all(frame).should eq(t64_u64_bytes(t64_ch27_values("full")))
    end
  end

  it "covers every stored width and matrix boundary against the bit-addressed oracle" do
    # Verify the independent encoder against bytes emitted by ClickHouse.
    {"constant", "single_bit", "nine_bits", "full"}.each do |name|
      t64_reference_frame(t64_ch27_values(name)).should eq(t64_ch27_frame("#{name}_raw"))
    end

    (1..64).each do |width|
      mask = width == 64 ? UInt64::MAX : (1_u64 << width) - 1
      common = 0xfedcba9876543210_u64 & ~mask
      [2, 7, 8, 9, 63, 64, 65, 127, 128, 129].each do |count|
        values = Array(UInt64).new(count) do |i|
          low = ((i.to_u64 &* 0x9e3779b97f4a7c15_u64) ^ (i.to_u64 >> 2)) & mask
          common | low
        end
        values[0] = common
        values[1] = common | mask
        frame = t64_reference_frame(values)
        expected = t64_u64_bytes(values)
        CrystalClick::T64.encode(expected).should eq(frame[25..])
        CrystalClick::CompressedBlock.decode_all(frame).should eq(expected)
        if {1, 8, 9, 16, 17, 32, 33, 63, 64}.includes?(width) && count == 65
          CrystalClick::CompressedBlock.decode_all(t64_literal_chain(frame)).should eq(expected)
        end
      end
    end
  end

  it "checks both extrema in every narrow lane including the last full group before a tail" do
    # Only one lane holds the true minimum or maximum. Move the declared
    # bound inwards without changing the shared prefix or matrix geometry.
    {3, 7, 8, 9, 15, 16, 17, 23}.each do |width|
      prefix = 0xfedcba9800000000_u64
      mask = (1_u64 << width) - 1
      8.times do |lane|
        values = Array(UInt64).new(75, prefix | (mask >> 1))
        values[64 + lane] = prefix
        values[64 + (lane + 1) % 8] = prefix | mask
        frame = t64_reference_frame(values)
        CrystalClick::CompressedBlock.decode_all(frame).should eq(t64_u64_bytes(values))
        { {26, prefix + 1}, {34, prefix | (mask - 1)} }.each do |offset, changed|
          bad = frame.dup
          IO::ByteFormat::LittleEndian.encode(changed, bad[offset, 8])
          t64_rechecksum(bad)
          {bad, t64_literal_chain(bad)}.each do |encoded|
            expect_raises(CrystalClick::CorruptPartError, "T64 extrema mismatch") do
              CrystalClick::CompressedBlock.decode_all(encoded)
            end
          end
        end
      end
    end
  end

  it "uses private LZ4 padding only within the nested stage limit and accounts for it" do
    values = [0_u64, 0x7fff_u64]
    plain = t64_reference_frame(values)
    nested = t64_literal_chain(plain)
    raw = t64_u64_bytes(values)
    stage = plain.size - CrystalClick::CompressedBlock::CHECKSUM_SIZE
    pad = CrystalClick::LZ4::PADDING_SIZE
    {0, pad - 1, pad}.each do |spare|
      limit = (stage + spare).to_i64
      workspace = CrystalClick::CompressedBlock::DecodeWorkspace.new(padded_lz4: true)
      frame = workspace.decode_owned(nested, 65536_i64, limit)
      frame.output.should eq(raw)
      workspace.buffer_capacity.should eq(stage + (spare == pad ? pad : 0))
      # Reusing the private stage may not overwrite a transferred result.
      changed = t64_literal_chain(t64_reference_frame([1_u64, 0x7ffe_u64]))
      workspace.decode_owned(changed, 65536_i64, limit).output.should_not eq(raw)
      frame.output.should eq(raw)
      expect_raises(CrystalClick::CorruptPartError) do
        workspace.decode_owned(nested, 65536_i64, stage.to_i64 - 1)
      end
    end
    exact = CrystalClick::CompressedBlock::DecodeWorkspace.new
    exact.decode_owned(nested, 65536_i64, 65536_i64).output.should eq(raw)
    exact.buffer_capacity.should eq(stage)
  end

  it "keeps transferred frames intact across smaller, exact and malformed nested stages" do
    workspace = CrystalClick::CompressedBlock::DecodeWorkspace.new(padded_lz4: true)
    # The independent ClickHouse vectors contain LZ4 matches.
    full = workspace.decode_owned(t64_ch27_frame("full_chain"), 65536_i64, 65536_i64)
    capacity = workspace.buffer_capacity
    nine = workspace.decode_owned(t64_ch27_frame("nine_bits_chain"), 65536_i64, 65536_i64)
    small = t64_reference_frame([0_u64, 0x7fff_u64])
    limit = small.size.to_i64 - CrystalClick::CompressedBlock::CHECKSUM_SIZE
    chain = t64_literal_chain(small)
    expected = t64_u64_bytes([0_u64, 0x7fff_u64])
    workspace.decode_owned(chain, 65536_i64, 65536_i64).output.should eq(expected)
    workspace.decode_owned(chain, 65536_i64, limit).output.should eq(expected)
    capacity.should be > limit
    workspace.buffer_capacity.should eq(capacity)

    broken = t64_ch27_frame("full_chain")
    # The first token has eleven literals. Its match cannot use distance zero.
    broken[37].should eq(0xb3_u8)
    broken[49, 2].fill(0_u8)
    expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
      workspace.decode_owned(t64_rechecksum(broken), 65536_i64, 65536_i64)
    end
    workspace.decode_owned(chain, 65536_i64, limit).output.should eq(expected)
    full.output.should eq(t64_u64_bytes(t64_ch27_values("full")))
    nine.output.should eq(t64_u64_bytes(t64_ch27_values("nine_bits")))
  end

  it "decodes individual frames with offsets and a reused workspace" do
    workspace = CrystalClick::CompressedBlock::DecodeWorkspace.new
    {"full_chain", "nine_bits_raw", "constant_chain", "single_bit_raw"}.each do |name|
      values = t64_ch27_values(name.sub(/_(raw|chain)$/, ""))
      expected = t64_u64_bytes(values)
      frame = t64_ch27_frame(name)
      data = IO::Memory.new
      data.write(Bytes[1, 2, 3])
      data.write(frame)
      data.write(Bytes[4, 5])
      decoded = CrystalClick::CompressedBlock.decode_frame(data.to_slice, 3_i64)
      decoded.end_offset.should eq((3 + frame.size).to_i64)
      decoded.output.should eq(expected)
      reused = CrystalClick::CompressedBlock.decode_frame_into(data.to_slice, 3_i64, workspace)
      reused.end_offset.should eq(decoded.end_offset)
      reused.output.should eq(expected)
    end
  end

  it "decodes mixed consecutive frames and enforces aggregate and frame limits" do
    frames = [t64_ch27_frame("constant_raw"), t64_ch27_frame("nine_bits_chain"), t64_ch27_frame("full_chain")]
    stream = IO::Memory.new
    expected = IO::Memory.new
    frames.each_with_index do |frame, index|
      stream.write(frame)
      name = ["constant", "nine_bits", "full"][index]
      expected.write(t64_u64_bytes(t64_ch27_values(name)))
    end
    CrystalClick::CompressedBlock.decode_all(stream.to_slice).should eq(expected.to_slice)
    expect_raises(CrystalClick::Error) do
      CrystalClick::CompressedBlock.decode_all(stream.to_slice, max_output_size: expected.size.to_i64 - 1)
    end
    expect_raises(CrystalClick::Error) do
      CrystalClick::CompressedBlock.decode_all(frames[1], max_decompressed_size: 8_i64)
    end
    expect_raises(CrystalClick::Error) do
      CrystalClick::CompressedBlock.decode_all(frames[1], max_compressed_size: 10_i64)
    end
  end

  it "rejects unsupported cookies and invalid min/max with valid checksums" do
    original = t64_ch27_frame("single_bit_raw")
    [0x03_u8, 0x44_u8, 0x84_u8, 0xff_u8].each do |cookie|
      frame = original.dup
      frame[25] = cookie
      t64_expect_rejection(t64_rechecksum(frame))
      t64_expect_rejection(t64_literal_chain(frame))
    end

    inverted = original.dup
    min = IO::ByteFormat::LittleEndian.decode(UInt64, inverted[26, 8])
    max = IO::ByteFormat::LittleEndian.decode(UInt64, inverted[34, 8])
    IO::ByteFormat::LittleEndian.encode(max, inverted[26, 8])
    IO::ByteFormat::LittleEndian.encode(min, inverted[34, 8])
    t64_expect_rejection(t64_rechecksum(inverted))
    t64_expect_rejection(t64_literal_chain(inverted))
  end

  it "rejects inconsistent T64 geometry after valid framing and checksums" do
    original = t64_ch27_frame("single_bit_raw")
    [0_u32, 519_u32, 512_u32, 1032_u32, UInt32::MAX].each do |size|
      frame = original.dup
      IO::ByteFormat::LittleEndian.encode(size, frame[21, 4])
      t64_expect_rejection(t64_rechecksum(frame))
      t64_expect_rejection(t64_literal_chain(frame))
    end

    # Remove/add a byte in the matrix while keeping the enclosing size valid.
    shortened = original[0, original.size - 1].dup
    IO::ByteFormat::LittleEndian.encode((shortened.size - 16).to_u32, shortened[17, 4])
    t64_expect_rejection(t64_rechecksum(shortened))
    t64_expect_rejection(t64_literal_chain(shortened))

    extended = Bytes.new(original.size + 1, 0_u8)
    original.copy_to(extended)
    IO::ByteFormat::LittleEndian.encode((extended.size - 16).to_u32, extended[17, 4])
    t64_expect_rejection(t64_rechecksum(extended))
    t64_expect_rejection(t64_literal_chain(extended))

    # An otherwise well-sized matrix must not encode data in its padded
    # lanes, and its stated extrema must be represented by the values.
    padding = original.dup
    padding[50] |= 2_u8
    t64_expect_rejection(t64_rechecksum(padding))
    t64_expect_rejection(t64_literal_chain(padding))

    extrema = original.dup
    extrema[42, extrema.size - 42].fill(0_u8)
    t64_expect_rejection(t64_rechecksum(extrema))
    t64_expect_rejection(t64_literal_chain(extrema))

    constant = t64_ch27_frame("constant_raw")
    extended = Bytes.new(constant.size + 1, 0_u8)
    constant.copy_to(extended)
    IO::ByteFormat::LittleEndian.encode((extended.size - 16).to_u32, extended[17, 4])
    t64_expect_rejection(t64_rechecksum(extended))
  end

  it "rejects unexpected chains, nested sizes and truncated frames" do
    original = t64_ch27_frame("nine_bits_chain")
    [{25, 0_u8}, {25, 1_u8}, {25, 3_u8}, {26, 0x92_u8}, {27, 0x90_u8}, {28, 0x90_u8}].each do |mutation|
      frame = original.dup
      frame[mutation[0]] = mutation[1]
      t64_expect_rejection(t64_rechecksum(frame))
    end
    [{29, 0_u32}, {29, UInt32::MAX}, {33, 0_u32}, {33, UInt32::MAX}].each do |mutation|
      frame = original.dup
      IO::ByteFormat::LittleEndian.encode(mutation[1], frame[mutation[0], 4])
      t64_expect_rejection(t64_rechecksum(frame))
    end
    [0, 15, 24, original.size - 1].each do |size|
      t64_expect_rejection(original[0, size])
    end
  end
end
