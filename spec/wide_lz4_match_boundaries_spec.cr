require "./spec_helper"

{% if flag?(:linux) || flag?(:darwin) %}
  require "c/sys/mman"

  private lib WideMatchBoundaryGuard
    fun getpagesize : Int32
  end

  private def with_wide_match_boundary_guard(&)
    page = WideMatchBoundaryGuard.getpagesize
    ptr = LibC.mmap(nil, 3 * page, LibC::PROT_READ | LibC::PROT_WRITE,
      LibC::MAP_PRIVATE | LibC::MAP_ANON, -1, 0_i64)
    raise "guard mmap failed" if ptr == LibC::MAP_FAILED
    begin
      boundary = ptr.as(UInt8*) + 2 * page
      LibC.mprotect(boundary.as(Void*), page, LibC::PROT_NONE).should eq(0)
      yield boundary
    ensure
      LibC.munmap(ptr, 3 * page).should eq(0)
    end
  end

  private def wide_match_boundary_pattern(raw : Bytes, position : Int32, length : Int32) : Nil
    pattern = Bytes[
      0x31_u8, 0x72_u8, 0x19_u8, 0xa4_u8, 0x55_u8, 0xc0_u8, 0x2b_u8, 0x8e_u8,
      0x46_u8, 0xf3_u8, 0x0d_u8, 0x9a_u8, 0x67_u8, 0x21_u8, 0xb8_u8, 0x5c_u8,
    ]
    index = 0
    while index < length + 16
      raw[position - 16 + index] = pattern[index & 15]
      index += 1
    end
    raw[position + length] = pattern[length & 15] ^ 0xff_u8
    raw[position - 17] = raw[position - 1] ^ 0xff_u8
  end

  private def wide_match_boundary_input(raw : Bytes, length : Int32, overlap : Bool) : Int32
    state = 0x243f_6a88_85a3_08d3_u64
    raw.size.times do |index|
      state = state &* 6_364_136_223_846_793_005_u64 &+ 1_442_695_040_888_963_407_u64
      raw[index] = (state >> 56).to_u8
    end

    target = overlap ? 2048 : 1024
    if overlap
      byte = 0x6d_u8
      (target - 1).upto(target + length - 1) { |index| raw[index] = byte }
      raw[target + length] = byte ^ 0xff_u8
      raw[target - 2] = byte ^ 0x55_u8
    else
      wide_match_boundary_pattern(raw, target, length)
    end

    # This independent periodic source reaches the legal match limit exactly;
    # the following five bytes must remain the final literal run.
    tail_position = raw.size - 5 - 75
    tail_pattern = Bytes[
      0xe1_u8, 0x13_u8, 0x9d_u8, 0x42_u8, 0x76_u8, 0xa8_u8, 0x25_u8, 0x5b_u8,
      0xc4_u8, 0x38_u8, 0xf0_u8, 0x67_u8, 0x0a_u8, 0xb2_u8, 0x8f_u8, 0x51_u8,
    ]
    (tail_position - 16).upto(raw.size - 6) do |index|
      raw[index] = tail_pattern[(index - (tail_position - 16)) & 15]
    end
    target
  end

  private def wide_match_boundary_sequences(payload : Bytes) : Tuple(
    Array(NamedTuple(start: Int32, distance: Int32, length: Int32)), Int32,
  )
    cursor = 0
    decoded = 0
    final_literals = 0
    matches = [] of NamedTuple(start: Int32, distance: Int32, length: Int32)
    loop do
      raise "truncated LZ4 token" if cursor >= payload.size
      token = payload[cursor].to_i
      cursor += 1

      literals = token >> 4
      if literals == 15
        loop do
          raise "truncated LZ4 literal extension" if cursor >= payload.size
          extension = payload[cursor].to_i
          cursor += 1
          literals += extension
          break if extension < 255
        end
      end
      raise "truncated LZ4 literals" if cursor + literals > payload.size
      cursor += literals
      decoded += literals
      final_literals = literals
      break if cursor == payload.size

      raise "truncated LZ4 distance" if cursor + 2 > payload.size
      distance = payload[cursor].to_i | (payload[cursor + 1].to_i << 8)
      cursor += 2
      match_code = token & 15
      match_length = match_code + 4
      if match_code == 15
        loop do
          raise "truncated LZ4 match extension" if cursor >= payload.size
          extension = payload[cursor].to_i
          cursor += 1
          match_length += extension
          break if extension < 255
        end
      end
      matches << {start: decoded, distance: distance, length: match_length}
      decoded += match_length
    end
    {matches, final_literals}
  end

  describe CrystalClick::PartWriterInfrastructure::StreamEncoding do
    it "rejects an empty bucket even for a zero tag and then accepts distance one" do
      encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
      workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
      # A 32-bit subtraction at position zero turns the empty -1 into
      # apparent distance one. No reference at -1 or 0x3fffff is legal.
      raw = Bytes.new(4096, 0_u8)
      frame = encoding.encode_lz4_record_frame(raw, workspace)
      matches, final_literals = wide_match_boundary_sequences(frame[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE..])
      matches.should eq([{start: 1, distance: 1, length: raw.size - 6}])
      final_literals.should eq(5)
      CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
    end

    it "extends boundary matches exactly without reading past an inaccessible source page" do
      encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
      workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
      lengths = [5, 6, 7, 8, 9, 10, 11, 12, 13, 20, 21, 36, 37, 68, 69, 255, 256, 257]

      with_wide_match_boundary_guard do |input_end|
        (lengths + [37]).each_with_index do |length, case_index|
          size = 4096 + (case_index & 15)
          raw = Slice.new(input_end - size, size)
          overlap = case_index == lengths.size
          position = wide_match_boundary_input(raw, length, overlap)
          expected = raw.dup

          frame = encoding.encode_lz4_record_frame(raw, workspace)
          raw.should eq(expected)
          CrystalClick::CompressedBlock.decode_all(frame).should eq(expected)
          frame[CrystalClick::CompressedBlock::CHECKSUM_SIZE].should eq(CrystalClick::CompressedBlock::METHOD_LZ4)

          payload = frame[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE..]
          matches, final_literals = wide_match_boundary_sequences(payload)
          matches.any? { |match|
            match[:start] == position && match[:length] == length && match[:distance] == (overlap ? 1 : 16)
          }.should be_true
          (matches.last[:start] + matches.last[:length]).should eq(expected.size - 5)
          final_literals.should eq(5)
        end
      end
    end
  end
{% end %}
