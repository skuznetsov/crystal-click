require "./spec_helper"

describe CrystalClick::PartWriterInfrastructure::StreamEncoding do
  it "round-trips short boundaries, overlap copies, the raw block cap, and literal fallback" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new

    {1, 3, 4, 5, 7, 8, 11, 12, 16, 17, 4_095, 4_096, 4_097, 65_535, 65_536, 65_537}.each do |size|
      raw = Bytes.new(size) { |index| (index % 251).to_u8 }
      frame = encoding.encode_lz4_record_frame(raw, workspace)
      frame[CrystalClick::CompressedBlock::CHECKSUM_SIZE].should eq(CrystalClick::CompressedBlock::METHOD_LZ4)
      compressed_size = IO::ByteFormat::LittleEndian.decode(UInt32, frame[CrystalClick::CompressedBlock::CHECKSUM_SIZE + 1, 4])
      (compressed_size.to_i + CrystalClick::CompressedBlock::CHECKSUM_SIZE).should eq(frame.size)
      frame.size.should be <= encoding.encode_lz4_frame(raw).size
      CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
    end

    at_cap = Bytes.new(4 * 1024 * 1024) { |index| (index % 251).to_u8 }
    at_cap_frame = encoding.encode_lz4_record_frame(at_cap, workspace)
    CrystalClick::CompressedBlock.decode_all(at_cap_frame).should eq(at_cap)

    above_cap = Bytes.new(4 * 1024 * 1024 + 1) { |index| (index % 251).to_u8 }
    above_cap_frame = encoding.encode_lz4_record_frame(above_cap, workspace)
    above_cap_frame.should eq(encoding.encode_lz4_frame(above_cap))
    CrystalClick::CompressedBlock.decode_all(above_cap_frame).should eq(above_cap)
    expect_raises(ArgumentError, /empty/) { encoding.encode_lz4_record_frame(Bytes.empty, workspace) }
  end

  it "preserves bytes for a short overlapping match emitted through speculative literals" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    raw = Bytes.new(8_192)
    Random.new(823).random_bytes(raw)
    pattern = Bytes[0x11_u8, 0x22_u8, 0x33_u8, 0x44_u8]
    {0, 4, 8}.each do |index|
      12.times { |offset| raw[index + offset] = pattern[offset & 3] }
    end

    frame = encoding.encode_lz4_record_frame(raw, workspace)
    frame.size.should be < encoding.encode_lz4_frame(raw).size
    CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
  end
end

describe CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace do
  it "rejects aliased position bytes before clearing and repairs a resized exposed table" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    table = workspace.reset_positions
    table.size.should eq(1 << 14)
    aliased = table.to_unsafe.to_slice(table.size).to_unsafe_bytes[8, 8_192]
    aliased.fill(0x5a_u8)
    saved = aliased.dup

    expect_raises(ArgumentError, /overlaps/) { encoding.encode_lz4_size_frame(aliased, workspace) }
    aliased.should eq(saved)
    expect_raises(ArgumentError, /overlaps/) { encoding.encode_lz4_record_frame(aliased, workspace) }
    aliased.should eq(saved)

    table.clear
    raw = Bytes.new(8_192) { |index| (index % 97).to_u8 }
    frame = encoding.encode_lz4_match_frame(raw, workspace)
    workspace.reset_positions.size.should eq(1 << 14)
    CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
  end
end
