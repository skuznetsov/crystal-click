require "./spec_helper"

# Count the real full admissions, independently of the cache implementation.
private class InsertAdmissionTable < CrystalClick::EmbeddedMergeTreeTable
  getter admissions = [] of String

  def initialize(root : String)
    super(root, "pk", "v")
  end

  private def read_part_metadata(part_path : String, name : String) : String
    @admissions << File.basename(part_path) if name == "columns.txt"
    super(part_path, name)
  end
end

private def with_insert_admissions(&)
  root = File.tempname("crystal-click-insert-generation-")
  begin
    other = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
    yield root, InsertAdmissionTable.new(root), other
  ensure
    FileUtils.rm_rf(root)
  end
end

describe "ordinary insert catalog generations" do
  it "admits each prior part once across four inserts, then admits only the new part on a scan" do
    with_insert_admissions do |_root, table, _other|
      names = Array(String).new(4) { |i| table.insert(Slice[i.to_u64], Slice["row#{i}"]) }
      table.admissions.should eq(names.first(3))
      table.part_paths.map { |p| File.basename(p) }.should eq(names)
      table.admissions.should eq(names)
      table.insert(Slice[4_u64], Slice["last"])
      table.admissions.should eq(names)
    end
  end

  it "reuses a read admission, but rechecks replaced files and new active intervals" do
    with_insert_admissions do |root, table, other|
      first = other.insert(Slice[1_u64], Slice["a"])
      part = table.part_paths.first
      second = table.insert(Slice[2_u64], Slice["b"])
      table.admissions.should eq([first])
      file = File.join(part, "primary.idx")
      original = File.info(file)
      tmp = File.join(root, "replacement")
      File.write(tmp, File.read(file))
      File.utime(original.modification_time, original.modification_time, tmp)
      File.rename(tmp, file)
      File.info(file).same_file?(original).should be_false
      third = table.insert(Slice[3_u64], Slice["c"])
      table.admissions.sort.should eq([first, first, second].sort)
      merged = other.merge_adjacent(first, second)
      other.reclaim_obsolete!
      table.admissions.clear
      table.insert(Slice[4_u64], Slice["d"])
      table.admissions.sort.should eq([third, merged].sort)
    end
  end

  it "rejects changed metadata with restored times and a damaged marker before staging" do
    with_insert_admissions do |root, table, other|
      name = other.insert(Slice[1_u64, 2_u64], Slice["a", "b"], rows_per_mark: 1)
      part = table.part_paths.first
      marker = File.join(root, "committed", name)
      check = -> {
        expect_raises(CrystalClick::Error) { table.insert(Slice[3_u64], Slice["c"]) }
        Dir.children(File.join(root, "parts")).should eq([name])
        Dir.children(File.join(root, "committed")).should eq([name])
      }
      {"columns.txt", "checksums.txt", "primary.idx", Dir.children(part).find(&.ends_with?(".mrk2")).not_nil!}.each do |member|
        file = File.join(part, member)
        info = File.info(file)
        original = File.read(file)
        bytes = original.to_slice.dup
        bytes[0] ^= 0xff_u8
        File.write(file, bytes)
        File.utime(info.modification_time, info.modification_time, file)
        File.info(file).modification_time.should eq(info.modification_time)
        check.call
        File.write(file, original)
        File.utime(info.modification_time, info.modification_time, file)
      end
      File.write(File.join(marker, "extra"), "x")
      check.call
      File.delete(File.join(marker, "extra"))
      table.insert(Slice[3_u64], Slice["c"]).should eq("all_2_2_0")
    end
  end

  it "discards partial admissions on a late inventory failure and never adopts an orphan" do
    with_insert_admissions do |root, table, other|
      first = other.insert(Slice[1_u64], Slice["a"])
      orphan = File.join(root, "parts", "all_9_9_0")
      # The physical-entry pass runs after all active admissions.
      File.write(orphan, "not a directory")
      expect_raises(CrystalClick::CorruptPartError) { table.insert(Slice[2_u64], Slice["b"]) }
      table.admissions.should eq([first])
      File.delete(orphan)
      Dir.mkdir(orphan)
      table.insert(Slice[2_u64], Slice["b"]).should eq("all_10_10_0")
      table.admissions.should eq([first, first])
      table.part_paths.map { |p| File.basename(p) }.should eq([first, "all_10_10_0"])
    end
  end

  it "checks live stream type and length even when all metadata matches" do
    with_insert_admissions do |root, table, other|
      first = other.insert(Slice[1_u64], Slice["one"])
      path = File.join(table.part_paths.first, CrystalClick::StreamName.hash("v") + ".bin")
      held = File.tempname("crystal-click-held-stream-")
      begin
        File.rename(path, held)
        File.symlink(held, path)
        expect_raises(CrystalClick::CorruptPartError) { table.insert(Slice[2_u64], Slice["two"]) }
        File.delete(path)
        File.rename(held, path)
        File.open(path, "ab") { |file| file.write_byte(0_u8) }
        expect_raises(CrystalClick::CorruptPartError) { table.insert(Slice[2_u64], Slice["two"]) }
        Dir.children(File.join(root, "parts")).should eq([first])
        Dir.children(File.join(root, "committed")).should eq([first])
      ensure
        File.delete?(held)
      end
    end
  end

  it "keeps oversized mark sets on the ordinary admission path during inserts" do
    with_insert_admissions do |_root, table, other|
      name = other.insert(Slice(UInt64).new(3700) { |i| i.to_u64 }, Slice(String).new(3700, "v"), rows_per_mark: 1)
      2.times { |i| table.insert(Slice[(4000 + i).to_u64], Slice["z"]) }
      table.admissions.count(name).should eq(2)
    end
  end
end
