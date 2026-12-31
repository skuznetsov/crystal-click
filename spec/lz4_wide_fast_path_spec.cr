require "./spec_helper"

private module LZ4WideFastPathFixture
  PREFIX_LITERAL_COUNT = 64
  PREFIX_OUTPUT_SIZE   = 68
  FINAL_LITERAL_COUNT  = 28
  GUARD_SIZE           = 16

  def self.seeded_prefix(salt : Int32) : {Bytes, Bytes}
    seed = Bytes.new(PREFIX_LITERAL_COUNT) do |i|
      ((i * 73 + i * i * 3 + salt * 19 + (i // 7) * 31) & 0xff).to_u8
    end
    encoded = Bytes[0xf0, 49] + seed + Bytes[64, 0]
    history = Bytes.new(PREFIX_OUTPUT_SIZE)
    history[0, PREFIX_LITERAL_COUNT].copy_from(seed)
    history[PREFIX_LITERAL_COUNT, 4].copy_from(seed[0, 4])
    {encoded, history}
  end

  # Build a legal LZ4 block with a long literal seed and a four-byte match,
  # the short pair under test, and a final literal run. The 28 final literals
  # leave the last match at least 12 output bytes before block end and meet
  # the format's five-literal end rule. The pair sits exactly at the
  # disjoint path's 32-byte output margin for its smallest (0, 4) case.
  def self.short_pair(literal_count : Int32, match_length : Int32, distance : Int32, salt : Int32) : {Bytes, Bytes}
    prefix, history = seeded_prefix(salt)
    literals = Bytes.new(literal_count) do |i|
      ((0x31 + i * 47 + salt * 11) & 0xff).to_u8
    end
    tail = Bytes.new(FINAL_LITERAL_COUNT) do |i|
      ((0x91 + i * 29 + salt * 23) & 0xff).to_u8
    end

    encoded = prefix
    encoded += Bytes[((literal_count << 4) | (match_length - 4)).to_u8] + literals
    encoded += Bytes[(distance & 0xff).to_u8, (distance >> 8).to_u8]
    encoded += Bytes[0xf0, (FINAL_LITERAL_COUNT - 15).to_u8] + tail

    expected = Bytes.new(PREFIX_OUTPUT_SIZE + literal_count + match_length + FINAL_LITERAL_COUNT)
    expected[0, history.size].copy_from(history)
    expected[history.size, literal_count].copy_from(literals) unless literals.empty?
    match_start = history.size + literal_count
    match_length.times do |i|
      expected[match_start + i] = expected[match_start + i - distance]
    end
    expected[match_start + match_length, FINAL_LITERAL_COUNT].copy_from(tail)
    {encoded, expected}
  end

  def self.two_zero_literal_matches(first_distance : Int32, second_distance : Int32, salt : Int32) : {Bytes, Bytes}
    prefix, history = seeded_prefix(salt)
    tail = Bytes.new(FINAL_LITERAL_COUNT) do |i|
      ((0x91 + i * 29 + salt * 23) & 0xff).to_u8
    end
    encoded = prefix + Bytes[
      0x04, (first_distance & 0xff).to_u8, (first_distance >> 8).to_u8,
      0x04, (second_distance & 0xff).to_u8, (second_distance >> 8).to_u8,
      0xf0, (FINAL_LITERAL_COUNT - 15).to_u8,
    ] + tail

    expected = Bytes.new(history.size + 16 + FINAL_LITERAL_COUNT)
    expected[0, history.size].copy_from(history)
    first_start = history.size
    8.times { |i| expected[first_start + i] = expected[first_start + i - first_distance] }
    second_start = first_start + 8
    8.times { |i| expected[second_start + i] = expected[second_start + i - second_distance] }
    expected[second_start + 8, FINAL_LITERAL_COUNT].copy_from(tail)
    {encoded, expected}
  end

  def self.guarded_output(logical_size : Int32, padding : Int32, value : UInt8) : Bytes
    Bytes.new(GUARD_SIZE + logical_size + padding + GUARD_SIZE, value)
  end

  def self.check_outer_guards(storage : Bytes, view_size : Int32, value : UInt8)
    guard = Bytes.new(GUARD_SIZE, value)
    storage[0, GUARD_SIZE].should eq(guard)
    storage[GUARD_SIZE + view_size, GUARD_SIZE].should eq(guard)
  end
end

describe CrystalClick::LZ4 do
  it "matches exact and checked oracles for wide-distance short pairs at block margins" do
    # 15 straddles the selected 16-byte copy threshold. The remaining
    # distances cross 16-byte and 32-byte boundaries and reach the end of the
    # initialized history, while every literal and match length is exercised.
    {15, 16, 17, 31, 32, 63, 64, 68}.each do |distance|
      (0..14).each do |literal_count|
        (4..18).each do |match_length|
          salt = literal_count * 101 + match_length * 17 + distance
          encoded, oracle = LZ4WideFastPathFixture.short_pair(literal_count, match_length, distance, salt)
          expected_size = oracle.size
          original_input = encoded.dup

          exact_storage = LZ4WideFastPathFixture.guarded_output(expected_size, 0, 0xa7_u8)
          exact_destination = exact_storage[LZ4WideFastPathFixture::GUARD_SIZE, expected_size]
          exact = CrystalClick::LZ4.decode_into(encoded, exact_destination, expected_size)
          exact.should eq(oracle)
          LZ4WideFastPathFixture.check_outer_guards(exact_storage, expected_size, 0xa7_u8)

          generic_storage = LZ4WideFastPathFixture.guarded_output(expected_size, CrystalClick::LZ4::PADDING_SIZE, 0xb8_u8)
          generic_view_size = expected_size + CrystalClick::LZ4::PADDING_SIZE
          generic_destination = generic_storage[LZ4WideFastPathFixture::GUARD_SIZE, generic_view_size]
          generic = CrystalClick::LZ4.decode_into_padded(encoded, generic_destination, expected_size)
          generic.should eq(oracle)
          LZ4WideFastPathFixture.check_outer_guards(generic_storage, generic_view_size, 0xb8_u8)

          fast_storage = LZ4WideFastPathFixture.guarded_output(expected_size, CrystalClick::LZ4::PADDING_SIZE, 0xc9_u8)
          fast_destination = fast_storage[LZ4WideFastPathFixture::GUARD_SIZE, generic_view_size]
          fast = CrystalClick::LZ4.decode_into_disjoint_padded(encoded, fast_destination, expected_size)
          fast.should eq(exact)
          LZ4WideFastPathFixture.check_outer_guards(fast_storage, generic_view_size, 0xc9_u8)
          encoded.should eq(original_input)
        end
      end
    end
  end

  it "counts only logical history after a speculative short match in both loops" do
    prefix, history = LZ4WideFastPathFixture.seeded_prefix(59)
    # Leave exactly 18 input and 32 output bytes at the first match
    # (then fall back) or the second match (then stay in the fast loop).
    {false, true}.each do |fast_second|
      literals = Bytes.new(fast_second ? 9 : 0) { |i| (0x80 + i).to_u8 }
      tail = Bytes.new(fast_second ? 5 : 11) { |i| (0xc0 + i).to_u8 }
      token = fast_second ? 0x9e_u8 : 0x0d_u8
      size = history.size + (fast_second ? 36 : 32)
      limit = history.size + 4 + literals.size
      capacity = size + CrystalClick::LZ4::PADDING_SIZE
      {16, 17, 18, 68}.each do |distance|
        {1, 3, 4, 16, 17, 18, limit, limit + 1}.each do |second|
          encoded = prefix + Bytes[0x00, distance.to_u8, 0, token] + literals
          encoded += Bytes[second.to_u8, 0, (tail.size << 4).to_u8] + tail
          storage = LZ4WideFastPathFixture.guarded_output(size, CrystalClick::LZ4::PADDING_SIZE, 0x95_u8)
          target = storage[LZ4WideFastPathFixture::GUARD_SIZE, capacity]
          if second > limit
            expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
              CrystalClick::LZ4.decode_into_disjoint_padded(encoded, target, size)
            end
          else
            exact = CrystalClick::LZ4.decode(encoded, size)
            CrystalClick::LZ4.decode_into_disjoint_padded(encoded, target, size).should eq(exact)
          end
          LZ4WideFastPathFixture.check_outer_guards(storage, capacity, 0x95_u8)
        end
      end
    end
  end

  it "rejects invalid wide distances and a truncated final literal run inside outer guards" do
    encoded, expected = LZ4WideFastPathFixture.short_pair(14, 18, 82, 0x35)
    distance_offset = LZ4WideFastPathFixture::PREFIX_OUTPUT_SIZE + 1 + 14
    {0, 83, 256}.each do |distance|
      malformed = encoded.dup
      malformed[distance_offset] = (distance & 0xff).to_u8
      malformed[distance_offset + 1] = (distance >> 8).to_u8
      storage = LZ4WideFastPathFixture.guarded_output(expected.size, CrystalClick::LZ4::PADDING_SIZE, 0xd1_u8)
      view_size = expected.size + CrystalClick::LZ4::PADDING_SIZE
      destination = storage[LZ4WideFastPathFixture::GUARD_SIZE, view_size]
      expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
        CrystalClick::LZ4.decode_into_disjoint_padded(malformed, destination, expected.size)
      end
      LZ4WideFastPathFixture.check_outer_guards(storage, view_size, 0xd1_u8)
    end

    truncated = encoded[0, encoded.size - 1]
    storage = LZ4WideFastPathFixture.guarded_output(expected.size, CrystalClick::LZ4::PADDING_SIZE, 0xe2_u8)
    view_size = expected.size + CrystalClick::LZ4::PADDING_SIZE
    destination = storage[LZ4WideFastPathFixture::GUARD_SIZE, view_size]
    expect_raises(CrystalClick::CorruptPartError, "truncated LZ4 input") do
      CrystalClick::LZ4.decode_into_disjoint_padded(truncated, destination, expected.size)
    end
    LZ4WideFastPathFixture.check_outer_guards(storage, view_size, 0xe2_u8)
  end

  it "checks both offsets of adjacent zero-literal eight-byte matches" do
    {1, 3, 7, 8, 16, 64, 68}.each do |first_distance|
      # Distances one through seven overlap; distance eight copies exactly the
      # first match and proves that the second token can consume its output.
      {1, 4, 8, LZ4WideFastPathFixture::PREFIX_OUTPUT_SIZE + 8}.each do |second_distance|
        encoded, oracle = LZ4WideFastPathFixture.two_zero_literal_matches(first_distance, second_distance, first_distance * 19 + second_distance)
        exact = CrystalClick::LZ4.decode(encoded, oracle.size)
        exact.should eq(oracle)

        view_size = oracle.size + CrystalClick::LZ4::PADDING_SIZE
        storage = LZ4WideFastPathFixture.guarded_output(oracle.size, CrystalClick::LZ4::PADDING_SIZE, 0x93_u8)
        destination = storage[LZ4WideFastPathFixture::GUARD_SIZE, view_size]
        fast = CrystalClick::LZ4.decode_into_disjoint_padded(encoded, destination, oracle.size)
        fast.should eq(exact)
        LZ4WideFastPathFixture.check_outer_guards(storage, view_size, 0x93_u8)
      end
    end

    encoded, expected = LZ4WideFastPathFixture.two_zero_literal_matches(16, 8, 0x2a)
    first_distance_offset = LZ4WideFastPathFixture::PREFIX_OUTPUT_SIZE + 1
    second_distance_offset = first_distance_offset + 3
    {0, LZ4WideFastPathFixture::PREFIX_OUTPUT_SIZE + 1}.each do |distance|
      malformed = encoded.dup
      malformed[first_distance_offset] = (distance & 0xff).to_u8
      malformed[first_distance_offset + 1] = (distance >> 8).to_u8
      storage = LZ4WideFastPathFixture.guarded_output(expected.size, CrystalClick::LZ4::PADDING_SIZE, 0xa4_u8)
      view_size = expected.size + CrystalClick::LZ4::PADDING_SIZE
      expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
        CrystalClick::LZ4.decode_into_disjoint_padded(malformed, storage[LZ4WideFastPathFixture::GUARD_SIZE, view_size], expected.size)
      end
      LZ4WideFastPathFixture.check_outer_guards(storage, view_size, 0xa4_u8)
    end

    {0, LZ4WideFastPathFixture::PREFIX_OUTPUT_SIZE + 9}.each do |distance|
      malformed = encoded.dup
      malformed[second_distance_offset] = (distance & 0xff).to_u8
      malformed[second_distance_offset + 1] = (distance >> 8).to_u8
      storage = LZ4WideFastPathFixture.guarded_output(expected.size, CrystalClick::LZ4::PADDING_SIZE, 0xb5_u8)
      view_size = expected.size + CrystalClick::LZ4::PADDING_SIZE
      expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
        CrystalClick::LZ4.decode_into_disjoint_padded(malformed, storage[LZ4WideFastPathFixture::GUARD_SIZE, view_size], expected.size)
      end
      LZ4WideFastPathFixture.check_outer_guards(storage, view_size, 0xb5_u8)
    end
  end

  it "keeps wide match extension boundaries at zero, 254 and continued 255" do
    {Bytes[0], Bytes[254], Bytes[255, 0]}.each do |extension|
      prefix, history = LZ4WideFastPathFixture.seeded_prefix(extension.size * 13 + extension.sum(&.to_i))
      tail = Bytes.new(LZ4WideFastPathFixture::FINAL_LITERAL_COUNT) { |i| ((0xd0 + i * 7) & 0xff).to_u8 }
      match_length = 19 + extension.sum(&.to_i)
      encoded = prefix + Bytes[0x0f, 16, 0] + extension + Bytes[0xf0, 13] + tail
      oracle = Bytes.new(history.size + match_length + tail.size)
      oracle[0, history.size].copy_from(history)
      match_length.times { |i| oracle[history.size + i] = oracle[history.size + i - 16] }
      oracle[history.size + match_length, tail.size].copy_from(tail)

      exact = CrystalClick::LZ4.decode(encoded, oracle.size)
      exact.should eq(oracle)
      view_size = oracle.size + CrystalClick::LZ4::PADDING_SIZE
      storage = LZ4WideFastPathFixture.guarded_output(oracle.size, CrystalClick::LZ4::PADDING_SIZE, 0xc6_u8)
      result = CrystalClick::LZ4.decode_into_disjoint_padded(
        encoded,
        storage[LZ4WideFastPathFixture::GUARD_SIZE, view_size],
        oracle.size
      )
      result.should eq(exact)
      LZ4WideFastPathFixture.check_outer_guards(storage, view_size, 0xc6_u8)
    end
  end

  it "rejects a fast-pair alias before changing the shared buffer" do
    encoded, expected = LZ4WideFastPathFixture.short_pair(14, 18, 82, 0x49)
    output_size = expected.size + CrystalClick::LZ4::PADDING_SIZE
    shared = Bytes.new(output_size + 32, 0x6d_u8)
    input_offset = 8
    shared[input_offset, encoded.size].copy_from(encoded)
    before = shared.dup

    expect_raises(CrystalClick::BoundsError, "LZ4 input and destination must be disjoint") do
      CrystalClick::LZ4.decode_into_disjoint_padded(shared[input_offset, encoded.size], shared[0, output_size], expected.size)
    end
    shared.should eq(before)
  end

  it "rejects one byte short of padding without touching either guard" do
    encoded, expected = LZ4WideFastPathFixture.short_pair(0, 4, 16, 0x62)
    storage = LZ4WideFastPathFixture.guarded_output(expected.size, CrystalClick::LZ4::PADDING_SIZE - 1, 0x7e_u8)
    before = storage.dup
    view_size = expected.size + CrystalClick::LZ4::PADDING_SIZE - 1

    expect_raises(CrystalClick::CorruptPartError, "LZ4 padded destination is too small") do
      CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[LZ4WideFastPathFixture::GUARD_SIZE, view_size], expected.size)
    end
    storage.should eq(before)
  end
end
