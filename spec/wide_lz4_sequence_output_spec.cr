require "./spec_helper"

private def wide_sequence_noise(size : Int32, seed : UInt64) : Bytes
  state = seed
  Bytes.new(size) do
    state = state &* 6_364_136_223_846_793_005_u64 &+ 1_442_695_040_888_963_407_u64
    (state >> 56).to_u8
  end
end

private def wide_sequence_extensions(length : Int32) : Bytes
  bytes = Bytes.empty
  remaining = length
  while remaining >= 255
    bytes += Bytes[255_u8]
    remaining -= 255
  end
  bytes + Bytes[remaining.to_u8]
end

private def wide_sequence_matches(payload : Bytes) : Tuple(
  Array(NamedTuple(start: Int32, token_offset: Int32, literals: Int32, distance: Int32, length: Int32)), Int32,
)
  cursor = 0
  decoded = 0
  final_literals = 0
  matches = [] of NamedTuple(start: Int32, token_offset: Int32, literals: Int32, distance: Int32, length: Int32)
  loop do
    raise "truncated LZ4 token" if cursor >= payload.size
    token_offset = cursor
    token = payload[cursor].to_i
    cursor += 1
    literals = token >> 4
    if literals == 15
      loop do
        raise "truncated literal extension" if cursor >= payload.size
        extension = payload[cursor].to_i
        cursor += 1
        literals += extension
        break if extension < 255
      end
    end
    raise "truncated literals" if cursor + literals > payload.size
    cursor += literals
    decoded += literals
    final_literals = literals
    break if cursor == payload.size

    raise "truncated distance" if cursor + 2 > payload.size
    distance = payload[cursor].to_i | (payload[cursor + 1].to_i << 8)
    cursor += 2
    length = (token & 15) + 4
    if token & 15 == 15
      loop do
        raise "truncated match extension" if cursor >= payload.size
        extension = payload[cursor].to_i
        cursor += 1
        length += extension
        break if extension < 255
      end
    end
    matches << {start: decoded, token_offset: token_offset, literals: literals, distance: distance, length: length}
    decoded += length
  end
  {matches, final_literals}
end

private def wide_expected_match_sequence(raw : Bytes, start : Int32, literals : Int32, distance : Int32, length : Int32) : Bytes
  code = length - 4
  bytes = Bytes[((({literals, 15}.min << 4) | {code, 15}.min)).to_u8]
  bytes += wide_sequence_extensions(literals - 15) if literals >= 15
  bytes += raw[start - literals, literals]
  bytes += Bytes[(distance & 0xff).to_u8, (distance >> 8).to_u8]
  bytes += wide_sequence_extensions(code - 15) if code >= 15
  bytes
end

private def wide_assert_match_sequence(frame : Bytes, raw : Bytes, start : Int32, literals : Int32, distance : Int32, length : Int32) : Nil
  payload = frame[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE..]
  matches = wide_sequence_matches(payload)[0]
  match = matches.find { |item| item[:start] == start && item[:literals] == literals && item[:distance] == distance && item[:length] == length }
  raise "expected sequence start=#{start} literals=#{literals} distance=#{distance} length=#{length}, got #{matches}" unless match
  expected = wide_expected_match_sequence(raw, start, literals, distance, length)
  payload[match[:token_offset], expected.size].should eq(expected)
end

private def wide_sequence_force_sample(raw : Bytes) : Nil
  raw[512, 256].copy_to(raw[2048, 256])
end

describe "Wide LZ4 exact sequence output" do
  it "keeps literal and match extension bytes exact for unaligned overlapping matches" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new

    {1, 7, 8, 14, 15}.each_with_index do |literals, literal_case|
      {18, 19, 273, 274}.each_with_index do |length, match_case|
        raw = wide_sequence_noise(4096, 0x91d3_6b27_04ac_5e18_u64 &+ (literal_case * 17 + match_case).to_u64)
        prefix = raw[0, literals].dup
        length.times { |i| raw[literals + i] = prefix[i % literals] }
        raw[literals + length] = prefix[length % literals] ^ 0xff_u8
        wide_sequence_force_sample(raw)

        offset = 5 + ((literal_case + match_case) & 3)
        backing = Bytes.new(raw.size + offset + 3, 0xe7_u8)
        raw.copy_to(backing[offset, raw.size])
        input = backing[offset, raw.size]
        original = input.dup

        frame = encoding.encode_lz4_record_frame(input, workspace)
        wide_assert_match_sequence(frame, input, literals, literals, literals, length)
        input.should eq(original)
        CrystalClick::CompressedBlock.decode_all(frame).should eq(original)
      end
    end
  end

  it "emits an exact zero-literal sequence immediately after a preceding match" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new

    {18, 19, 273, 274}.each_with_index do |length, match_case|
      raw = wide_sequence_noise(4096, 0x5b17_a3c9_d42e_806f_u64 &+ match_case.to_u64)
      raw[8] = raw[256] ^ 0xff_u8
      raw[0, 8].dup.copy_to(raw[512, 8])
      length.times { |i| raw[520 + i] = raw[256 + i] }
      raw[520 + length] = raw[256 + length] ^ 0xff_u8
      wide_sequence_force_sample(raw)

      offset = 5 + match_case
      backing = Bytes.new(raw.size + offset + 3, 0xc3_u8)
      raw.copy_to(backing[offset, raw.size])
      input = backing[offset, raw.size]
      original = input.dup

      frame = encoding.encode_lz4_record_frame(input, workspace)
      wide_assert_match_sequence(frame, input, 520, 0, 264, length)
      input.should eq(original)
      CrystalClick::CompressedBlock.decode_all(frame).should eq(original)
    end
  end
end

{% if flag?(:linux) || flag?(:darwin) %}
  require "c/sys/mman"

  private lib WideSequenceGuard
    fun getpagesize : Int32
  end

  private def with_wide_sequence_guard(&)
    page = WideSequenceGuard.getpagesize
    ptr = LibC.mmap(nil, 3 * page, LibC::PROT_READ | LibC::PROT_WRITE,
      LibC::MAP_PRIVATE | LibC::MAP_ANON, -1, 0_i64)
    raise "guard mmap failed" if ptr == LibC::MAP_FAILED
    begin
      boundary = ptr.as(UInt8*) + 2 * page
      LibC.mprotect(boundary.as(Void*), page, LibC::PROT_NONE).should eq(0)
      yield boundary, page
    ensure
      LibC.munmap(ptr, 3 * page).should eq(0)
    end
  end

  describe "Wide LZ4 guarded start of history" do
    it "stops before the first source byte when pending literals remain" do
      encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
      with_wide_sequence_guard do |input_end, page|
        input_start = input_end - page
        LibC.mprotect((input_start - page).as(Void*), page, LibC::PROT_NONE).should eq(0)
        raw = Slice.new(input_start, 4096)
        wide_sequence_noise(raw.size, 0x4fc2_d632_a938_35b7_u64).copy_to(raw)
        raw[0, 20].fill(0x78_u8)
        raw[20] = 0x79_u8
        wide_sequence_force_sample(raw)
        original = raw.dup

        # At position one the match starts at history offset zero.
        # The anchor is still zero, so only the reference guard stops it.
        frame = encoding.encode_lz4_record_frame(raw, CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new)
        wide_assert_match_sequence(frame, raw, 1, 1, 1, 19)
        raw.should eq(original)
        CrystalClick::CompressedBlock.decode_all(frame).should eq(original)
      end
    end
  end

  describe "Wide LZ4 guarded near-tail sequences" do
    it "handles all extension edges at the final match boundary for unaligned input" do
      encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
      workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new

      with_wide_sequence_guard do |input_end, page|
        {18, 19, 273, 274}.each_with_index do |length, match_case|
          alignment = 5 + match_case
          size = 4096 + ((8 - alignment) & 7)
          raise "input does not fit before guard page" if size >= 2 * page
          raw = Slice.new(input_end - size, size)
          wide_sequence_noise(size, 0xa48e_216b_90d7_53fc_u64 &+ match_case.to_u64).copy_to(raw)
          wide_sequence_force_sample(raw)

          target = size - 5 - length
          pattern = raw[target - 16, 16].dup
          length.times { |i| raw[target + i] = pattern[i & 15] }
          raw[target + length] = pattern[length & 15] ^ 0xff_u8
          original = raw.dup

          frame = encoding.encode_lz4_record_frame(raw, workspace)
          matches, final_literals = wide_sequence_matches(frame[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE..])
          # The forced sample repeats exactly 256 bytes at offset 2048.
          # Pin its end independently of the encoder's literal count.
          wide_assert_match_sequence(frame, raw, target, target - (2048 + 256), 16, length)
          final_literals.should eq(5)
          (matches.last[:start] + matches.last[:length]).should eq(size - 5)
          raw.should eq(original)
          CrystalClick::CompressedBlock.decode_all(frame).should eq(original)
        end
      end
    end
  end
{% end %}
