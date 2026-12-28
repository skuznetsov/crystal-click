require "./spec_helper"

# Construct a standard single-segment ZSTD frame with one uncompressed block.
# The small fixture keeps the content-size field in its one-byte form.
private def full_scan_zstd_frame(raw : Bytes) : Bytes
  raise "fixture size out of range" if raw.empty? || raw.size > 255
  zstd = IO::Memory.new
  zstd.write(Bytes[0x28_u8, 0xb5_u8, 0x2f_u8, 0xfd_u8, 0x20_u8])
  zstd.write_byte(raw.size.to_u8)
  block = (raw.size << 3) | 1
  3.times { |i| zstd.write_byte(((block >> (8 * i)) & 0xff).to_u8) }
  zstd.write(raw)

  body = IO::Memory.new
  body.write_byte(CrystalClick::CompressedBlock::METHOD_ZSTD)
  body.write_bytes((9 + zstd.size).to_u32, IO::ByteFormat::LittleEndian)
  body.write_bytes(raw.size.to_u32, IO::ByteFormat::LittleEndian)
  body.write(zstd.to_slice)
  frame = IO::Memory.new
  CrystalClick::CityHashV1.hash128(body.to_slice).each do |word|
    frame.write_bytes(word, IO::ByteFormat::LittleEndian)
  end
  frame.write(body.to_slice)
  frame.to_slice
end

private def full_scan_stream_path(part : String, stream : String, extension : String) : String
  File.join(part, "#{CrystalClick::StreamName.hash(stream)}.#{extension}")
end

# Preserve all checksum metadata while replacing the raw String stream and
# its marks. The data spans marks and frames in both directions.
private def full_scan_rewrite_checksums(part : String, raw : Bytes) : Nil
  entries = CrystalClick::PartChecksums.open(part).entries
  data_name = CrystalClick::StreamName.hash("value") + ".bin"
  mark_name = CrystalClick::StreamName.hash("value") + ".mrk2"
  encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
  payload = IO::Memory.new
  encoding.write_var_uint(payload, entries.size.to_u64)
  entries.each do |name, entry|
    bytes = File.read(File.join(part, name)).to_slice
    encoding.write_var_uint(payload, name.bytesize.to_u64)
    payload.write(name.to_slice)
    encoding.write_var_uint(payload, bytes.size.to_u64)
    hash = name == data_name || name == mark_name ? CrystalClick::CityHashV1.file_hash(bytes) : entry.file_hash
    hash.each { |word| payload.write_bytes(word, IO::ByteFormat::LittleEndian) }
    if entry.compressed
      payload.write_byte(1_u8)
      encoding.write_var_uint(payload, name == data_name ? raw.size.to_u64 : entry.uncompressed_size.not_nil!)
      raw_hash = name == data_name ? CrystalClick::CityHashV1.file_hash(raw) : entry.uncompressed_hash.not_nil!
      raw_hash.each { |word| payload.write_bytes(word, IO::ByteFormat::LittleEndian) }
    else
      payload.write_byte(0_u8)
    end
  end
  output = IO::Memory.new
  output << CrystalClick::PartChecksums::CHECKSUMS_HEADER
  output.write(encoding.encode_lz4_frame(payload.to_slice))
  File.write(File.join(part, "checksums.txt"), output.to_slice)
end

private def with_full_scan_frame_part(zstd : Bool, &)
  root = File.tempname("crystal-click-full-scan-frames-")
  Dir.mkdir(root)
  begin
    part = File.join(root, "all_1_1_0")
    keys = [1_u64, 2_u64, 3_u64, 4_u64, 5_u64, 6_u64]
    values = ["ab", "cde", "fg", "hij", "k", "lmno"]
    CrystalClick::WidePartWriter.write_uint64_string_pair(part, "pk", keys.to_unsafe.to_slice(keys.size),
      "value", values.to_unsafe.to_slice(values.size), rows_per_mark: 2)
    raw = values.join.to_slice
    boundaries = [0, 3, 7, 12, 15]
    frames = (0...4).map do |i|
      chunk = raw[boundaries[i], boundaries[i + 1] - boundaries[i]]
      if zstd && i % 2 == 1
        full_scan_zstd_frame(chunk)
      else
        CrystalClick::PartWriterInfrastructure::StreamEncoding.encode_lz4_frame(chunk)
      end
    end
    offsets = [0_u64]
    frames.each { |frame| offsets << offsets.last + frame.size.to_u64 }
    File.open(full_scan_stream_path(part, "value", "bin"), "wb") { |io| frames.each { |frame| io.write(frame) } }
    File.open(full_scan_stream_path(part, "value", "mrk2"), "wb") do |io|
      # Raw row offsets 0, 5 and 10 lie in frames 0, 1 and 2.
      [{offsets[0], 0_u64, 2_u64}, {offsets[1], 2_u64, 2_u64},
       {offsets[2], 3_u64, 2_u64}, {offsets[4], 0_u64, 0_u64}].each do |record|
        [record[0], record[1], record[2]].each { |word| io.write_bytes(word, IO::ByteFormat::LittleEndian) }
      end
    end
    full_scan_rewrite_checksums(part, raw)
    yield part, values
  ensure
    FileUtils.rm_rf(root)
  end
end

# The public typed factory uses the default checksum policy. Exercise the
# existing checked decoder without widening its production API.
class CrystalClick::WidePart
  def self.full_scan_spec_checked_string(path : String) : WidePart
    new(path, "value", :typed, verify_data_checksums: true)
  end
end

describe "full String scan frame layouts" do
  it "matches ordinary range decoding across frame boundaries and codec fallbacks" do
    [false, true].each do |zstd|
      with_full_scan_frame_part(zstd) do |part, expected|
        reader = CrystalClick::WidePart.open_typed(part, "value")
        checked = CrystalClick::WidePart.full_scan_spec_checked_string(part)
        [reader, checked].each do |source|
          reference = (0...source.mark_count).flat_map { |mark| source.read_string_mark_range("value", mark, 1) }
          actual = [] of String
          source.each_sized_string_mark("value", 1024) { |values, _mark| actual.concat(values) }
          reference.should eq(expected)
          actual.should eq(reference)
        end
        table = CrystalClick::WidePartTable.open_selected_typed([part], ["pk", "value"])
        actual = [] of String
        table.scan_typed(batch_rows: 1) { |batch| actual.concat(batch.strings_for("value").to_a) }
        actual.should eq(expected)
      end
    end
  end

  it "checks retained frame checksums before reusing decoded bytes" do
    with_full_scan_frame_part(false) do |part, _values|
      reader = CrystalClick::WidePart.full_scan_spec_checked_string(part)
      data_path = full_scan_stream_path(part, "value", "bin")
      frames = File.read(data_path).to_slice
      second_offset = CrystalClick::CompressedBlock::CHECKSUM_SIZE +
                      IO::ByteFormat::LittleEndian.decode(UInt32, frames[17, 4]).to_i
      visited = [] of Int32
      expect_raises(CrystalClick::CorruptPartError, /checksum/) do
        reader.each_sized_string_mark("value", 1024) do |_values, mark|
          visited << mark
          if mark == 0
            File.open(data_path, "r+b") do |io|
              io.seek(second_offset.to_i64)
              io.write_byte(frames[second_offset] ^ 1_u8)
            end
          end
        end
      end
      visited.should eq([0])
    end
  end

  it "rejects an over-budget mark before exposing any values" do
    with_full_scan_frame_part(false) do |part, _values|
      reader = CrystalClick::WidePart.open_typed(part, "value")
      visited = [] of Int32
      expect_raises(CrystalClick::CorruptPartError, /materialization limit/) do
        reader.each_sized_string_mark("value", 4) { |_values, mark| visited << mark }
      end
      visited.should be_empty
    end
  end
end
