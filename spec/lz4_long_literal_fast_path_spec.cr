require "./spec_helper"

private module LongLiteralFixture
  GUARD = 16

  # A seed run with its four-byte match, the literal run and match under
  # test, then the final literals. The tail length moves the run across the
  # input and output margins of the fast loop.
  def self.block(literals : Int32, match : Int32, distance : Int32, tail : Int32) : {Bytes, Bytes, Int32}
    io = IO::Memory.new
    expected = IO::Memory.new
    append(io, expected, Bytes.new(40) { |i| (i * 73 + 5).to_u8! }, 4, 40)
    offset = append(io, expected, Bytes.new(literals) { |i| (i * 47 + literals).to_u8! }, match, distance)
    append(io, expected, Bytes.new(tail) { |i| (i * 29 + 0x91).to_u8! }, 0, 0)
    {io.to_slice, expected.to_slice, offset}
  end

  private def self.append(io, expected, literals : Bytes, match : Int32, distance : Int32) : Int32
    match_code = match == 0 ? 0 : match - 4
    io.write_byte((({literals.size, 15}.min << 4) | {match_code, 15}.min).to_u8)
    extend_length(io, literals.size)
    io.write(literals)
    expected.write(literals)
    offset = io.pos
    return offset if match == 0
    io.write_bytes(distance.to_u16, IO::ByteFormat::LittleEndian)
    extend_length(io, match_code)
    match.times { expected.write_byte(expected.to_slice[expected.pos - distance]) }
    offset
  end

  private def self.extend_length(io, length : Int32) : Nil
    return if length < 15
    rest = length - 15
    while rest >= 255
      io.write_byte(255_u8)
      rest -= 255
    end
    io.write_byte(rest.to_u8)
  end

  # Returns the decoded copy, or nil for a rejected block. Bytes outside
  # the destination and the whole input must survive in both cases.
  def self.decode(encoded : Bytes, size : Int32) : Bytes?
    view = size + CrystalClick::LZ4::PADDING_SIZE
    storage = Bytes.new(GUARD + view + GUARD, 0xa5_u8)
    original = encoded.dup
    result = begin
      CrystalClick::LZ4.decode_into_disjoint_padded(encoded, storage[GUARD, view], size).dup
    rescue CrystalClick::CorruptPartError
      nil
    end
    storage[0, GUARD].all?(0xa5_u8).should be_true
    storage[GUARD + view, GUARD].all?(0xa5_u8).should be_true
    encoded.should eq(original)
    result
  end

  def self.exact(encoded : Bytes, size : Int32) : Bytes?
    CrystalClick::LZ4.decode(encoded, size)
  rescue CrystalClick::CorruptPartError
    nil
  end
end

describe CrystalClick::LZ4 do
  it "decodes extended literal runs at every margin and match shape" do
    {15, 16, 17, 31, 32, 33, 47, 48, 49, 64, 268, 269, 270, 271, 525}.each do |literals|
      {4, 8, 9, 16, 18, 19, 20, 34, 273, 274, 1100}.each do |match|
        {1, 2, 7, 8, 15, 16, 17, 44 + literals}.each do |distance|
          {5, 12, 13, 14, 15, 16, 17, 18, 31, 32, 33, 60}.each do |tail|
            encoded, expected, _ = LongLiteralFixture.block(literals, match, distance, tail)
            LongLiteralFixture.decode(encoded, expected.size).should eq(expected)
          end
        end
      end
    end
  end

  it "rejects distances beyond the history that ends with the literal run" do
    {15, 32, 269, 270}.each do |literals|
      encoded, expected, offset = LongLiteralFixture.block(literals, 12, 16, 60)
      {0, 45 + literals, 65535}.each do |distance|
        IO::ByteFormat::LittleEndian.encode(distance.to_u16, encoded[offset, 2])
        LongLiteralFixture.decode(encoded, expected.size).should be_nil
      end
      IO::ByteFormat::LittleEndian.encode((44 + literals).to_u16, encoded[offset, 2])
      LongLiteralFixture.decode(encoded, expected.size).should_not be_nil
    end
  end

  it "rejects every truncation and every wrong output size" do
    {15, 40, 269}.each do |literals|
      encoded, expected, _ = LongLiteralFixture.block(literals, 24, 16, 40)
      encoded.size.times { |size| LongLiteralFixture.decode(encoded[0, size].dup, expected.size).should be_nil }
      expected.size.times { |size| LongLiteralFixture.decode(encoded, size).should be_nil }
      LongLiteralFixture.decode(encoded, expected.size + 1).should be_nil
    end
  end

  it "agrees with the exact decoder on damaged blocks" do
    random = Random.new(20261229)
    accepted = rejected = 0
    20_000.times do
      encoded, expected, _ = LongLiteralFixture.block(random.rand(15..300), random.rand(4..60), random.rand(1..59), random.rand(5..60))
      random.rand(1..3).times { encoded[random.rand(encoded.size)] = random.rand(256).to_u8 }
      size = expected.size + (random.rand(4) == 0 ? random.rand(-20..20) : 0)
      result = LongLiteralFixture.decode(encoded, size)
      result.should eq(LongLiteralFixture.exact(encoded, size))
      result ? (accepted += 1) : (rejected += 1)
    end
    # Both outcomes must occur, or the comparison proves nothing.
    accepted.should be > 1000
    rejected.should be > 1000
  end
end
