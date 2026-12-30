require "./spec_helper"

# Count the real full admissions, independently of the cache implementation.
private class InsertAdmissionTable < CrystalClick::EmbeddedMergeTreeTable
  getter admissions = [] of String

  def observed_text(path, name)
    read_part_metadata(path, name)
  end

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

  it "keeps eight valid readers while fully admitting every overflow part" do
    with_insert_admissions do |_root, table, _other|
      names = Array(String).new(16) { |i| table.insert(Slice[i.to_u64], Slice["row#{i}"]) }
      # The first eight fit. Each later part requires full validation at
      # every subsequent insert, regardless of directory enumeration order.
      expected = names.first(8)
      (8...15).each { |i| (15 - i).times { expected << names[i] } }
      table.admissions.sort.should eq(expected.sort)
      table.admissions.clear
      table.part_paths.map { |path| File.basename(path) }.should eq(names)
      table.admissions.sort.should eq(names.last(8).sort)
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

# Expose the snapshot boundary to model replacement after lstat without
# relying on a race between a mutator and the writer.
class CrystalClick::EmbeddedMergeTreeTable
  def self.snapshot_bytes_in_spec(path : String, stamp : File::Info)
    CatalogGeneration.read_metadata(path, stamp)
  end
end

describe "bounded catalog metadata reads" do
  it "requires an exact regular image even when a path changes after inspection" do
    with_insert_admissions do |root, _, _|
      path = File.join(root, "image")
      held = File.join(root, "held")
      read = ->(info : File::Info) { CrystalClick::EmbeddedMergeTreeTable.snapshot_bytes_in_spec(path, info) }
      {"", "a\0b", "x" * 4096, "z" * (256 * 1024)}.each do |data|
        File.write(path, data)
        stamp = File.info(path, follow_symlinks: false)
        read.call(stamp).should eq(data.to_slice)
        changed_time = stamp.modification_time - 10.seconds
        File.utime(changed_time, changed_time, path)
        read.call(stamp).should be_nil
        File.write(path, data + "!")
        read.call(stamp).should be_nil
        unless data.empty?
          File.write(path, data.byte_slice(0, data.bytesize - 1))
          read.call(stamp).should be_nil
        end
        File.write(path, data)
        File.utime(stamp.modification_time, stamp.modification_time, path)
        File.rename(path, held)
        File.symlink(held, path)
        read.call(stamp).should be_nil
        File.delete(path)
        File.write(path, data)
        File.utime(stamp.modification_time, stamp.modification_time, path)
        File.info(path).same_file?(stamp).should be_false
        read.call(stamp).should be_nil
        File.delete(held)
      end
      File.write(path, "z" * (256 * 1024 + 1))
      read.call(File.info(path)).should be_nil
      read.call(File.info(root)).should be_nil
    end
  end
end

{% if flag?(:linux) || flag?(:darwin) %}
  module CrystalClick
    class EmbeddedMergeTreeTable
      def self.snapshot_fd_in_spec(fd : Int32, size : Int32)
        PartMetadataSnapshot.read_exact(fd, size)
      end
    end
  end

  it "rejects short and trailing metadata after the descriptor check" do
    with_insert_admissions do |root, _, _|
      path = File.join(root, "image")
      File.write(path, "abc")
      read = ->(n : Int32) do
        File.open(path) { |f| CrystalClick::EmbeddedMergeTreeTable.snapshot_fd_in_spec(f.fd, n) }
      end
      read.call(3).should eq("abc".to_slice)
      read.call(2).should be_nil
      read.call(4).should be_nil
      read.call(0).should be_nil
      File.write(path, "")
      read.call(0).should eq(Bytes.empty)
    end
  end
{% end %}

{% if flag?(:darwin) || (flag?(:linux) && flag?(:gnu)) %}
  # Bound a regression to a child process. Blocking flock can otherwise
  # freeze the only scheduler that could release the first file description.
  if root = ENV["CRYSTAL_CLICK_CATALOG_WAITER_ROOT"]?
    begin
      table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
      {"writer.lock", "manifest.json"}.each do |file|
        result = Channel(Nil).new(1)
        File.open(File.join(root, file), "r+") do |holder|
          raise "test lock" unless LibC.flock(holder.fd, LibC::FlockOp::EX) == 0
          entered = Channel(Nil).new(1)
          spawn do
            entered.send(nil)
            table.part_paths
            result.send(nil)
          end
          entered.receive
          sleep 5.milliseconds
          select
          when result.receive
            raise "inventory ignored #{file}"
          else
          end
        end
        result.receive
      end
      Process.exit(0)
    rescue ex
      STDERR.puts ex.message
      Process.exit(2)
    end
  end

  it "lets the lock holder run while another fiber waits for the table or manifest" do
    parent = File.tempname("wide-catalog-waiter")
    Dir.mkdir(parent)
    begin
      exe = Process.executable_path || raise "missing spec executable"
      child = Process.new(exe, env: {"CRYSTAL_CLICK_CATALOG_WAITER_ROOT" => File.join(parent, "table")}, error: Process::Redirect::Inherit)
      status = begin
        deadline = Time.instant + 10.seconds
        until child.terminated?
          raise "catalog waiter blocked the scheduler" if Time.instant >= deadline
          sleep 5.milliseconds
        end
        child.wait
      ensure
        unless child.terminated?
          child.terminate(graceful: false)
          child.wait
        end
      end
      status.success?.should be_true
    ensure
      FileUtils.rm_rf(parent)
    end
  end
{% end %}

# Model a replacement between the directory walk and the next metadata
# observation without a timing-dependent filesystem race.
describe "ordinary admission metadata reads" do
  it "rejects a late link even when it points at the expected bytes" do
    with_insert_admissions do |root, table, _|
      path = File.join(root, "columns.txt")
      File.write(path, "same")
      table.observed_text(root, "columns.txt").should eq("same")
      held = File.join(root, "original")
      File.rename(path, held)
      File.symlink(held, path)
      expect_raises(CrystalClick::CorruptPartError) { table.observed_text(root, "columns.txt") }
    end
  end
end

module CrystalClick
  def self.required_metadata_in_spec(path, stamp)
    PartMetadataSnapshot.read!(path, stamp, EmbeddedMergeTreeTable::MAX_METADATA_BYTES)
  end
end

describe "required part metadata observations" do
  it "rejects stale identities and lengths without retrying the replacement" do
    with_insert_admissions do |root, _, _|
      path = File.join(root, "columns.txt")
      held = File.join(root, "original")
      File.write(path, "same")
      stamp = File.info(path, follow_symlinks: false)
      read = -> { CrystalClick.required_metadata_in_spec(path, stamp) }
      read.call.should eq("same".to_slice)
      {"", "too long", "same"}.each do |text|
        File.rename(path, held)
        File.write(path, text)
        File.utime(stamp.modification_time, stamp.modification_time, path)
        expect_raises(CrystalClick::CorruptPartError, /columns.txt/) { read.call }
        File.delete(path)
        File.rename(held, path)
      end
      File.rename(path, held)
      File.symlink(held, path)
      {% if flag?(:darwin) || flag?(:linux) %}
        expect_raises(File::Error) { read.call }
      {% else %}
        expect_raises(CrystalClick::CorruptPartError) { read.call }
      {% end %}
    end
  end

  it "keeps direct typed reads through a directory link and rejects a non-file codec" do
    with_insert_admissions do |root, _, other|
      name = other.insert(Slice[1_u64], Slice["a"])
      dir = File.join(root, "parts", name)
      link = File.join(root, "alias")
      File.symlink(dir, link)
      CrystalClick::WidePart.open_typed(link, "pk").column_type.should eq("UInt64")
      codec = File.join(dir, "default_compression_codec.txt")
      File.delete(codec)
      Dir.mkdir(codec)
      expect_raises(CrystalClick::CorruptPartError, /not a regular file/) do
        CrystalClick::WidePart.open_typed(link, "pk")
      end
    end
  end

  {% if flag?(:darwin) || flag?(:linux) %}
    it "keeps the operating system error for an unreadable checksum file" do
      with_insert_admissions do |root, _, _|
        path = File.join(root, "checksums.txt")
        File.write(path, "denied")
        File.chmod(path, 0o000)
        begin
          unless File::Info.readable?(path)
            failure = expect_raises(File::Error) { File.read(path) }
            error = expect_raises(CrystalClick::InvalidPartError) { CrystalClick::PartChecksums.open(root) }
            error.message.should eq(failure.message)
          end
        ensure
          File.chmod(path, 0o600)
        end
      end
    end
  {% end %}
end
