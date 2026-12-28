require "./spec_helper"

module LZ4SpecFixture
  def self.match_block(literals : Bytes, distance : Int, match_length : Int, tail = Bytes.empty) : Bytes
    raise "fixture distance must fit the literal seed" unless distance > 0 && distance <= literals.size
    raise "fixture match must contain at least four bytes" unless match_length >= 4

    literal_nibble = literals.size < 15 ? literals.size : 15
    match_nibble = match_length < 19 ? match_length - 4 : 15
    encoded = [] of UInt8
    encoded << ((literal_nibble << 4) | match_nibble).to_u8
    append_extension(encoded, literals.size - 15) if literal_nibble == 15
    literals.each { |byte| encoded << byte }
    encoded << (distance & 0xff).to_u8
    encoded << ((distance >> 8) & 0xff).to_u8
    append_extension(encoded, match_length - 19) if match_nibble == 15

    unless tail.empty?
      tail_nibble = tail.size < 15 ? tail.size : 15
      encoded << (tail_nibble << 4).to_u8
      append_extension(encoded, tail.size - 15) if tail_nibble == 15
      tail.each { |byte| encoded << byte }
    end

    Bytes.new(encoded.size) { |index| encoded[index] }
  end

  def self.expected_periodic(seed : Bytes, match_length : Int, tail = Bytes.empty) : Bytes
    raise "fixture seed must not be empty" if seed.empty?

    expected = Bytes.new(seed.size + match_length + tail.size)
    expected[0, seed.size].copy_from(seed)
    match_length.times do |index|
      expected[seed.size + index] = seed[index % seed.size]
    end
    expected[seed.size + match_length, tail.size].copy_from(tail) unless tail.empty?
    expected
  end

  def self.expected_match(literals : Bytes, distance : Int, match_length : Int) : Bytes
    raise "fixture distance must fit the literal seed" unless distance > 0 && distance <= literals.size
    raise "fixture match must contain at least four bytes" unless match_length >= 4

    expected = Bytes.new(literals.size + match_length)
    expected[0, literals.size].copy_from(literals)
    match_length.times do |index|
      expected[literals.size + index] = expected[literals.size + index - distance]
    end
    expected
  end

  private def self.append_extension(encoded : Array(UInt8), length : Int)
    remaining = length
    while remaining >= 255
      encoded << 255_u8
      remaining -= 255
    end
    encoded << remaining.to_u8
  end
end

describe CrystalClick::LZ4 do
  it "expands long disjoint matches from initialized history across the bulk threshold" do
    seed = Bytes.new(1311) { |i| ((i * 7 + i // 251) % 256).to_u8 }
    {1, 7, 8, 9, 15, 16, 17, 513, 1024, 1311}.each do |distance|
      {1023, 1024, 1025, 2049, 65_537}.each do |length|
        encoded = LZ4SpecFixture.match_block(seed, distance, length)
        expected = LZ4SpecFixture.expected_match(seed, distance, length)
        storage = Bytes.new(expected.size + 9, 0xa5_u8)
        actual = CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, expected.size + 7], expected.size)
        actual.should eq(expected)
        storage[0].should eq(0xa5_u8)
        storage[-1].should eq(0xa5_u8)
        expect_raises(CrystalClick::CorruptPartError) do
          CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, expected.size + 6], expected.size - 1)
        end
        storage[-1].should eq(0xa5_u8)
      end
    end
  end

  it "checks both distances and literals of adjacent 15-byte matches at the fast margins" do
    seed = Bytes.new(64) { |i| (i * 3 + 1).to_u8 }
    prefix = LZ4SpecFixture.match_block(seed, 64, 4)
    history = LZ4SpecFixture.expected_match(seed, 64, 4)
    # The pair occupies eight input bytes. Nine final literals give exactly
    # 18 bytes of input at the first token. Shorter tails force the fallback.
    {8, 9, 10}.each do |n|
      tail = Bytes.new(n, 0xcc_u8)
      suffix = Bytes[(n << 4).to_u8] + tail
      {1, 15, 16, 17, 31, 32, 33, 64, 68, 69}.each do |distance|
        {distance, 1, 16, 32, 85}.each do |second|
          encoded = prefix + Bytes[0x1b, 0x52, distance.to_u8, 0, 0x1b, 0xef, second.to_u8, 0] + suffix
          first = LZ4SpecFixture.expected_match(history + Bytes[0x52], distance, 15)
          expected = LZ4SpecFixture.expected_match(first + Bytes[0xef], second, 15) + tail
          storage = Bytes.new(expected.size + 9, 0xaa_u8)
          actual = CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, expected.size + 7], expected.size)
          actual.should eq(expected)
          storage[0].should eq(0xaa_u8)
          storage[-1].should eq(0xaa_u8)
        end
      end
      # Matching offsets alone are insufficient when the token changes.
      different = prefix + Bytes[0x1b, 0x52, 16, 0, 0x1a, 0xef, 16, 0] + suffix
      first = LZ4SpecFixture.expected_match(history + Bytes[0x52], 16, 15)
      expected = LZ4SpecFixture.expected_match(first + Bytes[0xef], 16, 14) + tail
      CrystalClick::LZ4.decode_into_disjoint_padded(different, Bytes.new(expected.size + 7), expected.size).should eq(expected)

      # An invalid second offset may differ only in its high byte.
      {0, 86, 272, 65_535}.each do |second|
        encoded = prefix + Bytes[0x1b, 0x52, 16, 0, 0x1b, 0xef, (second & 255).to_u8, (second >> 8).to_u8] + suffix
        size = history.size + 32 + n
        storage = Bytes.new(size + 9, 0xaa_u8)
        expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
          CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, size + 7], size)
        end
        storage[0].should eq(0xaa_u8)
        storage[-1].should eq(0xaa_u8)
      end
    end
  end

  it "resumes the disjoint fast loop after a checked extension and overwrites speculative literals" do
    tail = Bytes.new(40) { |i| (0x80 + i).to_u8 }
    encoded = Bytes[0x40, 0x31, 0x42, 0x53, 0x64, 0x04, 0x00,
      0x22, 0xa1, 0xb2, 0x06, 0x00,
      0x0f, 0x04, 0x00, 0x00,
      0x22, 0xc3, 0xd4, 0x06, 0x00, 0xf0, 0x19] + tail
    expected = [0x31_u8, 0x42_u8, 0x53_u8, 0x64_u8]
    4.times { expected << expected[expected.size - 4] }
    expected << 0xa1_u8 << 0xb2_u8
    6.times { expected << expected[expected.size - 6] }
    19.times { expected << expected[expected.size - 4] }
    expected << 0xc3_u8 << 0xd4_u8
    6.times { expected << expected[expected.size - 6] }
    tail.each { |byte| expected << byte }
    oracle = Bytes.new(expected.size) { |i| expected[i] }

    {oracle.size, oracle.size.to_i64, oracle.size.to_u32, oracle.size.to_u64}.each do |size|
      storage = Bytes.new(oracle.size + 9, 0xee_u8)
      result = CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, oracle.size + 7], size)
      result.should eq(oracle)
      storage[0].should eq(0xee_u8)
      storage[-1].should eq(0xee_u8)
    end
    expect_raises(CrystalClick::CorruptPartError) do
      CrystalClick::LZ4.decode_into_disjoint_padded(encoded, Bytes.new(90), UInt64::MAX)
    end
    CrystalClick::LZ4.decode_into_disjoint_padded(Bytes.empty, Bytes.new(7), 0_u64).size.should eq(0)
  end

  it "rejects invalid distances after a fast short match without crossing destination guards" do
    tail = Bytes[0xf0, 0x19] + Bytes.new(40, 0x41_u8)
    {0, 9, 65535}.each do |distance|
      encoded = Bytes[0x40, 0x31, 0x42, 0x53, 0x64, 0x04, 0x00,
        0x00, (distance & 255).to_u8, (distance >> 8).to_u8] + tail
      storage = Bytes.new(89, 0xee_u8)
      expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
        CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, 87], 80)
      end
      storage[0].should eq(0xee_u8)
      storage[-1].should eq(0xee_u8)
    end
  end

  it "copies dependent short matches in order at both disjoint fast margins" do
    seed = Bytes.new(16) { |i| (0x30 + i).to_u8 }
    start = LZ4SpecFixture.match_block(seed, 16, 4)
    prefix = LZ4SpecFixture.expected_match(seed, 16, 4)
    tail = Bytes.new(14) { |i| (0x90 + i).to_u8 }

    # The last match has exactly 18 input and 32 output bytes left.
    # Distance one repeats the last byte. At distances 8..17 the
    # last match must read bytes written by earlier word copies.
    (1..18).each do |distance|
      (4..18).each do |length|
        encoded = start + Bytes[(length - 4).to_u8, distance.to_u8, 0,
          0x0e, distance.to_u8, 0, 0xe0] + tail
        first = LZ4SpecFixture.expected_match(prefix, distance, length)
        expected = LZ4SpecFixture.expected_match(first, distance, 18) + tail
        storage = Bytes.new(expected.size + 9, 0xee_u8)
        result = CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, expected.size + 7], expected.size)
        result.should eq(expected)
        storage[0].should eq(0xee_u8)
        storage[-1].should eq(0xee_u8)
      end
    end
  end

  it "checks fast zero tokens at short distances and rejects invalid distances" do
    seed = Bytes.new(16) { |i| (i + 0x40).to_u8 }
    tail = Bytes.new(40) { |i| (i + 0x80).to_u8 }
    (1..4).each do |distance|
      encoded = Bytes[0xf0, 1] + seed + Bytes[16, 0, 0, distance.to_u8, 0, 0xf0, 25] + tail
      prefix = LZ4SpecFixture.expected_match(seed, 16, 4)
      expected = LZ4SpecFixture.expected_match(prefix, distance, 4) + tail
      storage = Bytes.new(73, 0xee_u8)
      CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, 71], 64).should eq(expected)
      storage[0].should eq(0xee_u8)
      storage[-1].should eq(0xee_u8)
    end
    (0..14).each do |token|
      {0, 21, 65535}.each do |distance|
        encoded = Bytes[0xf0, 1] + seed + Bytes[16, 0, token.to_u8, (distance & 255).to_u8, (distance >> 8).to_u8, 0xf0, 25] + tail
        expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
          CrystalClick::LZ4.decode_into_disjoint_padded(encoded, Bytes.new(71 + token), 64 + token)
        end
      end
    end
  end

  it "consumes extended zero-literal lengths even inside the fast margins" do
    seed = Bytes.new(16) { |i| (0x40 + i).to_u8 }
    tail = Bytes.new(40) { |i| (0x80 + i).to_u8 }
    prefix = LZ4SpecFixture.expected_match(seed, 16, 4)
    {Bytes[0], Bytes[6], Bytes[255, 0], Bytes[255, 255, 0]}.each do |extension|
      length = extension.sum(19, &.to_i)
      encoded = Bytes[0xf0, 1] + seed + Bytes[16, 0, 0x0f, 16, 0] + extension + Bytes[0xf0, 25] + tail
      expected = LZ4SpecFixture.expected_match(prefix, 16, length) + tail
      buffer = Bytes.new(expected.size + CrystalClick::LZ4::PADDING_SIZE)
      CrystalClick::LZ4.decode_into_disjoint_padded(encoded, buffer, expected.size).should eq(expected)
    end
  end

  it "keeps short matches in order across one-byte and continued length extensions" do
    seed = Bytes.new(16) { |i| (0x30 + i).to_u8 }
    start = LZ4SpecFixture.match_block(seed, 16, 4) + Bytes[0, 8, 0]
    prefix = LZ4SpecFixture.expected_match(LZ4SpecFixture.expected_match(seed, 16, 4), 8, 4)
    tail = Bytes.new(32, 0xb7_u8)

    {0, 1, 14}.each do |count|
      literals = Bytes.new(count) { |i| (0x70 + i).to_u8 }
      history = prefix + literals
      header = start + Bytes[((count << 4) | 15).to_u8] + literals
      {1, 2, 7, 8, 15, 16, history.size}.each do |distance|
        {19, 24, 25, 32, 33, 273, 274}.each do |length|
          extension = length == 274 ? Bytes[255, 0] : Bytes[(length - 19).to_u8]
          encoded = header + Bytes[distance.to_u8, 0] + extension + Bytes[4, 8, 0, 0xf0, 17] + tail
          expanded = LZ4SpecFixture.expected_match(history, distance, length)
          expected = LZ4SpecFixture.expected_match(expanded, 8, 8) + tail
          storage = Bytes.new(expected.size + 9, 0xee_u8)
          result = CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, expected.size + 7], expected.size)
          result.should eq(expected)
          storage[0].should eq(0xee_u8)
          storage[-1].should eq(0xee_u8)
        end
      end
    end
  end

  it "rejects invalid extended matches before crossing the disjoint output margin" do
    seed = Bytes.new(16) { |i| i.to_u8 }
    prefix = LZ4SpecFixture.match_block(seed, 16, 4)
    tail = Bytes[0xf0, 17] + Bytes.new(32, 0xab_u8)
    {0, 21, 65535}.each do |distance|
      encoded = prefix + Bytes[15, (distance & 255).to_u8, (distance >> 8).to_u8, 13] + tail
      expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
        CrystalClick::LZ4.decode_into_disjoint_padded(encoded, Bytes.new(84 + 7), 84)
      end
    end

    # The extension byte is the last byte of the 18-byte input margin.
    literals = Bytes.new(14, 0x71_u8)
    header = prefix + Bytes[0xef] + literals + Bytes[34, 0]
    expect_raises(CrystalClick::CorruptPartError, "truncated LZ4 input") do
      CrystalClick::LZ4.decode_into_disjoint_padded(header + Bytes[255], Bytes.new(320), 313)
    end

    # The output has 32 bytes left. A 33-byte match cannot use the pad.
    encoded = prefix + Bytes[15, 16, 0, 14] + tail
    storage = Bytes.new(52 + 9, 0xee_u8)
    expect_raises(CrystalClick::CorruptPartError, "LZ4 output exceeds declared size") do
      CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, 52 + 7], 52)
    end
    storage[0].should eq(0xee_u8)
    storage[-1].should eq(0xee_u8)
  end

  it "expands each short distance across wild-copy boundaries" do
    (1..7).each do |distance|
      seed = Bytes.new(17) { |i| (i * 13 + 3).to_u8 }
      (4..48).each do |length|
        encoded = LZ4SpecFixture.match_block(seed, distance, length)
        expected = LZ4SpecFixture.expected_match(seed, distance, length)
        storage = Bytes.new(expected.size + CrystalClick::LZ4::PADDING_SIZE + 2, 0xee_u8)
        result = CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, expected.size + 7], expected.size)
        result.should eq(expected)
        storage[0].should eq(0xee_u8)
        storage[-1].should eq(0xee_u8)
      end
    end
  end

  it "checks disjoint fast tokens across literal, distance and margin boundaries" do
    (0..14).each do |literal_count|
      {1, 4, 7, 8, 16}.each do |distance|
        (4..18).each do |match_length|
          {0, 8, 40}.each do |tail_length|
            seed = Bytes.new(12) { |i| (0x20 + i).to_u8 }
            literals = Bytes.new(literal_count) { |i| (0x50 + i).to_u8 }
            tail = Bytes.new(tail_length) { |i| (0x80 + i).to_u8 }
            encoded = Bytes[0xc0] + seed + Bytes[12, 0, ((literal_count << 4) | (match_length - 4)).to_u8] +
                      literals + Bytes[distance.to_u8, 0]
            encoded += Bytes[(tail_length << 4).to_u8] + tail if tail_length > 0 && tail_length < 15
            encoded += Bytes[0xf0, (tail_length - 15).to_u8] + tail if tail_length >= 15
            size = 16 + literal_count + match_length + tail_length
            expected = CrystalClick::LZ4.decode(encoded, size)
            storage = Bytes.new(size + 9, 0xee_u8)
            result = CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, size + 7], size)
            result.should eq(expected)
            storage[0].should eq(0xee_u8)
            storage[-1].should eq(0xee_u8)
          end
        end
      end
    end
  end

  it "decodes disjoint padded short and overlapping matches within its padding" do
    (1..16).each do |distance|
      {4, 5, 6, 7, 8, 9, 18, 19, 73}.each do |length|
        seed = Bytes.new(16) { |i| (i + 0x20).to_u8 }
        tail = Bytes.new(40) { |i| (i + 0x60).to_u8 }
        encoded = LZ4SpecFixture.match_block(seed, distance, length, tail)
        expected = CrystalClick::LZ4.decode(encoded, seed.size + length + tail.size)
        storage = Bytes.new(expected.size + CrystalClick::LZ4::PADDING_SIZE + 2, 0xee_u8)
        destination = storage[1, expected.size + CrystalClick::LZ4::PADDING_SIZE]
        result = CrystalClick::LZ4.decode_into_disjoint_padded(encoded, destination, expected.size)
        result.to_unsafe.should eq(destination.to_unsafe)
        result.should eq(expected)
        storage[0].should eq(0xee_u8)
        storage[-1].should eq(0xee_u8)
      end
    end
  end

  it "bounds the final wild copy for extended matches without trailing literals" do
    seed = Bytes.new(17) { |i| (i + 1).to_u8 }
    {7, 8, 9, 16, 17}.each do |distance|
      (273..281).each do |length|
        encoded = LZ4SpecFixture.match_block(seed, distance, length)
        expected = LZ4SpecFixture.expected_match(seed, distance, length)
        size = expected.size + CrystalClick::LZ4::PADDING_SIZE
        storage = Bytes.new(size + 2, 0xee_u8)
        result = CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, size], expected.size)
        result.should eq(expected)
        storage[0].should eq(0xee_u8)
        storage[-1].should eq(0xee_u8)
      end
    end
  end

  it "bounds wide disjoint copies at the end of the padded destination" do
    seed = Bytes.new(64) { |i| (i + 1).to_u8 }
    {15, 16, 17, 24, 31, 32, 64}.each do |distance|
      (8..80).each do |length|
        encoded = LZ4SpecFixture.match_block(seed, distance, length)
        expected = LZ4SpecFixture.expected_match(seed, distance, length)
        size = expected.size + CrystalClick::LZ4::PADDING_SIZE
        storage = Bytes.new(size + 2, 0xee_u8)
        CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, size], expected.size).should eq(expected)
        storage[0].should eq(0xee_u8)
        storage[-1].should eq(0xee_u8)
      end
    end
  end

  it "checks disjoint padded capacity and rejects malformed input within bounds" do
    expect_raises(CrystalClick::CorruptPartError) do
      CrystalClick::LZ4.decode_into_disjoint_padded(Bytes.empty, Bytes.new(7), -1)
    end
    expect_raises(CrystalClick::CorruptPartError) do
      CrystalClick::LZ4.decode_into_disjoint_padded(Bytes.empty, Bytes.new(7), 1)
    end
    read_only_storage = Bytes.new(8)
    read_only = Bytes.new(read_only_storage.to_unsafe, 8, read_only: true)
    expect_raises(CrystalClick::BoundsError) do
      CrystalClick::LZ4.decode_into_disjoint_padded(Bytes.empty, read_only, 1)
    end
    shared = Bytes.new(20)
    expect_raises(CrystalClick::BoundsError, "LZ4 input and destination must be disjoint") do
      CrystalClick::LZ4.decode_into_disjoint_padded(shared[0, 2], shared[1, 8], 1)
    end
    expect_raises(CrystalClick::BoundsError, "LZ4 input and destination must be disjoint") do
      CrystalClick::LZ4.decode_into_disjoint_padded(shared[2, 2], shared[0, 8], 1)
    end
    {Bytes[0x20], Bytes[0xf0], Bytes[0x10, 0x41, 0x01],
     Bytes[0x10, 0x41, 0x00, 0x00], Bytes[0x1f, 0x41, 0x01, 0x00]}.each do |encoded|
      storage = Bytes.new(49, 0xee_u8)
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, 47], 40)
      end
      storage[0].should eq(0xee_u8)
      storage[-1].should eq(0xee_u8)
    end
  end

  it "copies zero-literal short matches exactly at overlapping and disjoint distances" do
    {4, 8}.each do |length|
      (1..16).each do |distance|
        tail = Bytes.new(40) { |i| (i + 0x40).to_u8 }
        seed = Bytes.new(12) { |i| (i + 0x20).to_u8 }
        encoded = Bytes[0xc0] + seed + Bytes[0x0c, 0x00, (length - 4).to_u8,
          distance.to_u8, 0x00, 0xf0, 0x19] + tail
        expected = Bytes.new(16 + length + tail.size)
        expected[0, 12].copy_from(seed)
        expected[12, 4].copy_from(seed[0, 4])
        length.times { |i| expected[16 + i] = expected[16 + i - distance] }
        expected[16 + length, tail.size].copy_from(tail)
        storage = Bytes.new(expected.size + 2, 0xee_u8)
        CrystalClick::LZ4.decode_into(encoded, storage[1, expected.size], expected.size).should eq(expected)
        storage[0].should eq(0xee_u8)
        storage[-1].should eq(0xee_u8)
      end
    end
  end

  it "retains prior writes when a zero-literal match has an invalid distance" do
    {0, 6}.each do |distance|
      encoded = Bytes[0x10, 0x61, 0x01, 0x00, 0x00, distance.to_u8, 0x00,
        0xf0, 0x19] + Bytes.new(40)
      storage = Bytes.new(51, 0xee_u8)
      expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
        CrystalClick::LZ4.decode_into(encoded, storage[1, 49], 49)
      end
      storage[1, 5].should eq(Bytes.new(5, 0x61_u8))
      storage[6, 45].should eq(Bytes.new(45, 0xee_u8))
    end
  end

  it "decodes literals and overlapping matches" do
    # Token: one literal ('a'), one match of length 6 at distance 1.
    input = Bytes[0x12, 0x61, 0x01, 0x00]
    CrystalClick::LZ4.decode(input, 7).should eq(Bytes[0x61, 0x61, 0x61, 0x61, 0x61, 0x61, 0x61])
  end

  it "decodes short tokens on both sides of an extended overlapping match" do
    tail = Bytes.new(23) { |index| index.to_u8 }
    tokens = Bytes[
      0x20, 0x41, 0x42, 0x02, 0x00,
      0x1f, 0x43, 0x01, 0x00, 0x00,
      0x20, 0x44, 0x45, 0x02, 0x00,
      0xf0, 0x08,
    ]
    input = tokens + tail
    expected = "ABABAB".to_slice + Bytes.new(20, 0x43_u8) + "DEDEDE".to_slice + tail
    output = Bytes.new(expected.size + 2, 0xa5_u8)

    CrystalClick::LZ4.decode_into(input, output[1, expected.size], expected.size).should eq(expected)
    output[0].should eq(0xa5_u8)
    output[-1].should eq(0xa5_u8)
  end

  it "decodes into padded capacity without changing short-literal or sequential-token semantics" do
    # The first three literals have at least eight bytes remaining in the exact
    # compressed range. The following match must replace any speculative tail
    # bytes before the second token appends its final literals.
    encoded = Bytes[0x32, 0x61, 0x62, 0x63, 0x03, 0x00, 0x30, 0x78, 0x79, 0x7a]
    input_storage = Bytes.new(encoded.size + 2, 0xee_u8)
    input_storage[1, encoded.size].copy_from(encoded)
    input = Bytes.new(input_storage[1, encoded.size].to_unsafe, encoded.size, read_only: true)
    expected = Bytes[0x61, 0x62, 0x63, 0x61, 0x62, 0x63, 0x61, 0x62, 0x63, 0x78, 0x79, 0x7a]
    output_storage = Bytes.new(expected.size + CrystalClick::LZ4::PADDING_SIZE + 33, 0xee_u8)
    output = output_storage[17, expected.size + CrystalClick::LZ4::PADDING_SIZE]

    result = CrystalClick::LZ4.decode_into_padded(input, output, expected.size)

    CrystalClick::LZ4::PADDING_SIZE.should eq(7)
    result.size.should eq(expected.size)
    result.to_unsafe.should eq(output.to_unsafe)
    result.should eq(expected)
    input_storage[0].should eq(0xee_u8)
    input_storage[-1].should eq(0xee_u8)
    output_storage[0, 17].should eq(Bytes.new(17, 0xee_u8))
    output_storage[17 + output.size, output_storage.size - 17 - output.size].should eq(Bytes.new(16, 0xee_u8))
  end

  it "keeps padded match copies correct below, at, and above the eight-byte distance boundary" do
    {7, 8, 9}.each do |distance|
      seed = Bytes.new(distance) { |index| (0x31 + index).to_u8 }
      {4, 8, 17}.each do |match_length|
        expected = LZ4SpecFixture.expected_periodic(seed, match_length)
        encoded = LZ4SpecFixture.match_block(seed, distance, match_length)
        guard_size = 16
        output_storage = Bytes.new(guard_size + expected.size + CrystalClick::LZ4::PADDING_SIZE + guard_size, 0xee_u8)
        output = output_storage[guard_size, expected.size + CrystalClick::LZ4::PADDING_SIZE]

        result = CrystalClick::LZ4.decode_into_padded(encoded, output, expected.size)

        result.size.should eq(expected.size)
        result.should eq(expected)
        output_storage[0, guard_size].should eq(Bytes.new(guard_size, 0xee_u8))
        output_storage[guard_size + output.size, guard_size].should eq(Bytes.new(guard_size, 0xee_u8))
      end
    end
  end

  it "requires writable output with seven padding bytes and preserves corruption checks" do
    input = Bytes[0x10, 0x61]
    expect_raises(CrystalClick::CorruptPartError) do
      CrystalClick::LZ4.decode_into_padded(input, Bytes.new(1 + CrystalClick::LZ4::PADDING_SIZE), 2)
    end

    read_only_storage = Bytes.new(2 + CrystalClick::LZ4::PADDING_SIZE)
    read_only_output = Bytes.new(read_only_storage.to_unsafe, read_only_storage.size, read_only: true)
    expect_raises(CrystalClick::BoundsError) do
      CrystalClick::LZ4.decode_into_padded(input, read_only_output, 2)
    end

    {Bytes[0x20, 0x41], Bytes[0x10, 0x41, 0x01], Bytes[0xf0], Bytes[0x10, 0x41, 0x00, 0x00], Bytes[0x10, 0x41]}.each do |malformed|
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::LZ4.decode_into_padded(malformed, Bytes.new(40 + CrystalClick::LZ4::PADDING_SIZE), 40)
      end
    end
  end

  it "copies zero through five literal bytes exactly at unaligned slice edges" do
    {0, 1, 2, 3, 4, 5}.each do |length|
      literals = Bytes.new(length) { |index| (0x31 + index).to_u8 }
      encoded = Bytes.new(length + 1)
      encoded[0] = (length << 4).to_u8
      encoded[1, length].copy_from(literals) unless literals.empty?

      input_storage = Bytes.new(encoded.size + 2, 0xee_u8)
      input_storage[1, encoded.size].copy_from(encoded)
      input = input_storage[1, encoded.size]
      output_storage = Bytes.new(length + 2, 0xee_u8)
      output = output_storage[1, length]

      CrystalClick::LZ4.decode_into(input, output, length).should eq(literals)
      output_storage[0].should eq(0xee_u8)
      output_storage[-1].should eq(0xee_u8)
      input_storage[0].should eq(0xee_u8)
      input_storage[-1].should eq(0xee_u8)
    end
  end

  it "copies non-overlapping matches and forward matches at distances one through three" do
    prefix = Bytes[0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48]
    input = LZ4SpecFixture.match_block(prefix, prefix.size, 5)
    CrystalClick::LZ4.decode(input, 13).should eq(Bytes[0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x41, 0x42, 0x43, 0x44, 0x45])

    {Bytes[0x41], Bytes[0x42, 0x43], Bytes[0x58, 0x59, 0x5a]}.each do |seed|
      match_length = 73
      expected = LZ4SpecFixture.expected_periodic(seed, match_length)
      input = LZ4SpecFixture.match_block(seed, seed.size, match_length)
      CrystalClick::LZ4.decode(input, expected.size).should eq(expected)
    end
  end

  it "repeats one initialized byte into an eight-byte match at unaligned offsets" do
    seed = Bytes[0xfb]
    {Bytes.empty, Bytes.new(40) { |index| index.to_u8 }}.each do |tail|
      expected = LZ4SpecFixture.expected_periodic(seed, 8, tail)
      encoded = LZ4SpecFixture.match_block(seed, 1, 8, tail)

      {0, CrystalClick::LZ4::PADDING_SIZE}.each do |padding|
        storage = Bytes.new(expected.size + padding + 4, 0xee_u8)
        destination = storage[3, expected.size + padding]
        actual = if padding.zero?
                   CrystalClick::LZ4.decode_into(encoded, destination, expected.size)
                 else
                   CrystalClick::LZ4.decode_into_padded(encoded, destination, expected.size)
                 end

        actual.should eq(expected)
        storage[0, 3].should eq(Bytes[0xee, 0xee, 0xee])
        storage[-1].should eq(0xee_u8)
      end
    end
  end

  it "preserves the eight-byte repeat when the next match distance is invalid" do
    encoded = Bytes.new(24)
    encoded[0, 4].copy_from(LZ4SpecFixture.match_block(Bytes[0xfb], 1, 8))

    {0, CrystalClick::LZ4::PADDING_SIZE}.each do |padding|
      storage = Bytes.new(45 + padding + 4, 0xee_u8)
      destination = storage[3, 45 + padding]
      expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
        if padding.zero?
          CrystalClick::LZ4.decode_into(encoded, destination, 45)
        else
          CrystalClick::LZ4.decode_into_padded(encoded, destination, 45)
        end
      end
      storage[0, 3].should eq(Bytes[0xee, 0xee, 0xee])
      storage[3, 9].should eq(Bytes.new(9, 0xfb_u8))
      storage[12..].should eq(Bytes.new(storage.size - 12, 0xee_u8))
    end
  end

  it "copies each short disjoint match width at unaligned offsets without touching sink guards" do
    literals = Bytes[0x13, 0x2b, 0x47, 0x5d, 0x62, 0x7e, 0x8b, 0x91, 0xa7, 0xb3, 0xc5, 0xd9, 0xe1]
    guard_size = 16
    guard = Bytes.new(guard_size, 0xee_u8)

    {4, 5, 6, 7}.each do |match_length|
      {match_length, match_length + 3}.each do |distance|
        expected = LZ4SpecFixture.expected_match(literals, distance, match_length)
        input = LZ4SpecFixture.match_block(literals, distance, match_length)
        storage = Bytes.new(expected.size + (guard_size * 2), 0xee_u8)
        destination = storage[guard_size, expected.size]

        result = CrystalClick::LZ4.decode_into(input, destination, expected.size)

        result.size.should eq(expected.size)
        result.should eq(expected)
        storage[0, guard_size].should eq(guard)
        storage[guard_size + expected.size, guard_size].should eq(guard)
      end
    end
  end

  it "specializes token 0x22 at the exact output margin and keeps distance five overlap-safe" do
    seed = Bytes[0x31, 0x42, 0x53, 0x64]
    tail = Bytes.new(24) { |index| (0x70 + index).to_u8 }
    prefix = Bytes[0x40, 0x31, 0x42, 0x53, 0x64, 0x04, 0x00]
    final_literals = Bytes[0xf0, 0x09] + tail
    guard_size = 16
    guard = Bytes.new(guard_size, 0xee_u8)

    {5, 6}.each do |distance|
      input = prefix + Bytes[0x22, 0xa1, 0xb2, distance.to_u8, 0x00] + final_literals
      expected = Bytes.new(40)
      expected[0, 4].copy_from(seed)
      expected[4, 4].copy_from(seed)
      expected[8] = 0xa1_u8
      expected[9] = 0xb2_u8
      6.times { |index| expected[10 + index] = expected[10 + index - distance] }
      expected[16, tail.size].copy_from(tail)

      input.size.should eq(38)
      expected.size.should eq(40) # output_index 8 equals expected_size - FAST_OUTPUT_MARGIN
      storage = Bytes.new(expected.size + (guard_size * 2), 0xee_u8)
      destination = storage[guard_size, expected.size]
      CrystalClick::LZ4.decode_into(input, destination, expected.size).should eq(expected)
      storage[0, guard_size].should eq(guard)
      storage[guard_size + expected.size, guard_size].should eq(guard)

      if distance == 6
        short_storage = Bytes.new(guard_size + 39 + guard_size, 0xee_u8)
        short_destination = short_storage[guard_size, 39]
        expect_raises(CrystalClick::CorruptPartError, "LZ4 output exceeds declared size") do
          CrystalClick::LZ4.decode_into(input, short_destination, 39)
        end
        short_destination[0, 16].should eq(expected[0, 16])
        short_destination[16, 23].should eq(Bytes.new(23, 0xee_u8))
        short_storage[0, guard_size].should eq(guard)
        short_storage[guard_size + 39, guard_size].should eq(guard)
      end
    end
  end

  it "handles token 0x22 at the exact fast input margin before a truncated extension" do
    input = Bytes[
      0x40, 0x31, 0x42, 0x53, 0x64, 0x04, 0x00,
      0x22, 0xa1, 0xb2, 0x06, 0x00,
      0xf0,
    ] + Bytes.new(12, 0xff_u8)
    expected_prefix = Bytes[0x31, 0x42, 0x53, 0x64, 0x31, 0x42, 0x53, 0x64, 0xa1, 0xb2, 0x31, 0x42, 0x53, 0x64, 0xa1, 0xb2]
    guard_size = 8
    guard = Bytes.new(guard_size, 0xa5_u8)
    storage = Bytes.new(guard_size + 64 + guard_size, 0xa5_u8)
    destination = storage[guard_size, 64]

    input.size.should eq(25) # Token 0x22 at offset 7 is exactly size - FAST_INPUT_MARGIN.
    expect_raises(CrystalClick::CorruptPartError, "truncated LZ4 input") do
      CrystalClick::LZ4.decode_into(input, destination, 64)
    end
    destination[0, 16].should eq(expected_prefix)
    destination[16, 48].should eq(Bytes.new(48, 0xa5_u8))
    storage[0, guard_size].should eq(guard)
    storage[guard_size + 64, guard_size].should eq(guard)
  end

  it "preserves token 0x22 invalid-distance writes and aliased distance ordering" do
    guard_size = 8
    guard = Bytes.new(guard_size, 0xa5_u8)
    input = Bytes.new(25, 0_u8)
    input[0, 3].copy_from(Bytes[0x22, 0xa1, 0xb2])
    invalid_storage = Bytes.new(guard_size + 64 + guard_size, 0xa5_u8)
    invalid_output = invalid_storage[guard_size, 64]

    expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
      CrystalClick::LZ4.decode_into(input, invalid_output, 64)
    end
    invalid_output[0, 2].should eq(Bytes[0xa1, 0xb2])
    invalid_output[2, 62].should eq(Bytes.new(62, 0xa5_u8))
    invalid_storage[0, guard_size].should eq(guard)
    invalid_storage[guard_size + 64, guard_size].should eq(guard)

    input_offset = 8
    output_offset = input_offset + 3
    aliased_storage = Bytes.new(output_offset + 32 + guard_size, 0xa5_u8)
    aliased_input = aliased_storage[input_offset, 25]
    aliased_input.fill(0_u8)
    aliased_input[0, 5].copy_from(Bytes[0x22, 0x01, 0x00, 0x09, 0x00])
    aliased_output = aliased_storage[output_offset, 32]
    original_suffix = aliased_output[8, 24].dup

    expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
      CrystalClick::LZ4.decode_into(aliased_input, aliased_output, 32)
    end
    aliased_output[0, 8].should eq(Bytes[0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
    aliased_output[8, 24].should eq(original_suffix)
    aliased_storage[0, input_offset].should eq(guard)
    aliased_storage[output_offset + 32, guard_size].should eq(guard)
  end

  it "keeps one-byte-overlapping short matches on the overlap-safe path" do
    literals = Bytes[0x13, 0x2b, 0x47, 0x5d, 0x62, 0x7e, 0x8b, 0x91, 0xa7, 0xb3, 0xc5, 0xd9, 0xe1]

    {4, 5, 6, 7}.each do |match_length|
      distance = match_length - 1
      expected = LZ4SpecFixture.expected_match(literals, distance, match_length)
      input = LZ4SpecFixture.match_block(literals, distance, match_length)

      CrystalClick::LZ4.decode(input, expected.size).should eq(expected)
    end
  end

  it "keeps an unaligned eight-byte disjoint match on the general copy path" do
    literals = Bytes[0x13, 0x2b, 0x47, 0x5d, 0x62, 0x7e, 0x8b, 0x91, 0xa7, 0xb3, 0xc5, 0xd9, 0xe1]
    match_length = 8
    distance = 8
    expected = LZ4SpecFixture.expected_match(literals, distance, match_length)
    input = LZ4SpecFixture.match_block(literals, distance, match_length)
    guard_size = 16
    guard = Bytes.new(guard_size, 0xee_u8)
    storage = Bytes.new(expected.size + (guard_size * 2), 0xee_u8)
    destination = storage[guard_size, expected.size]

    result = CrystalClick::LZ4.decode_into(input, destination, expected.size)

    result.should eq(expected)
    storage[0, guard_size].should eq(guard)
    storage[guard_size + expected.size, guard_size].should eq(guard)
  end

  it "preserves periodic matches below, at, and above word and block width boundaries" do
    {7, 8, 9, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129}.each do |distance|
      seed = Bytes.new(distance) { |index| (33 + index).to_u8 }
      {distance - 1, distance, distance + 5}.each do |match_length|
        expected = LZ4SpecFixture.expected_periodic(seed, match_length)
        input = LZ4SpecFixture.match_block(seed, distance, match_length)
        CrystalClick::LZ4.decode(input, expected.size).should eq(expected)
      end
    end
  end

  it "decodes extended lengths across multiple copy blocks and a trailing literal sequence" do
    seed = Bytes[0x61, 0x62, 0x63]
    tail = Bytes[0x58, 0x59, 0x5a]
    match_length = 521
    expected = LZ4SpecFixture.expected_periodic(seed, match_length, tail)
    input = LZ4SpecFixture.match_block(seed, 3, match_length, tail)

    CrystalClick::LZ4.decode(input, expected.size).should eq(expected)
  end

  it "writes only the exact destination sub-slice" do
    seed = Bytes[0x61, 0x62, 0x63]
    match_length = 79
    expected = LZ4SpecFixture.expected_periodic(seed, match_length)
    input = LZ4SpecFixture.match_block(seed, 3, match_length)
    storage = Bytes.new(expected.size + 2, 0xee_u8)
    destination = storage[1, expected.size]

    result = CrystalClick::LZ4.decode_into(input, destination, expected.size)

    result.size.should eq(expected.size)
    result.should eq(expected)
    storage[0].should eq(0xee_u8)
    storage[-1].should eq(0xee_u8)
  end

  it "rejects literal and match output overruns before copying the overrun" do
    storage = Bytes.new(3, 0xa5_u8)
    expect_raises(CrystalClick::CorruptPartError) do
      CrystalClick::LZ4.decode_into(Bytes[0x20, 0x41, 0x42], storage[1, 1], 1)
    end
    storage.should eq(Bytes[0xa5, 0xa5, 0xa5])

    match_storage = Bytes.new(7, 0xa5_u8)
    expect_raises(CrystalClick::CorruptPartError) do
      CrystalClick::LZ4.decode_into(Bytes[0x10, 0x41, 0x01, 0x00], match_storage[2, 4], 4)
    end
    match_storage.should eq(Bytes[0xa5, 0xa5, 0x41, 0xa5, 0xa5, 0xa5, 0xa5])
  end

  it "rejects zero and out-of-range match distances" do
    expect_raises(CrystalClick::CorruptPartError) do
      CrystalClick::LZ4.decode(Bytes[0x10, 0x41, 0x00, 0x00], 5)
    end
    expect_raises(CrystalClick::CorruptPartError) do
      CrystalClick::LZ4.decode(Bytes[0x10, 0x41, 0x02, 0x00], 5)
    end
  end

  it "rejects truncated literals, offsets, and extended lengths" do
    {Bytes[0x20], Bytes[0x10, 0x41, 0x01], Bytes[0xf0], Bytes[0x1f, 0x41, 0x01, 0x00]}.each do |input|
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::LZ4.decode(input, 32)
      end
    end
  end

  it "rejects an output-size mismatch" do
    expect_raises(CrystalClick::CorruptPartError) do
      CrystalClick::LZ4.decode(Bytes[0x10, 0x61], 2)
    end
  end
end

describe CrystalClick::LZ4 do
  it "checks the one-literal 15-byte match against produced history, including overlaps" do
    # Four literal bytes and a four-byte match seed eight bytes of history.
    prefix = Bytes[0x40, 1, 2, 3, 4, 4, 0]
    suffix = Bytes[0xf0, 1] + Bytes.new(16) { |i| i.to_u8 }
    {1, 2, 7, 8, 9}.each do |distance|
      input = prefix + Bytes[0x1b, 42, distance.to_u8, 0] + suffix
      expected = CrystalClick::LZ4.decode(input, 40)
      target = Bytes.new(48, 0xbd_u8)
      CrystalClick::LZ4.decode_into_disjoint_padded(input, target[0, 47], 40).should eq(expected)
      target.last.should eq(0xbd_u8)
    end
    {0, 10, 257}.each do |distance|
      input = prefix + Bytes[0x1b, 42, distance.to_u8!, (distance >> 8).to_u8] + suffix
      expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
        CrystalClick::LZ4.decode_into_disjoint_padded(input, Bytes.new(47), 40)
      end
    end
  end
end
