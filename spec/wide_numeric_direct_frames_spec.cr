require "./spec_helper"

private DIRECT_FRAME_VALUES = [0x10203040_u32, 0xaabbccdd_u32, 0x01020304_u32, UInt32::MAX, 7_u32]

# A literal-only LZ4 frame keeps the frame boundaries independent of the
# writer's choice of compression and mark boundaries.
private def numeric_direct_frame(values : Array(UInt32), invalid : Bool = false) : Bytes
  raw = IO::Memory.new
  values.each { |value| raw.write_bytes(value, IO::ByteFormat::LittleEndian) }
  payload = IO::Memory.new
  payload.write_byte(CrystalClick::CompressedBlock::METHOD_LZ4)
  payload.write_bytes((10 + raw.size).to_u32, IO::ByteFormat::LittleEndian)
  payload.write_bytes(raw.size.to_u32, IO::ByteFormat::LittleEndian)
  if invalid
    # The first match has distance zero. The frame checksum is still valid.
    payload.write(Bytes.new(raw.size + 1, 0_u8))
  else
    payload.write_byte((raw.size << 4).to_u8)
    payload.write(raw.to_slice)
  end
  frame = IO::Memory.new
  CrystalClick::CityHashV1.hash128(payload.to_slice).each do |word|
    frame.write_bytes(word, IO::ByteFormat::LittleEndian)
  end
  frame.write(payload.to_slice)
  frame.to_slice
end

private def with_numeric_direct_frames(&)
  root = File.tempname("crystal-click-direct-frames-")
  Dir.mkdir(root)
  begin
    part = File.join(root, "part")
    keys = [1_u64, 2_u64, 3_u64, 4_u64, 5_u64]
    CrystalClick::WidePartWriter.write_uint64_typed_pair(
      part, "pk", keys.to_unsafe.to_slice(keys.size),
      "value", DIRECT_FRAME_VALUES.to_unsafe.to_slice(DIRECT_FRAME_VALUES.size),
      rows_per_mark: 1
    )
    frames = [
      numeric_direct_frame(DIRECT_FRAME_VALUES[0, 2]),
      numeric_direct_frame(DIRECT_FRAME_VALUES[2, 1]),
      numeric_direct_frame(DIRECT_FRAME_VALUES[3, 2]),
    ]
    base = CrystalClick::StreamName.hash("value")
    data_path = File.join(part, "#{base}.bin")
    marks_path = File.join(part, "#{base}.mrk2")
    File.open(data_path, "wb") { |io| frames.each { |frame| io.write(frame) } }
    second = frames[0].size.to_u64
    third = second + frames[1].size.to_u64
    eof = third + frames[2].size.to_u64
    # Five one-row marks, spanning two, one, and two rows per frame.
    positions = [
      {0_u64, 0_u64}, {0_u64, 4_u64}, {second, 0_u64},
      {third, 0_u64}, {third, 4_u64},
    ]
    File.open(marks_path, "wb") do |io|
      positions.each do |compressed, decompressed|
        io.write_bytes(compressed, IO::ByteFormat::LittleEndian)
        io.write_bytes(decompressed, IO::ByteFormat::LittleEndian)
        io.write_bytes(1_u64, IO::ByteFormat::LittleEndian)
      end
      io.write_bytes(eof, IO::ByteFormat::LittleEndian)
      io.write_bytes(0_u64, IO::ByteFormat::LittleEndian)
      io.write_bytes(0_u64, IO::ByteFormat::LittleEndian)
    end
    yield part, data_path, marks_path, frames
  ensure
    FileUtils.rm_rf(root)
  end
end

# Substitute an owned image in one reader after admission. This exercises
# the frame checks independently of the earlier filesystem guard, without
# a writer racing a live mapping.
class CrystalClick::WideScanImage
  property spec_numeric_input : Bytes?

  def bytes_for(path : String) : Bytes
    @spec_numeric_input || previous_def(path)
  end
end

class CrystalClick::WidePart::ReusableNumericReader
  def spec_numeric_input=(bytes : Bytes)
    @image.spec_numeric_input = bytes
  end
end

class CrystalClick::WidePart
  def self.spec_reuse_frames
    ReuseFrames.new
  end
end

describe "Retained Wide numeric frames" do
  it "rejects a checksum-valid substitution in the last of four warmed literal frames" do
    path = File.tempname("wide-four-literals-")
    other = File.tempname("wide-four-replacement-")
    begin
      keys = Slice(UInt64).new(32768) { |i| i.to_u64 }
      values = Slice(UInt32).new(keys.size, 42_u32)
      CrystalClick::WidePartWriter.write_uint64_typed_pair(path, "pk", keys, "v", values, rows_per_mark: 8192)
      changed = keys.dup
      changed[-1] += 1_u64
      CrystalClick::WidePartWriter.write_uint64_typed_pair(other, "pk", changed, "v", values, rows_per_mark: 8192)
      filename = CrystalClick::StreamName.hash("pk") + ".bin"
      image = File.read(File.join(other, filename)).to_slice.dup
      image.size.should be > 128 * 1024
      image.size.should eq(File.size(File.join(path, filename)))
      CrystalClick::WidePart.open_reusable_numeric(path, "pk") do |reader|
        dst = Slice(UInt64).new(keys.size)
        4.times do
          reader.read_numeric_mark_range_into("pk", 0, 4, dst)
          dst.should eq(keys)
          dst.fill(UInt64::MAX)
        end
        reader.spec_numeric_input = image
        expect_raises(CrystalClick::CorruptPartError, /frame changed/) do
          reader.read_numeric_mark_range_into("pk", 3, 1, dst[0, 8192])
        end
        dst.all?(&.==(UInt64::MAX)).should be_true
        expect_raises(CrystalClick::CorruptPartError, /invalid/) { reader.mark_count }
      end
    ensure
      FileUtils.rm_rf(path)
      FileUtils.rm_rf(other)
    end
  end

  it "checks the private snapshot before admission and every byte on a shared hit" do
    frames = CrystalClick::WidePart.spec_reuse_frames
    frames.admitting = true
    data = numeric_direct_frame(DIRECT_FRAME_VALUES[0, 2])
    decoded = data[-8, 8].dup
    frame = CrystalClick::CompressedBlock::Frame.new(data.size.to_i64, decoded)
    expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
      frames.remember(data, 0_i64, frame) do |copy|
        copy.to_unsafe.should_not eq(data.to_unsafe)
        copy.should eq(data)
        false
      end
    end
    frames.lookup(data, 0_i64) { fail "failed admission retained a frame" }.should be_nil
    frames.remember(data, 0_i64, frame) { true }
    decoded.fill(0_u8)
    expected = data[-8, 8].dup
    hit = frames.lookup(data, 0_i64) { fail "unchanged frame rehashed" }.not_nil!
    hit.output.should eq(expected)
    data.size.times do |i|
      data[i] ^= 1_u8
      expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
        frames.lookup(data, 0_i64) { false }
      end
      data[i] ^= 1_u8
    end
    (0...data.size).each do |size|
      expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
        frames.lookup(data[0, size], 0_i64) { false }
      end
    end
    hit.output.should eq(expected)
  end

  it "charges shared bytes only once and declines a frame beyond either byte limit" do
    # Four equal suffixes fill exactly one budget. The fifth still fits the other.
    [{32768, 65536}, {256, 262144}].each do |prefix, decoded|
      frames = CrystalClick::WidePart.spec_reuse_frames
      frames.admitting = true
      size = prefix + decoded
      data = Bytes.new(5 * size, 3_u8)
      output = Bytes.new(decoded, 3_u8)
      5.times do |i|
        offset = i.to_i64 * size
        frame = CrystalClick::CompressedBlock::Frame.new(offset + size, output)
        frames.remember(data, offset, frame) do
          i.should be < 4
          true
        end
      end
      output.fill(7_u8)
      4.times do |i|
        frames.lookup(data, i.to_i64 * size) { fail "unexpected mismatch" }.not_nil!.output.should eq(Bytes.new(decoded, 3_u8))
      end
      frames.lookup(data, 4_i64 * size) { fail "unexpected mismatch" }.should be_nil
    end
  end

  it "retains separate output if even one byte of the suffix differs" do
    frames = CrystalClick::WidePart.spec_reuse_frames
    frames.admitting = true
    data = Bytes.new(70_000, 3_u8)
    output = Bytes.new(65_536, 3_u8)
    output[0] = 4_u8
    frames.remember(data, 0_i64, CrystalClick::CompressedBlock::Frame.new(data.size.to_i64, output)) { true }
    expected = output.dup
    output.fill(8_u8)
    frames.lookup(data, 0_i64) { fail "unexpected mismatch" }.not_nil!.output.should eq(expected)
  end

  it "stops admitting at each independent storage limit and keeps earlier frames intact" do
    # Fill each budget exactly, then offer one more frame that fits the other two.
    [{32, 32, 8}, {2, 65536, 8}, {2, 32, 524288}].each do |count, encoded, decoded|
      frames = CrystalClick::WidePart.spec_reuse_frames
      data = Bytes.new((count + 1) * encoded, 3_u8)
      output = Bytes.new(decoded, 7_u8)
      first = CrystalClick::CompressedBlock::Frame.new(encoded.to_i64, output)
      frames.remember(data, 0_i64, first) { true }
      frames.lookup(data, 0_i64) { true }.should be_nil
      frames.admitting = true
      (count + 1).times do |i|
        offset = i.to_i64 * encoded
        frames.remember(data, offset, CrystalClick::CompressedBlock::Frame.new(offset + encoded, output)) { true }
      end
      frames.lookup(data, count.to_i64 * encoded) { true }.should be_nil
      output.fill(99_u8)
      count.times do |i|
        frames.lookup(data, i.to_i64 * encoded) { fail "unchanged frame" }.not_nil!.output.should eq(Bytes.new(decoded, 7_u8))
      end
      data[0] ^= 1_u8
      expect_raises(CrystalClick::CorruptPartError, /frame changed/) { frames.lookup(data, 0_i64) { true } }
    end
  end

  it "checks the live bytes and rejects even a valid different frame after warmup" do
    with_numeric_direct_frames do |part, data_path, _, frames|
      {false, true}.each do |valid|
        CrystalClick::WidePart.open_reusable_numeric(part, "value") do |reader|
          dst = Slice(UInt32).new(5)
          4.times do
            dst.fill(999_u32)
            reader.read_numeric_mark_range_into("value", 0, 5, dst)
            dst.to_a.should eq(DIRECT_FRAME_VALUES)
          end
          reader.read_numeric_mark_range("value", 1, 3, UInt32).should eq(DIRECT_FRAME_VALUES[1, 3])
          image = File.read(data_path).to_slice.dup
          replacement = numeric_direct_frame([123_u32, 456_u32])
          replacement.size.should eq(frames.first.size)
          replacement.copy_to(image)
          image[0] ^= 1_u8 unless valid
          reader.spec_numeric_input = image
          dst.fill(999_u32)
          message = valid ? /frame changed/ : /checksum mismatch/
          expect_raises(CrystalClick::CorruptPartError, message) do
            reader.read_numeric_mark_range_into("value", 0, 5, dst)
          end
          dst.to_a.should eq(Array.new(5, 999_u32))
          expect_raises(CrystalClick::CorruptPartError, /invalid/) { reader.mark_count }
        end
      end
    end
  end
end

describe "Wide numeric frame destinations" do
  it "preserves checked ZSTD and MULTIPLE results on complete and bounded ranges" do
    {"wide_u64_zstd_cmrk2", "wide_u64_delta_zstd"}.each do |fixture|
      part = File.expand_path("../test/fixtures/public/#{fixture}/part", __DIR__)
      reader = CrystalClick::WidePart.open(part, "value", verify_data_checksums: true)
      expected = reader.read_uint64("value")
      full = reader.read_numeric_mark_range("value", 0, reader.mark_count, UInt64)
      full.should eq(expected)
      values = Slice(UInt64).new(expected.size)
      reader.read_numeric_mark_range_into("value", 0, reader.mark_count, values)
      values.to_a.should eq(expected)
      first_rows = reader.mark_row_counts[0].to_i
      second_rows = reader.mark_row_counts[1].to_i
      reader.read_numeric_mark_range("value", 1, 1, UInt64).should eq(expected[first_rows, second_rows])
      full.should eq(expected)
    end
  end

  it "reads whole frames and ranges with partial edges around a complete frame" do
    with_numeric_direct_frames do |part, _, _, _|
      reader = CrystalClick::WidePart.open_primitive_numeric_columns(part, ["value"], verify_data_checksums: true).not_nil!.first
      full = reader.read_numeric_mark_range("value", 0, 5, UInt32)
      full.should eq(DIRECT_FRAME_VALUES)
      # Partial first frame, complete middle frame, partial last frame.
      middle = reader.read_numeric_mark_range("value", 1, 3, UInt32)
      middle.should eq(DIRECT_FRAME_VALUES[1, 3])
      values = Slice(UInt32).new(7, 99_u32)
      5.times do |first|
        (1..(5 - first)).each do |count|
          values.fill(99_u32)
          reader.read_numeric_mark_range_into("value", first, count, values[1, count])
          values.to_a.should eq([99_u32] + DIRECT_FRAME_VALUES[first, count] + [99_u32] * (6 - count))
        end
      end
      reader.read_numeric_mark_range("value", 2, 1, UInt32).should eq(DIRECT_FRAME_VALUES[2, 1])
      reader.read_numeric_mark_range("value", 3, 2, UInt32).should eq(DIRECT_FRAME_VALUES[3, 2])
      reader.read_numeric_mark_range("value", 4, 1, UInt32).should eq(DIRECT_FRAME_VALUES[4, 1])
      full[0] = 99_u32
      reader.read_numeric_mark_range("value", 0, 5, UInt32).should eq(DIRECT_FRAME_VALUES)
      full.should eq([99_u32] + DIRECT_FRAME_VALUES[1, 4])
      middle.should eq(DIRECT_FRAME_VALUES[1, 3])
    end
  end

  it "rejects late checksum and repaired-checksum LZ4 corruption without changing earlier results" do
    with_numeric_direct_frames do |part, data_path, _, frames|
      reader = CrystalClick::WidePart.open_primitive_numeric_columns(part, ["value"], verify_data_checksums: true).not_nil!.first
      saved = reader.read_numeric_mark_range("value", 0, 5, UInt32)
      last_offset = frames[0].size + frames[1].size
      broken_checksum = frames[2].dup
      broken_checksum[0] ^= 1_u8
      invalid_lz4 = numeric_direct_frame(DIRECT_FRAME_VALUES[3, 2], invalid: true)
      invalid_lz4.size.should eq(frames[2].size)
      [broken_checksum, invalid_lz4].each do |bad_frame|
        File.open(data_path, "r+b") do |io|
          io.seek(last_offset)
          io.write(bad_frame)
        end
        expect_raises(CrystalClick::CorruptPartError) do
          reader.read_numeric_mark_range("value", 0, 5, UInt32)
        end
        values = Slice(UInt32).new(7, 99_u32)
        expect_raises(CrystalClick::CorruptPartError) do
          reader.read_numeric_mark_range_into("value", 0, 5, values[1, 5])
        end
        values.first.should eq(99_u32)
        values.last.should eq(99_u32)
        reader.read_numeric_mark_range("value", 0, 1, UInt32).should eq(DIRECT_FRAME_VALUES[0, 1])
        saved.should eq(DIRECT_FRAME_VALUES)
      end
      File.open(data_path, "r+b") do |io|
        io.seek(last_offset)
        io.write(frames[2])
      end
      reader.read_numeric_mark_range("value", 0, 5, UInt32).should eq(DIRECT_FRAME_VALUES)
    end
  end

  it "rejects a nonzero EOF sentinel offset and truncated marks" do
    with_numeric_direct_frames do |part, _, marks_path, _|
      marks = writable_file_bytes(marks_path)
      bad = marks.dup
      bad[bad.size - 16] = 4_u8
      File.write(marks_path, bad)
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::WidePart.open_primitive_numeric_columns(part, ["value"], verify_data_checksums: true)
      end
      File.write(marks_path, marks[0, marks.size - 1])
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::WidePart.open_primitive_numeric_columns(part, ["value"], verify_data_checksums: true)
      end
    end
  end
end
