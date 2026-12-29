require "./spec_helper"

private FULL_SCAN_KEYS   = [1_u64, 2_u64, 3_u64, 4_u64, 5_u64, 6_u64, 7_u64, 8_u64, 9_u64, 10_u64]
private FULL_SCAN_VALUES = ["", "a\0b", "é", "next", "\xff\0", "tail", "", "", "", "last"]

private def with_full_scan_table(&)
  root = File.tempname("crystal-click-full-scan-")
  begin
    table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "value")
    table.insert(FULL_SCAN_KEYS.to_unsafe.to_slice(FULL_SCAN_KEYS.size),
      FULL_SCAN_VALUES.to_unsafe.to_slice(FULL_SCAN_VALUES.size), rows_per_mark: 3)
    yield table, table.part_paths.first
  ensure
    FileUtils.rm_rf(root)
  end
end

private def scan_full_route(table : CrystalClick::EmbeddedMergeTreeTable | CrystalClick::WidePartTable, & : CrystalClick::WidePartTableBatch -> Nil) : Nil
  if table.is_a?(CrystalClick::EmbeddedMergeTreeTable)
    table.scan_typed(["pk", "value"], batch_rows: 2) { |batch| yield batch }
  else
    table.scan_typed(batch_rows: 2) { |batch| yield batch }
  end
end

# Each ordinary writer mark has its own frame. Change the method byte of the
# next mark without changing its size or requiring checksum verification.
private def invalidate_full_scan_frame(part : String, stream : String, mark : Int32) : Nil
  base = File.join(part, CrystalClick::StreamName.hash(stream))
  marks = File.read(base + ".mrk2").to_slice
  offset = 0_u64
  8.times { |i| offset |= marks[mark * CrystalClick::WidePart::MARK_SIZE + i].to_u64 << (8 * i) }
  File.open(base + ".bin", "r+b") do |io|
    io.seek(offset.to_i64 + CrystalClick::CompressedBlock::CHECKSUM_SIZE)
    io.write_byte(0_u8)
    io.flush
  end
end

describe "ordinary Wide full typed scans" do
  it "preserves typed values, counts and offsets over multiple marks and parts" do
    with_full_scan_table do |embedded, first|
      second_keys = [11_u64, 12_u64]
      second_values = ["", "more\0bytes"]
      embedded.insert(second_keys.to_unsafe.to_slice(second_keys.size),
        second_values.to_unsafe.to_slice(second_values.size), rows_per_mark: 3)
      direct = CrystalClick::WidePartTable.open_selected_typed(embedded.part_paths, ["pk", "value"])
      [embedded.as(CrystalClick::EmbeddedMergeTreeTable | CrystalClick::WidePartTable),
       direct.as(CrystalClick::EmbeddedMergeTreeTable | CrystalClick::WidePartTable)].each do |table|
        keys = [] of UInt64
        values = [] of String
        positions = [] of Tuple(Int32, Int32, UInt64, UInt64, UInt64, UInt64)
        # Keep owned copies across subsequent callbacks and mark decodes.
        retained = [] of Tuple(Array(UInt64), Array(String))
        scan_full_route(table) do |batch|
          k = batch.values_for("pk", UInt64)
          v = batch.strings_for("value")
          k.size.should eq(v.size)
          batch.row_count.should eq(k.size.to_u64)
          positions << {batch.part_index, batch.mark_index, batch.mark_row_offset,
                        batch.part_row_offset, batch.source_row_offset, batch.row_count.not_nil!}
          retained << {k.to_a, v.map { |s| String.new(s.to_slice) }.to_a}
          keys.concat(k.to_a)
          values.concat(v.to_a)
        end
        keys.should eq(FULL_SCAN_KEYS + second_keys)
        values.should eq(FULL_SCAN_VALUES + second_values)
        retained.flat_map(&.[0]).should eq(keys)
        retained.flat_map(&.[1]).should eq(values)
        positions.should eq([
          {0, 0, 0_u64, 0_u64, 0_u64, 2_u64},
          {0, 0, 2_u64, 2_u64, 2_u64, 1_u64},
          {0, 1, 0_u64, 3_u64, 3_u64, 2_u64},
          {0, 1, 2_u64, 5_u64, 5_u64, 1_u64},
          {0, 2, 0_u64, 6_u64, 6_u64, 2_u64},
          {0, 2, 2_u64, 8_u64, 8_u64, 1_u64},
          {0, 3, 0_u64, 9_u64, 9_u64, 1_u64},
          {1, 0, 0_u64, 0_u64, 10_u64, 2_u64},
        ])
      end
    end
  end

  it "rejects an invalid next frame before the first callback" do
    ["pk", "value.size", "value"].each do |stream|
      [false, true].each do |embedded_route|
        with_full_scan_table do |embedded, part|
          table = if embedded_route
                    embedded.as(CrystalClick::EmbeddedMergeTreeTable | CrystalClick::WidePartTable)
                  else
                    CrystalClick::WidePartTable.open_selected_typed([part], ["pk", "value"]).as(CrystalClick::EmbeddedMergeTreeTable | CrystalClick::WidePartTable)
                  end
          invalidate_full_scan_frame(part, stream, 1)
          delivered = [] of UInt64
          expect_raises(CrystalClick::Error) do
            scan_full_route(table) { |batch| delivered.concat(batch.values_for("pk", UInt64).to_a) }
          end
          delivered.should be_empty
        end
      end
    end
  end

  it "rechecks the next frame after an earlier callback mutates the source" do
    ["pk", "value.size", "value"].each do |stream|
      [false, true].each do |embedded_route|
        with_full_scan_table do |embedded, part|
          table = if embedded_route
                    embedded.as(CrystalClick::EmbeddedMergeTreeTable | CrystalClick::WidePartTable)
                  else
                    CrystalClick::WidePartTable.open_selected_typed([part], ["pk", "value"]).as(CrystalClick::EmbeddedMergeTreeTable | CrystalClick::WidePartTable)
                  end
          delivered = [] of UInt64
          changed = false
          expect_raises(CrystalClick::Error) do
            scan_full_route(table) do |batch|
              delivered.concat(batch.values_for("pk", UInt64).to_a)
              unless changed
                invalidate_full_scan_frame(part, stream, 1)
                changed = true
              end
            end
          end
          changed.should be_true
          delivered.should eq(FULL_SCAN_KEYS[0, 3])
        end
      end
    end
  end

  it "decodes a same-length replacement instead of serving the old raw frame" do
    with_full_scan_table do |embedded, part|
      values = [] of String
      scan_full_route(embedded) do |batch|
        if values.empty?
          # The second raw frame has already been visited to validate the
          # boundary. Replace a literal in its payload, keeping its header.
          data_path = File.join(part, CrystalClick::StreamName.hash("value") + ".bin")
          bytes = File.read(data_path)
          position = bytes.byte_index("next").not_nil!
          File.open(data_path, "r+b") do |io|
            io.seek(position.to_i64)
            io << "NEXT"
          end
        end
        values.concat(batch.strings_for("value").to_a)
      end
      expected = FULL_SCAN_VALUES.dup
      expected[3] = "NEXT"
      values.should eq(expected)
    end
  end

  it "reopens every stream and rejects a symlink substituted between marks" do
    ["pk", "value.size", "value"].each do |stream|
      with_full_scan_table do |table, part|
        path = File.join(part, CrystalClick::StreamName.hash(stream) + ".bin")
        delivered = [] of UInt64
        expect_raises(CrystalClick::CorruptPartError) do
          scan_full_route(table) do |batch|
            if delivered.empty?
              File.rename(path, path + ".original")
              File.symlink(path + ".original", path)
            end
            delivered.concat(batch.values_for("pk", UInt64).to_a)
          end
        end
        delivered.should eq(FULL_SCAN_KEYS[0, 3])
      end
    end
  end

  it "checks a same-size replacement inode even with identical timestamps" do
    ["pk", "value.size", "value"].each do |stream|
      with_full_scan_table do |table, part|
        path = File.join(part, CrystalClick::StreamName.hash(stream) + ".bin")
        delivered = [] of UInt64
        expect_raises(CrystalClick::Error) do
          scan_full_route(table) do |batch|
            if delivered.empty?
              original = File.info(path)
              File.rename(path, path + ".original")
              File.copy(path + ".original", path)
              invalidate_full_scan_frame(part, stream, 1)
              File.touch(path, original.modification_time)
              File.size(path).should eq(original.size)
              File.info(path).same_file?(original).should be_false
            end
            delivered.concat(batch.values_for("pk", UInt64).to_a)
          end
        end
        delivered.should eq(FULL_SCAN_KEYS[0, 3])
      end
    end
  end

  it "rechecks nested T64 keys and raw T64 lengths after in-place changes" do
    {"pk" => 0x91_u8, "value.size" => 0x93_u8}.each do |stream, method|
      root = File.tempname("crystal-click-t64-lookahead-")
      begin
        table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "value")
        keys = Slice(UInt64).new(16_384) { |i| i.to_u64 }
        table.insert(keys, Slice(String).new(keys.size, "abcd"), rows_per_mark: 8192)
        base = File.join(table.part_paths.first, CrystalClick::StreamName.hash(stream))
        path = base + ".bin"
        marks = File.read(base + ".mrk2").to_slice
        start = IO::ByteFormat::LittleEndian.decode(UInt64, marks[CrystalClick::WidePart::MARK_SIZE, 8]).to_i
        File.read(path).to_slice[start + CrystalClick::CompressedBlock::CHECKSUM_SIZE].should eq(method)
        delivered = 0
        expect_raises(CrystalClick::Error) do
          table.scan_typed(["pk", "value"], batch_rows: 4096) do |batch|
            delivered += batch.values_for("pk", UInt64).size
            next unless delivered == 8192
            saved = File.info(path).modification_time
            File.open(path, "r+b") do |io|
              io.seek(start.to_i64 + CrystalClick::CompressedBlock::FRAME_HEADER_SIZE)
              io.write_byte(0xff_u8)
            end
            File.touch(path, saved)
          end
        end
        delivered.should eq(8192)
      ensure
        FileUtils.rm_rf(root)
      end
    end
  end

  it "preserves a callback exception and supports a new scan" do
    with_full_scan_table do |table, _part|
      expect_raises(ArgumentError, "stop scan") do
        scan_full_route(table) { |_| raise ArgumentError.new("stop scan") }
      end
      actual = [] of UInt64
      scan_full_route(table) { |batch| actual.concat(batch.values_for("pk", UInt64).to_a) }
      actual.should eq(FULL_SCAN_KEYS)
    end
  end

  it "uses the bounded generic decoder for an oversized lookahead frame" do
    root = File.tempname("crystal-click-large-lookahead-")
    begin
      table = CrystalClick::EmbeddedMergeTreeTable.create(root, "id", "content")
      value = "z" * ((4 << 20) + 1)
      table.insert(Slice[1_u64, 2_u64, 3_u64], Slice["first", value, "last"], rows_per_mark: 1)
      actual = [] of String
      table.scan_typed(["id", "content"]) { |batch| actual.concat(batch.strings_for("content").to_a) }
      actual.should eq(["first", value, "last"])
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
