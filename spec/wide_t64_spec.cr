require "./spec_helper"
require "../src/crystal-click/internal/wide_merge_cursor"

private module WideT64Probe
  alias Encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding

  def self.keys : Bytes
    bytes = Bytes.new(8192 * 8 + 1)[1..]
    8192.times { |i| IO::ByteFormat::LittleEndian.encode(i.to_u64, bytes[i * 8, 8]) }
    bytes
  end

  def self.encode(bytes : Bytes, keys : Bool = true) : Bytes
    Encoding.encode_wide_words(bytes, Encoding::LZ4Workspace.new, keys: keys)
  end
end

describe CrystalClick::T64 do
  it "selects the chain, raw T64 and legacy LZ4, preserving frame hashes and bytes" do
    words = WideT64Probe.keys
    [{words, 0x91_u8}, {Bytes.new(512, 7_u8), 0x93_u8}, {words[0, 504], 0x82_u8}].each do |pair|
      raw, method = pair
      {true, false}.each do |keys|
        frame = WideT64Probe.encode(raw, keys)
        frame[16].should eq(method)
        hash = CrystalClick::CityHashV1.hash128(frame[16..])
        IO::ByteFormat::LittleEndian.decode(UInt64, frame[0, 8]).should eq(hash[0])
        IO::ByteFormat::LittleEndian.decode(UInt64, frame[8, 8]).should eq(hash[1])
        CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
      end
    end
    expect_raises(ArgumentError) { WideT64Probe.encode(words[1..]) }
  end

  it "charges the actual nested stage, bounds retained bytes and rejects aliasing" do
    raw = WideT64Probe.keys
    frame = WideT64Probe.encode(raw)
    ws = CrystalClick::CompressedBlock::DecodeWorkspace.new
    limits = CrystalClick::CompressedStreamLimits.new
    budget = CrystalClick::CompressedStreamBudget.new(limits)
    desc = CrystalClick::CompressedFrameIndex.new(frame, limits, budget).frames.first
    stage = CrystalClick::CompressedMarkReader.multiple_nested_size(frame, desc, limits)
    stage.should eq(CrystalClick::T64.encode(raw).size + 9)
    stricter = CrystalClick::CompressedStreamLimits.new(max_frame_decompressed_bytes: stage - 1)
    expect_raises(CrystalClick::CorruptPartError) do
      CrystalClick::CompressedMarkReader.multiple_nested_size(frame, desc, stricter)
    end
    CrystalClick::CompressedBlock.decode_frame_into(frame, 0_i64, ws).output.should eq(raw)
    ws.buffer_capacity.should eq(raw.size + stage)
    borrowed = ws.buffer_for(raw.size)[0, frame.size]
    frame.copy_to(borrowed)
    expect_raises(CrystalClick::BoundsError) do
      CrystalClick::CompressedBlock.decode_frame_into(borrowed, 0_i64, ws)
    end
    borrowed.should eq(frame)
  end

  it "rejects writer scratch as T64 input before modifying it" do
    ws = WideT64Probe::Encoding::LZ4Workspace.new
    table = ws.reset_positions
    bytes = table.to_unsafe.to_slice(table.size).to_unsafe_bytes
    scratch = ws.frame(Bytes.empty, 1024)
    {bytes[0, 512], scratch[0, 512]}.each do |input|
      saved = input.dup
      expect_raises(ArgumentError) do
        WideT64Probe::Encoding.encode_wide_words(input, ws, keys: true)
      end
      input.should eq(saved)
    end
  end

  it "rejects unaddressable output sizes even with a larger caller limit" do
    frame = WideT64Probe.encode(Bytes.new(512))
    IO::ByteFormat::LittleEndian.encode(0x80000000_u32, frame[21, 4])
    expect_raises(CrystalClick::CorruptPartError) do
      CrystalClick::CompressedBlock.decode_frame(frame, 0_i64, max_decompressed_size: 1_i64 << 32)
    end
  end

  it "rejects a changed T64 key frame and a checksum-valid disagreement with the mark" do
    parent = File.tempname("wide-t64-marks")
    Dir.mkdir(parent)
    begin
      path = File.join(parent, "part")
      keys = Slice(UInt64).new(8192) { |i| i.to_u64 }
      values = Slice(String).new(keys.size, "abcd")
      CrystalClick::WidePartWriter.write_uint64_string_pair(path, "pk", keys, "v", values)
      file = File.join(path, "#{CrystalClick::StreamName.hash("pk")}.bin")
      frame = File.read(file).to_slice.dup
      frame[16].should eq(0x91_u8)
      frame[0] ^= 1_u8
      File.write(file, frame)
      expect_raises(CrystalClick::CorruptPartError, /compressed frame checksum/) do
        CrystalClick::WideMergeCursor.new(path, "pk", "v").close
      end

      IO::ByteFormat::LittleEndian.encode(65528_u32, frame[21, 4])
      hash = CrystalClick::CityHashV1.hash128(frame[16..])
      IO::ByteFormat::LittleEndian.encode(hash[0], frame[0, 8])
      IO::ByteFormat::LittleEndian.encode(hash[1], frame[8, 8])
      File.write(file, frame)
      expect_raises(CrystalClick::CorruptPartError, /frame length disagrees with its mark/) do
        CrystalClick::WideMergeCursor.new(path, "pk", "v").close
      end
    ensure
      FileUtils.rm_rf(parent)
    end
  end
end
