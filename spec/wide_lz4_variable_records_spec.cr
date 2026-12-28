require "./spec_helper"

# A small independent LZ4 block reader checks the wire format, including the
# end-of-block constraints. It deliberately uses byte copies for overlap.
private def variable_records_decode(payload : Bytes, expected : Int32) : Bytes
  output = Bytes.new(expected)
  input_pos = 0
  output_pos = 0
  had_match = false

  while input_pos < payload.size
    token = payload[input_pos].to_i
    input_pos += 1
    literals = token >> 4
    if literals == 15
      loop do
        raise "truncated literal length" if input_pos >= payload.size
        extra = payload[input_pos].to_i
        input_pos += 1
        literals += extra
        break if extra != 255
      end
    end
    raise "literal overrun" if literals > payload.size - input_pos || literals > expected - output_pos
    payload[input_pos, literals].copy_to(output[output_pos, literals]) if literals > 0
    input_pos += literals
    output_pos += literals
    if input_pos == payload.size
      raise "short final literals" if had_match && literals < 5
      raise "wrong output length" unless output_pos == expected
      return output
    end

    raise "truncated offset" if payload.size - input_pos < 2
    distance = payload[input_pos].to_i | (payload[input_pos + 1].to_i << 8)
    input_pos += 2
    raise "invalid match distance" if distance == 0 || distance > output_pos
    raise "match too close to block end" if expected - output_pos < 12
    length = (token & 15) + 4
    if (token & 15) == 15
      loop do
        raise "truncated match length" if input_pos >= payload.size
        extra = payload[input_pos].to_i
        input_pos += 1
        length += extra
        break if extra != 255
      end
    end
    raise "match overrun" if length > expected - output_pos - 5
    length.times do
      output[output_pos] = output[output_pos - distance]
      output_pos += 1
    end
    had_match = true
  end
  raise "missing final sequence"
end

private def variable_records_check(raw : Bytes, workspace : CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace) : Nil
  encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
  frame = encoding.encode_lz4_record_frame(raw, workspace)
  frame[CrystalClick::CompressedBlock::CHECKSUM_SIZE].should eq(CrystalClick::CompressedBlock::METHOD_LZ4)
  compressed_size = IO::ByteFormat::LittleEndian.decode(UInt32, frame[CrystalClick::CompressedBlock::CHECKSUM_SIZE + 1, 4]).to_i
  raw_size = IO::ByteFormat::LittleEndian.decode(UInt32, frame[CrystalClick::CompressedBlock::CHECKSUM_SIZE + 5, 4]).to_i
  compressed_size.should eq(frame.size - CrystalClick::CompressedBlock::CHECKSUM_SIZE)
  raw_size.should eq(raw.size)
  stored_hash = {
    IO::ByteFormat::LittleEndian.decode(UInt64, frame[0, 8]),
    IO::ByteFormat::LittleEndian.decode(UInt64, frame[8, 8]),
  }
  CrystalClick::CityHashV1.hash128(frame[CrystalClick::CompressedBlock::CHECKSUM_SIZE, compressed_size]).should eq(stored_hash)
  payload = frame[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE..]
  variable_records_decode(payload, raw.size).should eq(raw)
  CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
  frame.size.should be <= encoding.encode_lz4_frame(raw).size
  nil
end

private def variable_records_noise(size : Int32) : Bytes
  state = 0x4d59_5df4_d0f3_3173_u64
  Bytes.new(size) do
    state = (state &* 6_364_136_223_846_793_005_u64) &+ 1_442_695_040_888_963_407_u64
    (state >> 56).to_u8
  end
end

describe "Wide variable-length LZ4 records" do
  it "finds long repetitions at every distance modulo eight" do
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    noise = variable_records_noise(32 * 1024)
    8.times do |padding|
      stream = IO::Memory.new
      stream.write(Bytes.new(128, 0x58_u8))
      32.times do |index|
        block = noise[index * 1024, 1024]
        stream.write(block)
        stream.write(Bytes.new(padding, 0x58_u8))
        stream.write(block)
        stream.write(Bytes.new(8 - padding, 0xee_u8))
      end
      raw = stream.to_slice
      variable_records_check(raw, workspace)
      frame = CrystalClick::PartWriterInfrastructure::StreamEncoding.encode_lz4_record_frame(raw, workspace)
      frame.size.should be < raw.size * 3 // 5
    end
  end

  it "round trips literal, repeated, and mixed blocks across size boundaries" do
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    {1, 4, 5, 14, 15, 16, 255, 270, 4095, 4096, 4097, 65_535, 65_536, 131_089}.each do |size|
      noise = variable_records_noise(size)
      variable_records_check(noise, workspace)
      variable_records_check(Bytes.new(size, 0x61_u8), workspace)

      # Real String payloads concatenate variable-sized values. Repeated
      # prefixes, arbitrary binary bytes and isolated changes break matches
      # at different positions, including beyond the initial sample.
      mixed = Bytes.new(size) do |i|
        case (i // 113) % 5
        when 0, 1
          "https://example.test/record/".to_slice[i % 28]
        when 2
          noise[i]
        when 3
          (i % 251).to_u8
        else
          0_u8
        end
      end
      variable_records_check(mixed, workspace)
    end
  end

  it "keeps variable records intact after late changes and at the LZ4 distance limit" do
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    records = Array(String).new
    2048.times do |i|
      records << "https://example.test/objects/#{i % 23}/" + "abc" * (i % 19) + "\0" + (i % 251).to_s
    end
    raw = records.join.to_slice
    variable_records_check(raw, workspace)
    packed = CrystalClick::PartWriterInfrastructure::StreamEncoding.encode_lz4_record_frame(raw, workspace)
    packed.size.should be < raw.size // 2

    # Distances on either side of the 16-bit LZ4 offset limit exercise
    # candidates that must be rejected as well as candidates that may be used.
    {65_534, 65_535, 65_536}.each do |distance|
      prefix = variable_records_noise(distance)
      bytes = Bytes.new(distance + 8192)
      prefix.copy_to(bytes[0, distance])
      prefix[0, 8192].copy_to(bytes[distance, 8192])
      # The beginning is identical, while a late byte breaks the match.
      bytes[distance + 7901] ^= 0x80_u8
      variable_records_check(bytes, workspace)
    end
  end

  it "reuses scratch across large and small frames and rejects overlapping input" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    large = Bytes.new(32_768) { |i| (i % 7).to_u8 }
    saved = encoding.encode_lz4_record_frame(large, workspace).dup
    variable_records_check(variable_records_noise(73), workspace)
    CrystalClick::CompressedBlock.decode_all(saved).should eq(large)

    # The first frame still occupies the workspace, so this input aliases
    # the destination for the smaller literal encoding.
    borrowed = encoding.encode_lz4_record_frame(large, workspace)
    expect_raises(ArgumentError, /overlaps/) do
      encoding.encode_lz4_frame(borrowed[0, 64], workspace)
    end
    expect_raises(ArgumentError, /empty/) { encoding.encode_lz4_record_frame(Bytes.empty, workspace) }
  end

  it "uses a bounded literal fallback above the match limit and rejects invalid frames" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    at_limit = Bytes.new(4 * 1024 * 1024, 0x7f_u8)
    at_limit_frame = encoding.encode_lz4_record_frame(at_limit, workspace)
    CrystalClick::CompressedBlock.decode_all(at_limit_frame).should eq(at_limit)

    raw = Bytes.new(4 * 1024 * 1024 + 1, 0x7f_u8)
    frame = encoding.encode_lz4_record_frame(raw, workspace)
    CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
    frame.size.should eq(encoding.encode_lz4_frame(raw).size)

    expect_raises(CrystalClick::CorruptPartError, /decompressed frame size/) do
      CrystalClick::CompressedBlock.decode_frame(frame, 0_i64, max_decompressed_size: 1024_i64)
    end
    expect_raises(CrystalClick::CorruptPartError, /truncated/) do
      CrystalClick::CompressedBlock.decode_frame(frame[0, frame.size - 1], 0_i64)
    end
    bad = frame.dup
    bad[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE] ^= 0x10_u8
    checksum = {
      IO::ByteFormat::LittleEndian.decode(UInt64, bad[0, 8]),
      IO::ByteFormat::LittleEndian.decode(UInt64, bad[8, 8]),
    }
    CrystalClick::CityHashV1.hash128(bad[CrystalClick::CompressedBlock::CHECKSUM_SIZE..]).should_not eq(checksum)
  end

  it "round trips variable strings and empty granules across Wide marks" do
    parent = File.tempname("crystal-click-variable-records")
    Dir.mkdir(parent)
    path = File.join(parent, "part")
    keys = Slice(UInt64).new(25) { |i| i.to_u64 }
    values = Slice(String).new(keys.size) do |i|
      case i
      when 0..4
        ""
      when 5
        String.new(Bytes[0_u8, 0xff_u8, 0x80_u8, 0x41_u8])
      when 6
        "a" * 16_385
      when 7
        "é🙂\0tail"
      else
        i % 3 == 0 ? "" : "record-#{i % 4}-" + "x" * (i * 37)
      end
    end
    begin
      CrystalClick::WidePartWriter.write_uint64_string_pair(path, "pk", keys, "v", values, rows_per_mark: 5)
      reader = CrystalClick::WidePart.open_typed(path, "v")
      reader.mark_count.should eq(5)
      {4, 0, 2, 1, 3}.each do |mark|
        reader.read_string_mark_range("v", mark, 1).should eq(values[mark * 5, 5].to_a)
      end
      reader.read_string_mark_range("v", 1, 3).should eq(values[5, 15].to_a)
    ensure
      FileUtils.rm_rf(parent)
    end
  end
end
