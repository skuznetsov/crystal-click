require "./spec_helper"

private module ShortMatchFixture
  # A literal seed and its four-byte match, followed by a zero-literal
  # match and a long final literal. Both the input and output fast margins
  # are present at the second token.
  def self.block(distance : Int32, match_size : Int32) : {Bytes, Bytes}
    seed = Bytes.new(32) { |i| (i * 7 + 3).to_u8 }
    tail = Bytes.new(40) { |i| (i + 0x80).to_u8 }
    encoded = Bytes[0xf0, 17] + seed + Bytes[32, 0, (match_size - 4).to_u8,
      (distance & 255).to_u8, (distance >> 8).to_u8, 0xf0, 25] + tail
    expected = Bytes.new(seed.size + 4 + match_size + tail.size)
    expected[0, seed.size].copy_from(seed)
    4.times { |i| expected[seed.size + i] = expected[i] }
    start = seed.size + 4
    match_size.times { |i| expected[start + i] = expected[start + i - distance] }
    expected[start + match_size, tail.size].copy_from(tail)
    {encoded, expected}
  end
end

describe CrystalClick::LZ4 do
  it "decodes short matches at every overlapping and disjoint distance" do
    (1..36).each do |distance|
      (4..18).each do |length|
        encoded, expected = ShortMatchFixture.block(distance, length)
        storage = Bytes.new(expected.size + 9, 0xa5_u8)
        decoded = CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, expected.size + 7], expected.size)
        decoded.should eq(expected)
        storage[0].should eq(0xa5_u8)
        storage[-1].should eq(0xa5_u8)
        CrystalClick::LZ4.decode(encoded, expected.size).should eq(expected)
      end
    end
  end

  it "rejects invalid short match distances and truncated input without crossing guards" do
    {0, 37, 255, 256, 65535}.each do |distance|
      (4..18).each do |length|
        encoded, expected = ShortMatchFixture.block(1, length)
        # Header is two bytes, seed is 32 bytes, then the first offset.
        encoded[37] = (distance & 255).to_u8
        encoded[38] = (distance >> 8).to_u8
        storage = Bytes.new(expected.size + 9, 0xa5_u8)
        expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
          CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[1, expected.size + 7], expected.size)
        end
        storage[0].should eq(0xa5_u8)
        storage[-1].should eq(0xa5_u8)
      end
    end

    encoded, expected = ShortMatchFixture.block(9, 7)
    (0...encoded.size).each do |size|
      storage = Bytes.new(expected.size + 9, 0xa5_u8)
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::LZ4.decode_into_disjoint_padded(encoded[0, size], storage[1, expected.size + 7], expected.size)
      end
      storage[0].should eq(0xa5_u8)
      storage[-1].should eq(0xa5_u8)
    end
  end
end
