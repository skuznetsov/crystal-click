require "./spec_helper"

class CrystalClick::EmbeddedMergeTreeTable
  def generation_cache_for_spec
    inventory(reuse_generations: true)
    @catalog_generations.keys
  end
end

private def with_generation_table(count : Int32, &)
  root = File.tempname("catalog-generation-repeat-")
  begin
    writer = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
    count.times do |i|
      key = (i * 3 + 1).to_u64
      writer.insert(Slice[key, key + 1, key + 2], Slice["a", "bb", "ccc"], rows_per_mark: 1)
    end
    yield root, CrystalClick::EmbeddedMergeTreeTable.open(root)
  ensure
    FileUtils.rm_rf(root)
  end
end

private def reject_generation_change(table, root : String, part : String, kind : String)
  dir = File.join(root, "parts", part)
  name = kind == "columns" ? "columns.txt" : kind == "mark" ? Dir.children(dir).find(&.ends_with?(".mrk2")).not_nil! : "primary.idx"
  path = File.join(dir, name)
  original = File.read(path).to_slice.dup
  changed = original.dup
  changed[kind == "index" ? 8 : 0] = kind == "index" ? 0_u8 : changed[0] ^ 1_u8
  changed.should_not eq(original)
  stamp = File.info(path).modification_time
  parts = Dir.children(File.join(root, "parts")).sort
  markers = Dir.children(File.join(root, "committed")).sort
  begin
    File.open(path, "wb") { |io| io.write(changed) }
    File.utime(stamp, stamp, path)
    File.size(path).should eq(original.size)
    File.info(path).modification_time.should eq(stamp)
    error_type = kind == "columns" ? CrystalClick::UnsupportedFormatError : CrystalClick::CorruptPartError
    expect_raises(error_type) { table.insert(Slice[99_999_u64], Slice["x"], rows_per_mark: 1) }
    Dir.children(File.join(root, "parts")).sort.should eq(parts)
    Dir.children(File.join(root, "committed")).sort.should eq(markers)
  ensure
    File.open(path, "wb") { |io| io.write(original) }
    File.utime(stamp, stamp, path)
  end
end

describe "embedded catalog generation revalidation" do
  it "rejects restored-mtime cached and uncached metadata changes at 8, 16, and 18 parts, then retries" do
    {8, 16, 18}.each do |count|
      with_generation_table(count) do |root, table|
        names = Dir.children(File.join(root, "committed")).sort
        cache = table.generation_cache_for_spec
        cache.size.should eq({count, 8}.min)
        table.generation_cache_for_spec.sort.should eq(cache.sort)
        targets = [cache.first? || raise("empty generation cache"), cache.last? || raise("empty generation cache")]
        targets << (names.find { |name| !cache.includes?(name) } || raise("expected an uncached part")) if count > 8
        targets.each { |part| ["columns", "mark", "index"].each { |kind| reject_generation_change(table, root, part, kind) } }
        table.generation_cache_for_spec.sort.should eq(cache.sort)
        table.insert(Slice[99_999_u64], Slice["retry"], rows_per_mark: 1)
        table.part_paths.size.should eq(count + 1)
      end
    end
  end

  it "rejects symlink and nonregular cached metadata without publishing" do
    with_generation_table(16) do |root, table|
      part = table.generation_cache_for_spec.first
      columns = File.join(root, "parts", part, "columns.txt")
      backup = File.tempname("catalog-repeat-backup-")
      external = File.tempname("catalog-repeat-link-")
      File.write(external, File.read(columns))
      parts = Dir.children(File.join(root, "parts")).sort
      markers = Dir.children(File.join(root, "committed")).sort
      begin
        File.rename(columns, backup)
        File.symlink(external, columns)
        expect_raises(CrystalClick::CorruptPartError) { table.insert(Slice[99_999_u64], Slice["x"], rows_per_mark: 1) }
        Dir.children(File.join(root, "parts")).sort.should eq(parts)
        Dir.children(File.join(root, "committed")).sort.should eq(markers)
        File.delete(columns)
        Dir.mkdir(columns)
        expect_raises(CrystalClick::CorruptPartError) { table.insert(Slice[99_999_u64], Slice["x"], rows_per_mark: 1) }
        Dir.children(File.join(root, "parts")).sort.should eq(parts)
        Dir.children(File.join(root, "committed")).sort.should eq(markers)
      ensure
        FileUtils.rm_rf(columns)
        File.rename(backup, columns) if File.exists?(backup)
        File.delete(external) if File.exists?(external)
      end
      table.insert(Slice[99_999_u64], Slice["retry"], rows_per_mark: 1)
      table.part_paths.size.should eq(17)
    end
  end
end
