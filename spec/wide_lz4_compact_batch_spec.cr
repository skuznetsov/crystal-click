require "./spec_helper"

private alias CompactEncoding = CrystalClick::PartWriterInfrastructure::StreamEncoding

class CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace
  def spec_position_bytes
    @positions.try { |a| a.size * sizeof(Int32) } || 0
  end
end

private def compact_input(n)
  raw = Bytes.new(n)
  Random.new(41279).random_bytes(raw)
  raw[0, 512].copy_to(raw[1024, 512])
  raw
end

describe "Wide LZ4 compact positions" do
  it "allocates half the position storage through 32 KiB and widens above it" do
    ws = CompactEncoding::LZ4Workspace.new
    {4096, 32_767, 32_768, 32_769, 32_768}.each_with_index do |n, i|
      raw = compact_input(n)
      original = raw.dup
      frame = CompactEncoding.encode_lz4_record_frame(raw, ws)
      CrystalClick::CompressedBlock.decode_all(frame).should eq(original)
      raw.should eq(original)
      ws.spec_position_bytes.should eq(i < 3 ? 32_768 : 65_536)
    end
  end
end

class CrystalClick::PartWriterInfrastructure::StreamEncoding
  def self.spec_short_match(raw, table, position, limit)
    find_short_match(raw, table, position, limit)
  end
end

# Encode each expected slot from the five bytes alone. A hit must leave
# *every* later slot untouched, even if its lane shares the same bucket.
private def compact_insert(raw, table : Slice(T), position) forall T
  value = 0_u64
  5.times { |i| value |= raw[position + i].to_u64 << (8 * i) }
  mixed = (value << 24) &* 11_400_714_785_074_694_791_u64
  bucket = (mixed >> 50).to_i
  {% if T == UInt16 %}
    table[bucket] = position.to_u16
  {% else %}
    table[bucket] = position | ((mixed >> 40).to_i! & 1023) << 22
  {% end %}
end

describe "Wide LZ4 ordered candidate batches" do
  {% for width in [UInt16, Int32] %}
    it "stops on each possible first hit and keeps the exact {{width}} dictionary" do
      8.times do |lane|
        bytes = Bytes.new(65)
        Random.new(41279).random_bytes(bytes)
        raw = bytes[1..]
        raw[16 + lane, 5].copy_to(raw[0, 5])
        table = Slice({{width}}).new(1 << 14, {{width}}.new!(-1))
        compact_insert(raw, table, 0)
        expected = table.dup
        16.upto(16 + lane) { |pos| compact_insert(raw, expected, pos) }
        CompactEncoding.spec_short_match(raw, table, 16, 27).should eq({16 + lane, 0})
        table.should eq(expected)
      end
    end

    it "observes a same-bucket hit within a batch and bounds the {{width}} tail" do
      table = Slice({{width}}).new(1 << 14, {{width}}.new!(-1))
      raw = Bytes.new(32, 0x61_u8)
      expected = table.dup
      compact_insert(raw, expected, 1)
      CompactEncoding.spec_short_match(raw, table, 0, 12).should eq({1, 0})
      table.should eq(expected)

      8.times do |length|
        raw = Bytes.new(length + 7) { |i| i.to_u8 }
        table.fill({{width}}.new!(-1))
        expected = table.dup
        length.times { |pos| compact_insert(raw, expected, pos) }
        CompactEncoding.spec_short_match(raw, table, 0, length - 1).should eq({length, -1})
        table.should eq(expected)
      end
    end
  {% end %}

  it "rejects aliases before widening or clearing either half of a reused table" do
    ws = CompactEncoding::LZ4Workspace.new
    small = ws.reset_compact_positions(Bytes.empty)
    small.fill(42_u16)
    expect_raises(ArgumentError, /overlaps position/) do
      CompactEncoding.encode_lz4_size_frame(small.to_unsafe_bytes, ws)
    end
    small.all? { |x| x == 42 }.should be_true
    ws.reset_compact_positions(Bytes.empty).all? { |x| x == UInt16::MAX }.should be_true
    wide = ws.reset_positions
    wide.fill(42)
    borrowed = wide.to_unsafe.to_slice(wide.size).to_unsafe_bytes
    {0, 40_000}.each do |offset|
      expect_raises(ArgumentError, /overlaps position/) do
        ws.reset_compact_positions(borrowed[offset, 8192])
      end
      wide.all? { |x| x == 42 }.should be_true
    end
    expect_raises(ArgumentError, /oversized/) { ws.reset_compact_positions(Bytes.new(32_769)) }
    wide.all? { |x| x == 42 }.should be_true
  end
end

class CrystalClick::PartWriterInfrastructure::StreamEncoding
  def self.spec_compare_layouts(raw, workspace, planes)
    narrow = workspace.reset_compact_positions(raw)
    encoded = encode_with_table(raw, workspace, narrow, false, true, planes).dup
    wide = workspace.reset_positions(raw)
    reference = encode_with_table(raw, workspace, wide.to_unsafe.to_slice(wide.size), false, true, planes)
    encoded.should eq(reference)
    CrystalClick::CompressedBlock.decode_all(encoded).should eq(raw)
  end
end

describe "WidePart LZ4 workspace transitions" do
  it "rejects a compact source alias before another compact reset" do
    ws = CompactEncoding::LZ4Workspace.new
    table = ws.reset_compact_positions(Bytes.empty)
    table.fill(0x4242_u16)
    expect_raises(ArgumentError, /overlaps position/) do
      CompactEncoding.encode_lz4_record_frame(table.to_unsafe_bytes, ws)
    end
    table.all? { |e| e == 0x4242_u16 }.should be_true
  end

  it "returns the same bytes with either representation on read-only and unaligned inputs" do
    ws = CompactEncoding::LZ4Workspace.new
    rng = Random.new(25844)
    {128, 129, 4096, 4097, 8192, 16385, 32767, 32768}.each do |n|
      24.times do |i|
        raw = Bytes.new(n + 7)[i % 8, n]
        rng.random_bytes(raw)
        stride = 13 + 5 * i
        stride.upto(n - 1) { |k| raw[k] = raw[k - stride] if (k % 31) <= (i + 5) }
        src = Bytes.new(raw.to_unsafe, raw.size, read_only: true)
        saved = raw.dup
        CompactEncoding.spec_compare_layouts(src, ws, true)
        CompactEncoding.spec_compare_layouts(src, ws, false) if n >= 4096
        raw.should eq(saved)
      end
    end
  end
end
