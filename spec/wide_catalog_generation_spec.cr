require "./spec_helper"

private def with_wide_catalog_generation_table(&)
  root = File.tempname("wide-catalog-generation-")
  begin
    CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
    table = CrystalClick::EmbeddedMergeTreeTable.open(root)
    yield root, table
  ensure
    FileUtils.rm_rf(root)
  end
end

private def wide_catalog_generation_rows(table : CrystalClick::EmbeddedMergeTreeTable) : Array({UInt64, String})
  rows = [] of {UInt64, String}
  table.scan_typed(["pk", "v"], batch_rows: 2) do |batch|
    keys = batch.values_for("pk", UInt64)
    values = batch.strings_for("v")
    keys.size.should eq(values.size)
    keys.size.times { |index| rows << {keys[index], values[index]} }
  end
  rows
end

private def wide_catalog_generation_key_projection(table : CrystalClick::EmbeddedMergeTreeTable) : Array(UInt64)
  keys = [] of UInt64
  table.scan_typed(["pk"], batch_rows: 2) do |batch|
    keys.concat(batch.values_for("pk", UInt64).to_a)
  end
  keys
end

private def wide_catalog_generation_read_bytes(path : String) : Bytes
  bytes = Bytes.new(File.size(path).to_i)
  File.open(path) { |io| io.read_fully(bytes) }
  bytes
end

private def wide_catalog_generation_write_bytes(path : String, bytes : Bytes, stamp : Time? = nil) : Nil
  File.open(path, "wb") { |io| io.write(bytes) }
  if time = stamp
    File.utime(time, time, path)
  end
end

describe CrystalClick::EmbeddedMergeTreeTable do
  it "refreshes one handle across another handle's insert, merge and reclamation" do
    with_wide_catalog_generation_table do |root, table|
      first = table.insert([1_u64, 2_u64].to_unsafe.to_slice(2), ["one", "two"].to_unsafe.to_slice(2), rows_per_mark: 1)
      expected = [{1_u64, "one"}, {2_u64, "two"}]
      table.part_paths.should eq([File.join(root, "parts", first)])
      wide_catalog_generation_rows(table).should eq(expected)
      wide_catalog_generation_rows(table).should eq(expected)

      other_handle = CrystalClick::EmbeddedMergeTreeTable.open(root)
      wide_catalog_generation_rows(other_handle).should eq(expected)
      wide_catalog_generation_key_projection(other_handle).should eq([1_u64, 2_u64])
      wide_catalog_generation_rows(table).should eq(expected)
      second = other_handle.insert([3_u64].to_unsafe.to_slice(1), ["three"].to_unsafe.to_slice(1), rows_per_mark: 1)
      expected << {3_u64, "three"}
      wide_catalog_generation_rows(table).should eq(expected)
      table.part_paths.map { |path| File.basename(path) }.should eq([first, second])

      # The key-only projection must not replace or poison the canonical scan.
      wide_catalog_generation_key_projection(table).should eq([1_u64, 2_u64, 3_u64])
      wide_catalog_generation_rows(table).should eq(expected)

      merged = other_handle.merge_adjacent(first, second, rows_per_mark: 1)
      table.part_paths.map { |path| File.basename(path) }.should eq([merged])
      wide_catalog_generation_rows(table).should eq(expected)
      other_handle.reclaim_obsolete!
      [first, second].each do |name|
        File.exists?(File.join(root, "parts", name)).should be_false
        File.exists?(File.join(root, "committed", name)).should be_false
      end
      wide_catalog_generation_rows(table).should eq(expected)
      table.part_paths.map { |path| File.basename(path) }.should eq([merged])
    end
  end

  it "rejects same-size metadata, mark and primary-index changes with restored mtimes, then recovers" do
    with_wide_catalog_generation_table do |root, table|
      name = table.insert(
        [1_u64, 2_u64, 3_u64].to_unsafe.to_slice(3),
        ["a", "bb", "ccc"].to_unsafe.to_slice(3),
        rows_per_mark: 1
      )
      part = File.join(root, "parts", name)
      expected = [{1_u64, "a"}, {2_u64, "bb"}, {3_u64, "ccc"}]
      table.part_paths.should eq([part])
      wide_catalog_generation_rows(table).should eq(expected)

      metadata = File.join(part, "columns.txt")
      original = wide_catalog_generation_read_bytes(metadata)
      stamp = File.info(metadata).modification_time
      changed = Bytes.new(original.size) { |index| original[index] }
      changed[0] = changed[0] ^ 1_u8
      changed.should_not eq(original)
      wide_catalog_generation_write_bytes(metadata, changed, stamp)
      File.size(metadata).should eq(original.size)
      File.info(metadata).modification_time.should eq(stamp)
      begin
        expect_raises(CrystalClick::UnsupportedFormatError) { wide_catalog_generation_rows(table) }
      ensure
        wide_catalog_generation_write_bytes(metadata, original, stamp)
      end
      wide_catalog_generation_rows(table).should eq(expected)

      mark_name = Dir.children(part).find(&.ends_with?(".mrk2")).not_nil!
      mark = File.join(part, mark_name)
      original_mark = wide_catalog_generation_read_bytes(mark)
      mark_stamp = File.info(mark).modification_time
      changed_mark = Bytes.new(original_mark.size) { |index| original_mark[index] }
      changed_mark[0] = changed_mark[0] ^ 1_u8
      changed_mark.should_not eq(original_mark)
      wide_catalog_generation_write_bytes(mark, changed_mark, mark_stamp)
      File.size(mark).should eq(original_mark.size)
      File.info(mark).modification_time.should eq(mark_stamp)
      begin
        expect_raises(CrystalClick::CorruptPartError) { wide_catalog_generation_rows(table) }
      ensure
        wide_catalog_generation_write_bytes(mark, original_mark, mark_stamp)
      end
      wide_catalog_generation_rows(table).should eq(expected)

      index = File.join(part, "primary.idx")
      original_index = wide_catalog_generation_read_bytes(index)
      index_stamp = File.info(index).modification_time
      changed_index = Bytes.new(original_index.size) { |offset| original_index[offset] }
      changed_index[8] = 0_u8 # Make the second encoded key precede the first.
      changed_index.should_not eq(original_index)
      wide_catalog_generation_write_bytes(index, changed_index, index_stamp)
      File.size(index).should eq(original_index.size)
      File.info(index).modification_time.should eq(index_stamp)
      begin
        expect_raises(CrystalClick::CorruptPartError) { wide_catalog_generation_rows(table) }
      ensure
        wide_catalog_generation_write_bytes(index, original_index, index_stamp)
      end
      wide_catalog_generation_rows(table).should eq(expected)
    end
  end

  it "observes valid same-size index replacement using the fresh full-scan semantics" do
    with_wide_catalog_generation_table do |root, table|
      name = table.insert(
        [1_u64, 2_u64, 3_u64].to_unsafe.to_slice(3),
        ["a", "bb", "ccc"].to_unsafe.to_slice(3),
        rows_per_mark: 1
      )
      part = File.join(root, "parts", name)
      expected = [{1_u64, "a"}, {2_u64, "bb"}, {3_u64, "ccc"}]
      table.part_paths.should eq([part])
      wide_catalog_generation_rows(table).should eq(expected)

      alternate = File.tempname("wide-catalog-generation-alternate-")
      begin
        CrystalClick::WidePartWriter.write_uint64_string_pair(
          alternate,
          "pk",
          [11_u64, 12_u64, 13_u64].to_unsafe.to_slice(3),
          "v",
          ["x", "yy", "zzz"].to_unsafe.to_slice(3),
          1
        )
        index = File.join(part, "primary.idx")
        replacement = wide_catalog_generation_read_bytes(File.join(alternate, "primary.idx"))
        original = wide_catalog_generation_read_bytes(index)
        replacement.size.should eq(original.size)
        replacement.should_not eq(original)
        stamp = File.info(index).modification_time
        wide_catalog_generation_write_bytes(index, replacement, stamp)
        File.size(index).should eq(original.size)
        File.info(index).modification_time.should eq(stamp)

        # Full scans validate the index shape but do not use it to produce rows.
        wide_catalog_generation_rows(table).should eq(expected)
      ensure
        FileUtils.rm_rf(alternate)
      end
    end
  end

  it "refreshes marker state and rejects unexpected entries and symlinked metadata" do
    with_wide_catalog_generation_table do |root, table|
      name = table.insert([1_u64].to_unsafe.to_slice(1), ["one"].to_unsafe.to_slice(1), rows_per_mark: 1)
      part = File.join(root, "parts", name)
      marker = File.join(root, "committed", name)
      expected = [{1_u64, "one"}]
      table.part_paths.should eq([part])
      wide_catalog_generation_rows(table).should eq(expected)

      Dir.delete(marker)
      table.part_paths.should be_empty
      wide_catalog_generation_rows(table).should be_empty
      Dir.mkdir(marker)
      wide_catalog_generation_rows(table).should eq(expected)

      unexpected = File.join(part, "unexpected")
      File.write(unexpected, "unexpected")
      expect_raises(CrystalClick::CorruptPartError) { wide_catalog_generation_rows(table) }
      File.delete(unexpected)

      columns = File.join(part, "columns.txt")
      saved_columns = columns + ".saved"
      external_columns = File.tempname("wide-catalog-generation-columns-")
      File.write(external_columns, File.read(columns))
      File.rename(columns, saved_columns)
      File.symlink(external_columns, columns)
      begin
        expect_raises(CrystalClick::CorruptPartError) { wide_catalog_generation_rows(table) }
      ensure
        File.delete(columns) if File.symlink?(columns)
        File.rename(saved_columns, columns) if File.exists?(saved_columns)
        File.delete(external_columns) if File.exists?(external_columns)
      end
      wide_catalog_generation_rows(table).should eq(expected)

      File.write(File.join(marker, "unexpected"), "x")
      expect_raises(CrystalClick::CorruptPartError) { wide_catalog_generation_rows(table) }
      File.delete(File.join(marker, "unexpected"))
      wide_catalog_generation_rows(table).should eq(expected)

      external_marker = File.tempname("wide-catalog-generation-marker-")
      Dir.mkdir(external_marker)
      Dir.delete(marker)
      File.symlink(external_marker, marker)
      begin
        expect_raises(CrystalClick::CorruptPartError) { wide_catalog_generation_rows(table) }
      ensure
        File.delete(marker) if File.symlink?(marker)
        FileUtils.rm_rf(external_marker)
        Dir.mkdir(marker) unless Dir.exists?(marker)
      end
      wide_catalog_generation_rows(table).should eq(expected)
    end
  end
end
