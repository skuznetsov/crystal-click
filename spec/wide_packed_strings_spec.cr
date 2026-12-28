require "./spec_helper"

private def packed_string_samples : Array(String)
  binary = String.new(Bytes[0xff_u8, 0xc0_u8, 0x80_u8, 0_u8, 0x80_u8])
  repeated = String.new(Bytes[0_u8, 0x61_u8, 0xff_u8, 0_u8])
  sized = [1, 127, 128, 255, 256, 1025].map do |size|
    String.new(Bytes.new(size) { |i| ((i * 73 + size) & 255).to_u8 })
  end
  [binary, repeated, "", repeated, "é"] +
    ["", "", "", "", ""] +
    [sized[0], sized[1], sized[2], sized[3], sized[4]] +
    [sized[5], binary, "", repeated]
end

private def packed_string_scan(
  table : CrystalClick::EmbeddedMergeTreeTable | CrystalClick::WidePartTable,
  batch_rows : Int32,
  & : CrystalClick::WidePartTableBatch -> Nil
) : Nil
  if table.is_a?(CrystalClick::EmbeddedMergeTreeTable)
    table.scan_typed(["pk", "value"], batch_rows: batch_rows) { |batch| yield batch }
  else
    table.scan_typed(batch_rows: batch_rows) { |batch| yield batch }
  end
end

describe "packed Wide String scans" do
  it "preserves binary values and individually retained strings across batches and collection" do
    root = File.tempname("crystal-click-packed-strings-")
    samples = packed_string_samples
    retained = [] of String
    begin
      table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "value")
      [samples[0, 15], samples[15, 4]].each_with_index do |values, part|
        first = part == 0 ? 0 : 15
        keys = Array(UInt64).new(values.size) { |i| (first + i).to_u64 }
        table.insert(keys.to_unsafe.to_slice(keys.size), values.to_unsafe.to_slice(values.size), rows_per_mark: 5)
      end
      direct = CrystalClick::WidePartTable.open_selected_typed(table.part_paths, ["pk", "value"])
      routes = [table.as(CrystalClick::EmbeddedMergeTreeTable | CrystalClick::WidePartTable),
                direct.as(CrystalClick::EmbeddedMergeTreeTable | CrystalClick::WidePartTable)]
      routes.each do |route|
        [1, 3, 5, 19].each do |batch_rows|
          cursor = 0
          start = retained.size
          packed_string_scan(route, batch_rows) do |batch|
            values : Slice(String) = batch.strings_for("value")
            keys = batch.values_for("pk", UInt64)
            values.size.should eq(keys.size)
            batch.row_count.should eq(values.size.to_u64)
            batch.source_row_offset.should eq(cursor.to_u64)
            values.each_with_index do |value, i|
              keys[i].should eq((cursor + i).to_u64)
              value.to_slice.should eq(samples[cursor + i].to_slice)
              # Keep the String itself, without copying the slice or the value.
              retained << value
            end
            cursor += values.size
            GC.collect
          end
          cursor.should eq(samples.size)
          retained[start, samples.size].should eq(samples)
        end
      end
    ensure
      FileUtils.rm_rf(root)
    end
    # No part, reader, batch, or decompression buffer may own the escaped values.
    GC.collect
    retained.each_slice(samples.size) { |values| values.should eq(samples) }
  end

  it "keeps the decoded mark stable if the source changes between callbacks" do
    root = File.tempname("crystal-click-packed-strings-mutation-")
    begin
      table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "value")
      values = ["before\0", String.new(Bytes[0xff_u8, 0x80_u8]), "", "after", "tail"]
      table.insert(Slice[0_u64, 1_u64, 2_u64, 3_u64, 4_u64], values.to_unsafe.to_slice(values.size), rows_per_mark: 5)
      part = table.part_paths.first
      direct = CrystalClick::WidePartTable.open_selected_typed([part], ["pk", "value"])
      data = File.join(part, CrystalClick::StreamName.hash("value") + ".bin")
      escaped = [] of String
      direct.scan_typed(batch_rows: 2) do |batch|
        if escaped.empty?
          # The whole mark has been decoded before its first callback. Damage
          # its frame in place so a later callback cannot reread the old data.
          File.open(data, "r+b") do |io|
            io.seek(CrystalClick::CompressedBlock::CHECKSUM_SIZE.to_i64)
            io.write_byte(0_u8)
            io.flush
          end
        end
        escaped.concat(batch.strings_for("value").to_a)
        GC.collect
      end
      FileUtils.rm_rf(root)
      GC.collect
      escaped.should eq(values)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "propagates callback failures and releases the embedded reader lock" do
    root = File.tempname("crystal-click-packed-strings-error-")
    begin
      table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "value")
      table.insert(Slice[0_u64, 1_u64, 2_u64], Slice["a", "b", "c"], rows_per_mark: 2)
      calls = 0
      expect_raises(Exception, "stop scan") do
        table.scan_typed(["pk", "value"], batch_rows: 1) do |batch|
          calls += 1
          expect_raises(CrystalClick::UnsupportedFormatError) { batch.strings_for("pk") }
          expect_raises(CrystalClick::UnsupportedFormatError) { batch.strings_for("missing") }
          raise "stop scan"
        end
      end
      calls.should eq(1)
      table.insert(Slice[3_u64], Slice["d"])
      observed = [] of String
      table.scan_typed(["pk", "value"], batch_rows: 2) do |batch|
        observed.concat(batch.strings_for("value").to_a)
      end
      observed.should eq(["a", "b", "c", "d"])
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
