require "./spec_helper"
require "digest/sha256"

private def probe_order_noise(size : Int32, seed : UInt64) : Bytes
  state = seed
  Bytes.new(size) do
    state = (state &* 6_364_136_223_846_793_005_u64) &+ 1_442_695_040_888_963_407_u64
    (state >> 56).to_u8
  end
end

private def probe_order_short_records(word_size : Int32) : Bytes
  words = probe_order_noise(128 * word_size, 0x3141_5926_5358_9793_u64)
  tails = probe_order_noise(8192 * (8 - word_size), 0x5a17_b914_3e28_6c09_u64)
  selectors = probe_order_noise(8192, 0x27c1_739d_42b8_5e06_u64)
  raw = Bytes.new(8192 * 8)
  8192.times do |i|
    word = (selectors[i].to_i & 127) * word_size
    words[word, word_size].copy_to(raw[i * 8, word_size])
    tails[i * (8 - word_size), 8 - word_size].copy_to(raw[i * 8 + word_size, 8 - word_size])
  end
  raw
end

private def probe_order_collision_words : Bytes
  a = Bytes[0xdf, 0xb6, 0x0c, 0xd1, 0xe0]
  b = Bytes[0xaa, 0xce, 0x98, 0x4c, 0xa8]
  raw = Bytes.new(4096)
  512.times do |i|
    word = case i % 7
           when 0, 2, 3, 5, 6 then a
           else                    b
           end
    offset = i * 8
    word.copy_to(raw[offset, 5])
    raw[offset + 5] = (i & 0xff).to_u8
    raw[offset + 6] = ((i >> 8) & 0xff).to_u8
    raw[offset + 7] = ((i >> 16) & 0xff).to_u8
  end
  raw
end

private def probe_order_periodic(distance : Int32) : Bytes
  raw = probe_order_noise(4096, 0x7f40_6e31_9b2a_d805_u64)
  distance.upto(raw.size - 1) { |i| raw[i] = raw[i - distance] }
  raw
end

private def probe_order_after_match : Bytes
  source = probe_order_noise(8192, 0x935a_d4e2_1807_6bc1_u64)
  raw = source.dup
  source[0, 256].copy_to(raw[1000, 256])
  source[600, 200].copy_to(raw[1300, 200])
  raw
end

private def probe_order_offset_edge(distance : Int32) : Bytes
  raw = probe_order_noise(distance + 900, 0x4d59_5df4_d0f3_3173_u64)
  # A separate aligned match enters the full sequential probe loop
  # before the far candidate reaches the 16-bit offset boundary.
  raw[256, 200].dup.copy_to(raw[512, 200])
  prefix = raw[0, 900].dup
  prefix.copy_to(raw[distance, 900])
  raw[distance + 883] ^= 0x80_u8
  raw
end

# The 16-byte record fast path must reject every vector below, leaving these
# cases on encode_matches(short_words: true). Keep this check local and clear.
private def probe_order_word_at(raw : Bytes, offset : Int32) : UInt64
  IO::ByteFormat::LittleEndian.decode(UInt64, raw[offset, 8])
end

private def probe_order_record_candidate?(raw : Bytes, distance : Int32, shift : Int32) : Bool
  position = distance + shift
  8.times do
    diff = probe_order_word_at(raw, position) ^ probe_order_word_at(raw, position - distance)
    return false if diff == 0 || diff > 0xffff_u64
    return false unless raw[position + 8, 8] == raw[position + 8 - distance, 8]
    position += 16
  end
  true
end

private def probe_order_record_path?(raw : Bytes) : Bool
  distance = 16
  while distance <= 128
    return true if probe_order_record_candidate?(raw, distance, 0)
    return true if probe_order_record_candidate?(raw, distance, 8)
    distance += 16
  end
  false
end

private def probe_order_cases : Array(Tuple(String, Bytes))
  cases = Array(Tuple(String, Bytes)).new
  cases << {"short_words_5", probe_order_short_records(5)}
  cases << {"short_words_7", probe_order_short_records(7)}
  cases << {"tagged_hash_collision", probe_order_collision_words}
  cases << {"nearby_distance_37", probe_order_periodic(37)}
  cases << {"probe_after_previous_match", probe_order_after_match}

  final_literals = Bytes.new(4096, 0x41_u8)
  probe_order_noise(13, 0xa851_7cd3_6f02_918b_u64).copy_to(final_literals[-13, 13])
  cases << {"final_literals_13", final_literals}

  unaligned_source = probe_order_short_records(6)
  backing = Bytes.new(unaligned_source.size + 3, 0xe1_u8)
  unaligned_source.copy_to(backing[3, unaligned_source.size])
  cases << {"unaligned_short_words_6", backing[3, unaligned_source.size]}

  {65_534, 65_535, 65_536}.each do |distance|
    cases << {"distance_#{distance}", probe_order_offset_edge(distance)}
  end
  cases
end

# Full frames, including the checksum, encoded by f241c86.
private def probe_order_expected : Hash(String, Tuple(Int32, String))
  {
    "short_words_5"              => {49_423, "188c0ab1ddadd60b4c752139f8ddac5965c65b337440faee5f46b8755e54a09f"},
    "short_words_7"              => {32_626, "cfd1d7a925447ba9e55b98c6ddee502f1e4bcd4cf9dce2e6b508d201db073454"},
    "tagged_hash_collision"      => {2_096, "3fed8e6e6c18be38f4ede5b9f6616fac27914cb86ae682bd28609eadec648f30"},
    "nearby_distance_37"         => {88, "11ebec828060ac8fa551c34aba3047704ad7d15e5acb3ef45c062bad10d20ba8"},
    "probe_after_previous_match" => {7_802, "480ccd6b6938236b69043b42986b69030c4182e44f71439859568016b4707e1f"},
    "final_literals_13"          => {59, "2dc918be039579682249744ff49be37b675e5514465a3f3fee37f5ede0398bbe"},
    "unaligned_short_words_6"    => {40_940, "21b278f88e14a0264dc2e5b1bb68dff10ba9e2e207e9fde4e3e46e4edd1dfd3c"},
    "distance_65534"             => {65_646, "033af39fa0103b1834758dbf490067b080c2a41f46369e8e861e6e70ccbb0582"},
    "distance_65535"             => {65_647, "62d43350ac6a9a5ab591062bfbd3390ccf421b968c29ded78270bf1176df790c"},
    "distance_65536"             => {66_330, "6f513838d17bb42596a24094a5a9936275731747e5ae26720276e778a607b48d"},
  }
end

describe "Wide LZ4 short-word probe order" do
  it "keeps exact baseline bytes across collisions, match resumes, tails and the offset cutoff" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    expected = probe_order_expected
    cases = probe_order_cases

    {cases, cases.reverse}.each do |pass|
      pass.each do |name, raw|
        probe_order_record_path?(raw).should be_false
        frame = encoding.encode_lz4_record_frame(raw, workspace)
        frame.size.should eq(expected[name][0])
        Digest::SHA256.hexdigest(frame).should eq(expected[name][1])
        CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
      end
    end
  end
end

describe "Wide LZ4 match extension boundaries" do
  it "encodes the first offset and zero or continued length exactly across both cutoffs" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    {14, 15}.each do |literals|
      {18, 19, 20, 273, 274, 275}.each do |length|
        raw = probe_order_noise(4096, 0x71ea_dd4e_7119_429a_u64)
        # Overlap at the first possible repeat, then force a mismatch.
        # A later aligned repeat also guarantees a positive stream sample.
        length.times { |i| raw[literals + i] = raw[i] }
        raw[literals + length] = raw[length] ^ 0xff_u8
        raw[1024, 256].copy_to(raw[2048, 256])
        original = raw.dup
        frame = encoding.encode_lz4_record_frame(raw, workspace)

        expected = Bytes[((literals << 4) | (length == 18 ? 14 : 15)).to_u8]
        expected += Bytes[0] if literals == 15
        expected += raw[0, literals] + Bytes[literals.to_u8, 0]
        expected += Bytes[255] if length >= 274
        expected += Bytes[((length - 19) % 255).to_u8] if length >= 19
        frame[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE, expected.size].should eq(expected)
        raw.should eq(original)
        CrystalClick::CompressedBlock.decode_all(frame).should eq(original)
      end
    end
  end
end
