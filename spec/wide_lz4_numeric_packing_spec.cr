require "./spec_helper"

private def wide_packing_final_literal_count(payload : Bytes) : Int32
  cursor = 0
  final_literal_count = 0
  loop do
    token = payload[cursor]
    cursor += 1
    literal_count = (token >> 4).to_i
    if literal_count == 15
      loop do
        extension = payload[cursor].to_i
        cursor += 1
        literal_count += extension
        break if extension < 255
      end
    end
    cursor += literal_count
    final_literal_count = literal_count
    break if cursor == payload.size
    cursor += 2
    match_count = (token & 0x0f).to_i
    if match_count == 15
      loop do
        extension = payload[cursor].to_i
        cursor += 1
        break if extension < 255
      end
    end
  end
  final_literal_count
end

describe CrystalClick::WidePartWriter do
  it "packs repeated UInt64 values in bounded multi-mark Wide frames" do
    parent = File.tempname("crystal-click-wide-packing-repeated-u64")
    Dir.mkdir(parent)
    destination = File.join(parent, "part")
    keys = Array(UInt64).new(65_536) { |index| index.to_u64 }
    values = Array(UInt64).new(65_536) { |index| (index % 251).to_u64 }

    begin
      CrystalClick::WidePartWriter.write_uint64_typed_pair(
        destination,
        "pk",
        keys.to_unsafe.to_slice(keys.size),
        "v",
        values.to_unsafe.to_slice(values.size),
        rows_per_mark: 8_192
      ).should eq(destination)

      reader = CrystalClick::WidePart.open_typed(destination, "v")
      reader.mark_count.should eq(8)
      reader.read_uint64("v").should eq(values)
      data_path = File.join(destination, "#{CrystalClick::StreamName.hash("v")}.bin")
      File.size(data_path).should be < 128 * 1024
      CrystalClick::CompressedBlock.decode_all(File.read(data_path).to_slice).size.should eq(values.size * sizeof(UInt64))

      direct_destination = File.join(parent, "direct")
      CrystalClick::WidePartWriter.write_uint64_pair(
        direct_destination,
        "pk",
        keys.to_unsafe.to_slice(keys.size),
        "v",
        values.to_unsafe.to_slice(values.size),
        rows_per_mark: 8_192
      ).should eq(direct_destination)
      CrystalClick::WidePart.open(direct_destination, "v").read_uint64("v").should eq(values)
      direct_data = File.join(direct_destination, "#{CrystalClick::StreamName.hash("v")}.bin")
      File.size(direct_data).should be < 128 * 1024
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "keeps four-byte collisions from becoming invalid eight-byte matches" do
    parent = File.tempname("crystal-click-wide-packing-prefix-collision")
    Dir.mkdir(parent)
    destination = File.join(parent, "part")
    keys = Array(UInt64).new(8_192) { |index| index.to_u64 }
    values = Array(UInt64).new(8_192) do |index|
      index < 512 ? ((index.to_u64 << 32) | 1_u64) : 7_u64
    end

    begin
      CrystalClick::WidePartWriter.write_uint64_typed_pair(
        destination,
        "pk",
        keys.to_unsafe.to_slice(keys.size),
        "v",
        values.to_unsafe.to_slice(values.size),
        rows_per_mark: 8_192
      ).should eq(destination)

      reader = CrystalClick::WidePart.open_typed(destination, "v")
      reader.read_uint64("v").should eq(values)
      data_path = File.join(destination, "#{CrystalClick::StreamName.hash("v")}.bin")
      File.size(data_path).should be < values.size * sizeof(UInt64)
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "keeps the literal frame for high-entropy UInt64 values" do
    parent = File.tempname("crystal-click-wide-packing-high-entropy")
    Dir.mkdir(parent)
    destination = File.join(parent, "part")
    keys = Array(UInt64).new(8_192) { |index| index.to_u64 }
    state = 0x9e37_79b9_7f4a_7c15_u64
    values = Array(UInt64).new(8_192) do
      state = (state &* 6_364_136_223_846_793_005_u64) &+ 1_442_695_040_888_963_407_u64
      state
    end
    raw = Bytes.new(values.size * sizeof(UInt64))
    values.each_with_index { |value, index| CrystalClick::PartWriterInfrastructure::StreamEncoding.write_uint64_le(raw, index * 8, value) }

    begin
      CrystalClick::WidePartWriter.write_uint64_typed_pair(
        destination,
        "pk",
        keys.to_unsafe.to_slice(keys.size),
        "v",
        values.to_unsafe.to_slice(values.size),
        rows_per_mark: 8_192
      ).should eq(destination)

      reader = CrystalClick::WidePart.open_typed(destination, "v")
      reader.read_uint64("v").should eq(values)
      data_path = File.join(destination, "#{CrystalClick::StreamName.hash("v")}.bin")
      File.read(data_path).to_slice.should eq(
        CrystalClick::PartWriterInfrastructure::StreamEncoding.encode_lz4_frame(raw)
      )
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "keeps the first unequal byte after short, long and unaligned LZ4 matches" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    {8, 16, 272, 528}.each do |prefix|
      8.times do |lane|
        # Overlapping matches at distance one. Shift the source as well as
        # the mismatch so a native word load cannot assume alignment.
        raw = Bytes.new(8200, 0xab_u8)[lane, 8192]
        raw[1 + prefix + lane] ^= 0x80_u8
        raw[-6 - lane] ^= 1_u8
        frame = encoding.encode_lz4_match_frame(raw, workspace)
        frame.size.should be < 128
        CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
        payload = frame[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE..]
        wide_packing_final_literal_count(payload).should be >= 5
      end
    end
  end

  it "leaves at least five final literals when a match starts near block end" do
    raw = Bytes.new(8_192)
    state = 0x243f_6a88_85a3_08d3_u64
    raw.size.times do |index|
      raw[index] = if index < 4_096
                     (index % 31).to_u8
                   else
                     state = (state &* 6_364_136_223_846_793_005_u64) &+ 1_442_695_040_888_963_407_u64
                     (state >> 56).to_u8
                   end
    end
    marker = Bytes[0xf1_u8, 0x77_u8, 0x2c_u8, 0xa9_u8, 0x5d_u8, 0x31_u8, 0xe0_u8, 0x8b_u8]
    marker.copy_to(raw[5_000, marker.size])
    final_match_start = raw.size - 12
    marker.copy_to(raw[final_match_start, marker.size])
    raw[raw.size - 4, 4].copy_from(Bytes[0x11_u8, 0x22_u8, 0x33_u8, 0x44_u8])

    frame = CrystalClick::PartWriterInfrastructure::StreamEncoding.encode_lz4_match_frame(raw)
    payload = frame[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE, frame.size - CrystalClick::CompressedBlock::FRAME_HEADER_SIZE]
    CrystalClick::LZ4.decode(payload, raw.size).should eq(raw)
    wide_packing_final_literal_count(payload).should be >= 5
    frame.size.should be < CrystalClick::PartWriterInfrastructure::StreamEncoding.encode_lz4_frame(raw).size
  end

  it "seeks across differently sized frames and a short last mark" do
    parent = File.tempname("crystal-click-mixed-granules")
    Dir.mkdir(parent)
    path = File.join(parent, "part")
    keys = Slice(UInt64).new(16_403) { |i| i.to_u64 }
    values = Slice(UInt64).new(keys.size) do |i|
      i < 8192 ? UInt64::MAX : (i.to_u64 &* 0x9e37_79b9_7f4a_7c15_u64)
    end
    begin
      CrystalClick::WidePartWriter.write_uint64_typed_pair(path, "pk", keys, "v", values)
      reader = CrystalClick::WidePart.open_typed(path, "v")
      reader.mark_count.should eq(3)
      reader.read_uint64_mark_range("v", 1, 2).should eq(values[8192..].to_a)
      reader.read_uint64_mark_range("v", 0, 1).should eq(values[0, 8192].to_a)
      reader.read_uint64_mark_range("v", 2, 1).should eq(values[-19, 19].to_a)
    ensure
      FileUtils.rm_rf(parent)
    end
  end
end

describe "Wide UInt64/String physical packing" do
  it "packs keys and lengths and seeks across the short LZ4 tail" do
    parent = File.tempname("crystal-click-wide-records")
    Dir.mkdir(parent)
    keys = Slice(UInt64).new(16_391) { |i| i.to_u64 }
    values = Slice(String).new(keys.size) do |i|
      String.new(Slice[(i % 4).to_u64, (i // 4).to_u64].to_unsafe_bytes)
    end
    begin
      path = File.join(parent, "part")
      CrystalClick::WidePartWriter.write_uint64_string_pair(path, "pk", keys, "v", values)
      part = CrystalClick::WidePart.open_typed(path, "v")
      part.read_string_mark_range("v", 1, 2).should eq(values[8192..].to_a)
      part.read_string_mark_range("v", 0, 1).should eq(values[0, 8192].to_a)
      File.size(File.join(path, "#{CrystalClick::StreamName.hash("v.size")}.bin")).should be < 2048
      File.size(File.join(path, "#{CrystalClick::StreamName.hash("v")}.bin")).should be < keys.size * 5
      data = File.read(File.join(path, "#{CrystalClick::StreamName.hash("pk")}.bin")).to_slice
      data.size.should be < keys.size
      offset = 0_i64
      {0x91_u8, 0x91_u8, 0x82_u8}.each do |method|
        data[offset.to_i + 16].should eq(method)
        offset = CrystalClick::CompressedBlock.decode_frame(data, offset).end_offset
      end
      offset.should eq(data.size)
      key_reader = CrystalClick::WidePart.open_typed(path, "pk")
      key_reader.read_uint64_mark_range("pk", 1, 2).should eq(keys[8192..].to_a)
      key_reader.read_uint64_mark_range("pk", 0, 1).should eq(keys[0, 8192].to_a)
    ensure
      FileUtils.rm_rf(parent)
    end
  end
end

describe CrystalClick::PartWriterInfrastructure::StreamEncoding do
  it "keeps long periodic matches even when a counter wraps well past the sample" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    {2, 17, 251, 997}.each do |period|
      raw = Bytes.new(131_072)
      8192.times do |i|
        IO::ByteFormat::LittleEndian.encode((i % period).to_u64, raw[16 * i, 8])
      end
      packed = encoding.encode_lz4_record_frame(raw, workspace)
      CrystalClick::CompressedBlock.decode_all(packed).should eq(raw)
      packed.should eq(encoding.encode_lz4_match_frame(raw))
    end
  end

  it "checks the entire proposed match and keeps LZ4 tails on both record alignments" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    {0, 8}.each do |shift|
      {1, 3, 8}.each do |period|
        16.times do |tail|
          raw = Bytes.new(8224, 0xa5_u8)[tail, 8192 + tail]
          512.times do |i|
            IO::ByteFormat::LittleEndian.encode((i % period).to_u64, raw[16 * i + 8 - shift, 8])
            n = (i // period).to_u64 + 0xfff0_u64
            n += 0x01000000_u64 if i > 300
            IO::ByteFormat::LittleEndian.encode(n, raw[16 * i + shift, 8])
          end
          frame = encoding.encode_lz4_record_frame(raw, workspace)
          frame.size.should be < raw.size // 2
          CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
          wide_packing_final_literal_count(frame[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE..]).should be >= 5
          # The probe passes, but a byte near the end breaks the record.
          raw[8048 + tail] ^= 0x80_u8
          frame = encoding.encode_lz4_record_frame(raw, workspace)
          CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
          frame.size.should be <= encoding.encode_lz4_frame(raw).size
        end
      end
    end
  end
end
