require "./spec_helper"

private WDS_KEYS    = [11_u64, 12_u64, 13_u64, 14_u64, UInt64::MAX]
private WDS_STRINGS = ["", "a\0b", "é", "next", "tail"]
private alias WDS_Encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding

private def wds_write_u64(bytes : Bytes, offset : Int, value : UInt64) : Nil
  8.times { |index| bytes[offset + index] = ((value >> (index * 8)) & 0xff_u64).to_u8 }
end

private def wds_u64_bytes(values : Array(UInt64)) : Bytes
  bytes = Bytes.new(values.size * 8, 0_u8)
  values.each_with_index { |value, index| wds_write_u64(bytes, index * 8, value) }
  bytes
end

private def wds_write_mark(bytes : Bytes, index : Int, compressed_offset : UInt64, decompressed_offset : UInt64, rows : UInt64) : Nil
  offset = index * CrystalClick::WidePart::MARK_SIZE
  wds_write_u64(bytes, offset, compressed_offset)
  wds_write_u64(bytes, offset + 8, decompressed_offset)
  wds_write_u64(bytes, offset + 16, rows)
end

private def wds_refresh_checksums(part : String, stream : String, raw : Bytes) : Nil
  entries = CrystalClick::PartChecksums.open(part).entries
  data_name = CrystalClick::StreamName.hash(stream) + ".bin"
  mark_name = CrystalClick::StreamName.hash(stream) + ".mrk2"
  encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
  payload = IO::Memory.new
  encoding.write_var_uint(payload, entries.size.to_u64)
  entries.keys.sort.each do |name|
    entry = entries[name]
    bytes = File.read(File.join(part, name)).to_slice
    changed = name == data_name || name == mark_name
    encoding.write_var_uint(payload, name.bytesize.to_u64)
    payload.write(name.to_slice)
    encoding.write_var_uint(payload, bytes.size.to_u64)
    (changed ? CrystalClick::CityHashV1.file_hash(bytes) : entry.file_hash).each do |word|
      payload.write_bytes(word, IO::ByteFormat::LittleEndian)
    end
    if entry.compressed
      payload.write_byte(1_u8)
      encoding.write_var_uint(payload, name == data_name ? raw.size.to_u64 : entry.uncompressed_size.not_nil!)
      raw_hash = name == data_name ? CrystalClick::CityHashV1.file_hash(raw) : entry.uncompressed_hash.not_nil!
      raw_hash.each { |word| payload.write_bytes(word, IO::ByteFormat::LittleEndian) }
    else
      payload.write_byte(0_u8)
    end
  end
  checksums = IO::Memory.new
  checksums << CrystalClick::PartChecksums::CHECKSUMS_HEADER
  checksums.write(encoding.encode_lz4_frame(payload.to_slice))
  File.write(File.join(part, "checksums.txt"), checksums.to_slice)
end

private def with_wds_partial_numeric_part(&)
  root = File.tempname("crystal-click-wide-direct-scan-")
  begin
    Dir.mkdir(root)
    part = File.join(root, "all_1_1_0")
    CrystalClick::WidePartWriter.write_uint64_string_pair(
      part,
      "pk",
      WDS_KEYS.to_unsafe.to_slice(WDS_KEYS.size),
      "value",
      WDS_STRINGS.to_unsafe.to_slice(WDS_STRINGS.size),
      rows_per_mark: 3,
    )

    # The three-row first mark ends eight bytes into frame 2. Both mark ranges
    # therefore have to copy a partial frame through private decode storage.
    raw = wds_u64_bytes(WDS_KEYS)
    frame1 = CrystalClick::PartWriterInfrastructure::StreamEncoding.encode_lz4_frame(raw[0, 16])
    frame2 = CrystalClick::PartWriterInfrastructure::StreamEncoding.encode_lz4_frame(raw[16, 24])
    frame2_offset = frame1.size.to_u64
    File.write(File.join(part, CrystalClick::StreamName.hash("pk") + ".bin"), frame1 + frame2)

    marks = Bytes.new(CrystalClick::WidePart::MARK_SIZE * 3, 0_u8)
    wds_write_mark(marks, 0, 0_u64, 0_u64, 3_u64)
    wds_write_mark(marks, 1, frame2_offset, 8_u64, 2_u64)
    wds_write_mark(marks, 2, (frame1.size + frame2.size).to_u64, 0_u64, 0_u64)
    File.write(File.join(part, CrystalClick::StreamName.hash("pk") + ".mrk2"), marks)
    wds_refresh_checksums(part, "pk", raw)
    yield part, frame2_offset
  ensure
    FileUtils.rm_rf(root)
  end
end

describe "direct Wide UInt64 and String scans" do
  it "keeps owned T64 and T64+LZ4 outputs stable across workspace reuse" do
    t64_raw = Bytes.new(512, 7_u8)
    t64_encoded = WDS_Encoding.encode_wide_words(t64_raw, WDS_Encoding::LZ4Workspace.new, keys: true)
    t64_encoded[CrystalClick::CompressedBlock::CHECKSUM_SIZE].should eq(CrystalClick::CompressedBlock::METHOD_T64)

    chain_raw = Bytes.new(8192 * 8, 0_u8)
    8192.times { |index| wds_write_u64(chain_raw, index * 8, index.to_u64) }
    chain_encoded = WDS_Encoding.encode_wide_words(chain_raw, WDS_Encoding::LZ4Workspace.new, keys: true)
    chain_encoded[CrystalClick::CompressedBlock::CHECKSUM_SIZE].should eq(CrystalClick::CompressedBlock::METHOD_MULTIPLE)

    workspace = CrystalClick::CompressedBlock::DecodeWorkspace.new
    first = workspace.decode_owned(t64_encoded, 65536_i64, 65536_i64)
    t64_encoded[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE] ^= 0xff_u8

    second = workspace.decode_owned(chain_encoded, 65536_i64, 65536_i64)
    chain_encoded[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE] ^= 0xff_u8

    third_encoded = WDS_Encoding.encode_wide_words(t64_raw, WDS_Encoding::LZ4Workspace.new, keys: true)
    third = workspace.decode_owned(third_encoded, 65536_i64, 65536_i64)

    fourth_raw = Bytes.new(32768) { |index| ((index * 131 + 29) & 0xff).to_u8 }
    fourth_encoded = WDS_Encoding.encode_lz4_frame(fourth_raw)
    fourth = CrystalClick::CompressedBlock.decode_frame_into(fourth_encoded, 0_i64, workspace, 65536_i64, 65536_i64)
    GC.collect

    first.output.should eq(t64_raw)
    second.output.should eq(chain_raw)
    third.output.should eq(t64_raw)
    fourth.output.should eq(fourth_raw)
  end

  it "fills callback columns across partial numeric frames and keeps escaped windows owned" do
    with_wds_partial_numeric_part do |part, _boundary|
      table = CrystalClick::WidePartTable.open_selected_typed([part], ["pk", "value"])
      positions = [] of {Int32, UInt64, UInt64, UInt64, UInt64}
      observed_keys = [] of UInt64
      observed_strings = [] of String
      first_batch : CrystalClick::WidePartTableBatch? = nil
      first_keys : Slice(UInt64)? = nil
      first_strings : Slice(String)? = nil
      first_view : CrystalClick::WideStringView? = nil

      table.scan_typed(batch_rows: 2) do |batch|
        keys = batch.values_for("pk", UInt64)
        strings = batch.strings_for("value")
        view = batch.string_view_for("value")
        keys.size.should eq(strings.size)
        view.size.should eq(keys.size)
        positions << {batch.mark_index, batch.mark_row_offset, batch.part_row_offset,
                      batch.source_row_offset, batch.row_count.not_nil!}
        observed_keys.concat(keys.to_a)
        observed_strings.concat(strings.to_a)
        unless first_batch
          first_batch = batch
          first_keys = keys
          first_strings = strings
          first_view = view
        end
      end

      positions.should eq([
        {0, 0_u64, 0_u64, 0_u64, 2_u64},
        {0, 2_u64, 2_u64, 2_u64, 1_u64},
        {1, 0_u64, 3_u64, 3_u64, 2_u64},
      ])
      observed_keys.should eq(WDS_KEYS)
      observed_strings.should eq(WDS_STRINGS)

      GC.collect
      escaped_batch = first_batch.not_nil!
      escaped_batch.values_for("pk", UInt64).to_a.should eq(WDS_KEYS[0, 2])
      escaped_batch.strings_for("value").to_a.should eq(WDS_STRINGS[0, 2])
      first_keys.not_nil!.to_a.should eq(WDS_KEYS[0, 2])
      first_strings.not_nil!.to_a.should eq(WDS_STRINGS[0, 2])
      first_view.not_nil!.map(&.to_s).should eq(WDS_STRINGS[0, 2])

      # Materialized Strings are owned copies; edits cannot alter the escaped
      # read-only view backed by the packed mark payload.
      first_strings.not_nil![0] = "changed"
      first_view.not_nil![0].to_s.should eq(WDS_STRINGS[0])
    end
  end

  it "rejects an unsupported replacement of a cached partial frame after the valid prefix" do
    with_wds_partial_numeric_part do |part, boundary|
      table = CrystalClick::WidePartTable.open_selected_typed([part], ["pk", "value"])
      data_path = File.join(part, CrystalClick::StreamName.hash("pk") + ".bin")
      delivered = [] of UInt64
      escaped_keys : Slice(UInt64)? = nil
      escaped_view : CrystalClick::WideStringView? = nil

      error = expect_raises(CrystalClick::UnsupportedFormatError) do
        table.scan_typed(batch_rows: 2) do |batch|
          keys = batch.values_for("pk", UInt64)
          delivered.concat(keys.to_a)
          unless escaped_keys
            escaped_keys = keys
            escaped_view = batch.string_view_for("value")
            # Frame 2 was decoded as the first mark's tail and will be read
            # again from offset 8 for the second mark.
            File.open(data_path, "r+b") do |io|
              io.seek(boundary.to_i64 + CrystalClick::CompressedBlock::CHECKSUM_SIZE)
              byte = io.read_byte || raise "missing frame method byte"
              io.seek(boundary.to_i64 + CrystalClick::CompressedBlock::CHECKSUM_SIZE)
              io.write_byte(byte ^ 0xff_u8)
            end
          end
        end
      end
      error.message.not_nil!.should contain("unsupported")
      delivered.should eq(WDS_KEYS[0, 3])
      escaped_keys.not_nil!.to_a.should eq(WDS_KEYS[0, 2])
      escaped_view.not_nil!.map(&.to_s).should eq(WDS_STRINGS[0, 2])
    end
  end
end

describe "writable WidePart key windows" do
  it "keeps transferred key frames private across batches, marks, rescans and GC" do
    root = File.tempname("crystal-click-direct-key-owner-")
    begin
      table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
      keys = Slice(UInt64).new(8192 * 3) { |i| i.to_u64 }
      table.insert(keys, Slice(String).new(keys.size, "payload"), rows_per_mark: 8192)
      reader = CrystalClick::WidePartTable.open_selected_typed(table.part_paths, ["pk", "v"])
      escaped = [] of Slice(UInt64)
      reader.scan_typed(batch_rows: 4096) do |batch|
        window = batch.values_for("pk", UInt64)
        window.should eq(keys[escaped.size * 4096, 4096])
        window[0] = UInt64::MAX - escaped.size
        escaped << window
      end
      escaped.size.should eq(6)
      reader.scan_typed(batch_rows: 2048) do |batch|
        batch.values_for("pk", UInt64).should eq(keys[batch.part_row_offset.to_i, 2048])
      end
      GC.collect
      escaped.each_with_index do |window, i|
        window[0].should eq(UInt64::MAX - i)
        window[1..].should eq(keys[i * 4096 + 1, 4095])
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
