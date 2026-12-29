require "./spec_helper"

# Decode the LZ4 wire format independently, checking the block end rules and
# overlap one byte at a time. This also covers encoders that choose different
# valid sequence boundaries.
private def density_wire_decode(payload : Bytes, size : Int32) : Bytes
  decoded = Bytes.new(size)
  ip = 0
  op = 0
  matched = false
  while ip < payload.size
    token = payload[ip].to_i
    ip += 1
    literals = token >> 4
    if literals == 15
      loop do
        raise "truncated literal extension" if ip >= payload.size
        n = payload[ip].to_i
        ip += 1
        literals += n
        break if n < 255
      end
    end
    raise "literal overrun" if literals > payload.size - ip || literals > size - op
    payload[ip, literals].copy_to(decoded[op, literals]) if literals > 0
    ip += literals
    op += literals
    if ip == payload.size
      raise "short final literals" if matched && literals < 5
      raise "wrong output size" unless op == size
      return decoded
    end
    raise "truncated offset" if payload.size - ip < 2
    distance = payload[ip].to_i | (payload[ip + 1].to_i << 8)
    ip += 2
    raise "invalid offset" if distance == 0 || distance > op
    raise "last match too close to end" if size - op < 12
    length = (token & 15) + 4
    if (token & 15) == 15
      loop do
        raise "truncated match extension" if ip >= payload.size
        n = payload[ip].to_i
        ip += 1
        length += n
        break if n < 255
      end
    end
    raise "match overrun" if length > size - op - 5
    length.times do
      decoded[op] = decoded[op - distance]
      op += 1
    end
    matched = true
  end
  raise "missing final sequence"
end

private def density_noise(size : Int32, seed : UInt64 = 0xd5e4_1c9b_87a6_320f_u64) : Bytes
  state = seed
  Bytes.new(size) do
    state = (state &* 6_364_136_223_846_793_005_u64) &+ 1_442_695_040_888_963_407_u64
    (state >> 56).to_u8
  end
end

private def density_check(raw : Bytes, workspace : CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace) : Int32
  encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
  frame = encoding.encode_lz4_record_frame(raw, workspace)
  frame[CrystalClick::CompressedBlock::CHECKSUM_SIZE].should eq(CrystalClick::CompressedBlock::METHOD_LZ4)
  compressed = IO::ByteFormat::LittleEndian.decode(UInt32, frame[17, 4]).to_i
  uncompressed = IO::ByteFormat::LittleEndian.decode(UInt32, frame[21, 4]).to_i
  compressed.should eq(frame.size - CrystalClick::CompressedBlock::CHECKSUM_SIZE)
  uncompressed.should eq(raw.size)
  checksum = {
    IO::ByteFormat::LittleEndian.decode(UInt64, frame[0, 8]),
    IO::ByteFormat::LittleEndian.decode(UInt64, frame[8, 8]),
  }
  CrystalClick::CityHashV1.hash128(frame[16..]).should eq(checksum)
  density_wire_decode(frame[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE..], raw.size).should eq(raw)
  CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
  frame.size.should be <= encoding.encode_lz4_frame(raw).size
  frame.size
end

# A dictionary of short binary words interleaved with fresh bytes. The random
# suffix destroys almost all eight-byte repetitions while preserving frequent
# four-to-seven-byte matches. It models short variable values with unique tails.
private def density_short_records(word_size : Int32) : Bytes
  words = density_noise(128 * word_size, 0x3141_5926_5358_9793_u64)
  tail = density_noise(8192 * (8 - word_size), 0x5a17_b914_3e28_6c09_u64)
  selectors = density_noise(8192, 0x27c1_739d_42b8_5e06_u64)
  raw = Bytes.new(8192 * 8)
  8192.times do |i|
    word = (selectors[i].to_i & 127) * word_size
    words[word, word_size].copy_to(raw[i * 8, word_size])
    tail[i * (8 - word_size), 8 - word_size].copy_to(raw[i * 8 + word_size, 8 - word_size])
  end
  raw
end

describe "Wide LZ4 density and wire boundaries" do
  it "checks the independent wire oracle against known overlap and malformed blocks" do
    # One literal, a distance-one match of length 12, and five final literals.
    valid = Bytes[0x18_u8, 0x61_u8, 0x01_u8, 0x00_u8, 0x50_u8, 0x31_u8, 0x32_u8, 0x33_u8, 0x34_u8, 0x35_u8]
    density_wire_decode(valid, 18).should eq(("a" * 13 + "12345").to_slice)

    invalid = valid.dup
    invalid[2] = 0_u8
    expect_raises(Exception, /invalid offset/) { density_wire_decode(invalid, 18) }
    invalid[2] = 2_u8
    expect_raises(Exception, /invalid offset/) { density_wire_decode(invalid, 18) }
    expect_raises(Exception, /literal overrun/) { density_wire_decode(valid[0, valid.size - 1], 18) }
    expect_raises(Exception, /last match too close/) { density_wire_decode(valid, 10) }
  end

  it "proves the bytes even when two different words share the bucket and tag" do
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    # These two five-byte words share all 24 retained hash bits (0x5effb5).
    # The first ten bytes must remain literals despite the collision.
    prefix = Bytes[0xdf, 0xb6, 0x0c, 0xd1, 0xe0, 0xaa, 0xce, 0x98, 0x4c, 0xa8]
    {4096, 4 * 1024 * 1024}.each do |size|
      raw = Bytes.new(size + 1, 0x42_u8)[1..]
      prefix.copy_to(raw)
      # Force probes near the largest position in the table as well.
      prefix.copy_to(raw[-96, 10])
      prefix.copy_to(raw[-48, 10])
      density_check(raw, workspace).should be < size
    end
  end

  it "compresses short repeated words with independently varying tails" do
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    {5, 6, 7}.each do |length|
      raw = density_short_records(length)
      size = density_check(raw, workspace)
      size.should be < raw.size * 9 // 10
    end
  end

  it "round trips short matches, odd slices and overlapping repetitions" do
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    {4, 5, 6, 7}.each do |length|
      8.times do |offset|
        raw = density_short_records(length)[offset, 8192]
        # Add an overlapping run with a mismatch at a varying byte lane.
        2048.times { |i| raw[3000 + i] = (i % 3).to_u8 }
        raw[5000 + offset] ^= 0x80_u8
        density_check(raw, workspace)
      end
    end
  end

  it "respects offset limits, final literals and length extensions" do
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    {65_534, 65_535, 65_536}.each do |distance|
      raw = density_noise(distance + 900)
      raw[0, 900].copy_to(raw[distance, 900])
      raw[distance + 883] ^= 0x80_u8
      density_check(raw, workspace)
    end
    {4, 5, 7, 8, 11, 12, 13, 14, 15, 18, 19, 20, 269, 270, 271, 524, 525}.each do |tail|
      raw = Bytes.new(8192 + tail, 0x61_u8)
      density_noise(tail)[0, tail].copy_to(raw[8192, tail])
      density_check(raw, workspace)
    end
  end

  it "rejects empty and overlapping workspace input after reuse" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    density_check(density_short_records(6), workspace)
    borrowed = encoding.encode_lz4_record_frame(density_noise(8192), workspace)
    expect_raises(ArgumentError, /overlaps/) do
      encoding.encode_lz4_record_frame(borrowed[0, 4096], workspace)
    end
    expect_raises(ArgumentError, /empty/) { encoding.encode_lz4_record_frame(Bytes.empty, workspace) }
  end
end

describe "Wide LZ4 UInt64 and String length streams" do
  it "packs irregular keys across carries while preserving literal fixed strides" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    raw = Bytes.new(65_537)[1, 65_536]
    8192.times { |i| IO::ByteFormat::LittleEndian.encode(i.to_u64 * 4, raw[i * 8, 8]) }
    encoding.encode_lz4_key_frame(raw, workspace).should eq(encoding.encode_lz4_frame(raw))
    # Equal neighbours, all four possible changed widths, a jump with no
    # shared bytes, and a final carry immediately before the literal tail.
    {0_u64, 0xff_u64, 0xffff_u64, 0xff_ffff_u64, 0xffff_ffff_u64,
     0xffff_ffff_ffff_0000_u64, 0xffff_ffff_ffff_0000_u64}.each_with_index do |v, i|
      IO::ByteFormat::LittleEndian.encode(v, raw[8 * (8184 + i), 8])
    end
    IO::ByteFormat::LittleEndian.encode(UInt64::MAX, raw[8191 * 8, 8])
    frame = encoding.encode_lz4_key_frame(raw, workspace)
    frame.size.should be < raw.size * 3 // 5
    density_wire_decode(frame[25..], raw.size).should eq(raw)
    CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
  end

  it "checks collisions, distance limits, tails and literal fallbacks after workspace reuse" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    {4088, 4096, 4104, 65_528, 65_536, 65_544, 131_072}.each do |size|
      raw = density_noise(size + 3)[3, size]
      2.times do |pass|
        if pass == 1
          (size // 8).times do |i|
            v = i % 5 == 0 ? i.to_u64 : (i % 17).to_u64
            IO::ByteFormat::LittleEndian.encode(v, raw[i * 8, 8])
          end
          if size >= 131_072
            raw[0, 65_536].copy_to(raw[65_536, 65_536])
            raw[-29] ^= 0x80_u8
          end
        end
        {true, false}.each do |keys|
          frame = keys ? encoding.encode_lz4_key_frame(raw, workspace) : encoding.encode_lz4_size_frame(raw, workspace)
          frame.size.should be <= encoding.encode_lz4_frame(raw).size
          density_wire_decode(frame[25..], size).should eq(raw)
          CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
        end
      end
    end
    borrowed = encoding.encode_lz4_key_frame(density_noise(8192), workspace)
    expect_raises(ArgumentError, /overlaps/) { encoding.encode_lz4_size_frame(borrowed[0, 4096], workspace) }
    expect_raises(ArgumentError, /overlaps/) { encoding.encode_lz4_key_frame(borrowed[0, 4096], workspace) }
    expect_raises(ArgumentError, /unaligned/) { encoding.encode_lz4_key_frame(Bytes.new(4097), workspace) }
    expect_raises(ArgumentError, /unaligned/) { encoding.encode_lz4_size_frame(Bytes.new(4097), workspace) }
  end
end

describe CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace do
  it "rejects borrowed hash table bytes before clearing or probing the table" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    table = workspace.reset_positions
    raw = table.to_unsafe.to_slice(table.size).to_unsafe_bytes[8, 8192]
    raw.fill(0x5a_u8)
    original = raw.dup
    expect_raises(ArgumentError, /overlaps/) { encoding.encode_lz4_size_frame(raw, workspace) }
    raw.should eq(original)
    expect_raises(ArgumentError, /overlaps/) { encoding.encode_lz4_record_frame(raw, workspace) }
    raw.should eq(original)
  end
end

# Reach the exact prefix widths without relying on a particular hash probe.
class CrystalClick::PartWriterInfrastructure::StreamEncoding
  def self.density_extension(raw : Bytes, distance : Int32, prefix : Int32) : Int32
    extend_match(raw, 0, distance, raw.size - 5, prefix)
  end
end

describe "Wide LZ4 match extension" do
  it "stops at the first mismatch or the final literals across short and bulk boundaries" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    {1, 3, 8, 65_535}.each do |distance|
      {5, 8}.each do |prefix|
        {0, 24, 32, 288, 544}.each do |span|
          8.times do |lane|
            match = prefix + span + lane
            raw = Bytes.new(lane + distance + match + 264 + 5, 0x61_u8)[lane..]
            raw[distance + match] = 0x62_u8
            encoding.density_extension(raw, distance, prefix).should eq(match)
            raw[distance + match] = 0x61_u8
            encoding.density_extension(raw[0, distance + match + 5], distance, prefix).should eq(match)
          end
        end
      end
    end
  end
end

describe "Adaptive String LZ4 wire format" do
  it "recovers short words after sparse literals across shifts and workspace reuse" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    {5, 6, 7}.each do |length|
      words = density_short_records(length)
      8.times do |shift|
        # Force a sampled match, then cross a long high-entropy gap.
        prefix = 80 * 1024 + shift
        raw = density_noise(shift + prefix + words.size)[shift..]
        raw[0, 512].fill(0xff_u8)
        words.copy_to(raw[prefix..])
        original = raw.dup
        size = density_check(raw, workspace)
        size.should be < raw.size - words.size // 10
        frame = encoding.encode_lz4_record_frame(raw, workspace).dup
        encoding.encode_lz4_record_frame(raw, CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new).should eq(frame)
        raw.should eq(original)
      end
    end
  end
end
