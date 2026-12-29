require "./spec_helper"

describe "Adaptive LZ4 search boundaries" do
  it "still finds a match at the last legal start after an even stride" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    history = 1 << 16
    raw = Bytes.new(history + 31 + 13, 0_u8)
    31.times { |i| raw[history + i] = (1 + i).to_u8 }
    raw[history + 1, 8].copy_to(raw[history + 31, 8])
    frame = encoding.encode_lz4_record_frame(raw, workspace)
    # An eight-byte match from distance 30, then five final literals.
    frame[-8, 3].should eq(Bytes[30, 0, 0x50])
    CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
  end

  it "recovers short repeats at odd distances after a long literal run" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    state = 0xaab1_3927_73d2_776b_u64
    {20, 64}.each do |length|
      8.times do |phase|
        distance = 12_289 + phase * 2
        start = 65_536 + 128 + phase * 32
        raw = Bytes.new(start + distance + length + 128) do
          state = state &* 6_364_136_223_846_793_005_u64 &+ 1_442_695_040_888_963_407_u64
          (state >> 56).to_u8
        end
        raw[0, 65_536].fill(0_u8)
        independent = encoding.encode_lz4_record_frame(raw, workspace).size
        raw[start, length].copy_to(raw[start + distance, length])
        frame = encoding.encode_lz4_record_frame(raw, workspace)
        frame.size.should be <= independent - length + 6
        CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
      end
    end
  end
end
