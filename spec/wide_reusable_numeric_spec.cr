require "./spec_helper"

private def write_reusable_part(path, start = 1)
  keys = Slice(UInt64).new(6) { |i| i.to_u64 + 1 }
  values = Slice(UInt32).new(6) { |i| (i + start).to_u32 }
  CrystalClick::WidePartWriter.write_uint64_typed_pair(path, "pk", keys, "value", values, rows_per_mark: 2)
end

private def with_reusable_part(&)
  root = File.tempname("wide-reuse-")
  Dir.mkdir(root)
  begin
    path = File.join(root, "part")
    write_reusable_part(path)
    yield path, File.join(path, CrystalClick::StreamName.hash("value"))
  ensure
    FileUtils.rm_rf(root)
  end
end

describe CrystalClick::WidePart do
  it "rechecks a redirected parent after warming and invalidates every copy" do
    with_reusable_part do |path, _|
      root = File.dirname(path)
      other = File.join(root, "other")
      Dir.mkdir(other)
      write_reusable_part(File.join(other, "part"), 11)
      link = File.join(root, "link")
      File.symlink(root, link)
      CrystalClick::WidePart.open_reusable_numeric(File.join(link, "part"), "value") do |reader|
        copy = reader.dup
        dst = Slice(UInt32).new(6)
        3.times { reader.read_numeric_mark_range_into("value", 0, 3, dst) }
        File.delete(link)
        File.symlink(other, link)
        dst.fill(99_u32)
        expect_raises(CrystalClick::CorruptPartError) { copy.read_numeric_mark_range_into("value", 0, 3, dst) }
        dst.to_a.should eq(Array.new(6, 99_u32))
        expect_raises(CrystalClick::CorruptPartError, /invalid/) { reader.mark_count }
      end
    end
  end

  it "keeps warmed multi-frame data independent across outputs, readers and ranges" do
    path = File.tempname("wide-hot-")
    begin
      keys = Slice(UInt64).new(65536) { |i| i.to_u64 }
      values = Slice(UInt32).new(keys.size) { |i| (i % 73).to_u32 }
      CrystalClick::WidePartWriter.write_uint64_typed_pair(path, "pk", keys, "value", values, rows_per_mark: 8192)
      CrystalClick::WidePart.open_reusable_numeric(path, "value") do |reader|
        dst = Slice(UInt32).new(values.size + 2, 777_u32)
        3.times do
          reader.read_numeric_mark_range_into("value", 0, 8, dst[1, values.size])
          dst[1, values.size].should eq(values)
          dst.fill(777_u32)
        end
        saved = reader.read_numeric_mark_range("value", 0, 8, UInt32)
        saved.fill(999_u32)
        reader.read_numeric_mark_range("value", 1, 2, UInt32).should eq(values[8192, 16384].to_a)
        CrystalClick::WidePart.open_reusable_numeric(path, "value") do |other|
          other.read_numeric_mark_range("value", 0, 8, UInt32).should eq(values.to_a)
        end
        expect_raises(CrystalClick::BoundsError) { reader.read_numeric_mark_range_into("value", 0, 8, dst) }
        readonly = Slice.new(dst.to_unsafe, values.size, read_only: true)
        expect_raises(CrystalClick::BoundsError) { reader.read_numeric_mark_range_into("value", 0, 8, readonly) }
        expect_raises(CrystalClick::UnsupportedFormatError) { reader.read_numeric_mark_range("value", 0, 8, Int32) }
        reader.dup.read_numeric_mark_range_into("value", 0, 8, dst[1, values.size])
        dst[1, values.size].should eq(values)
        {dst.first, dst.last}.should eq({777_u32, 777_u32})
        saved.all?(&.==(999_u32)).should be_true
      end
    ensure
      FileUtils.rm_rf(path)
    end
  end

  it "refuses a valid same-shape replacement before touching the destination and stays invalid" do
    with_reusable_part do |path, _|
      other = path + "-next"
      write_reusable_part(other, 11)
      CrystalClick::WidePart.open_reusable_numeric(path, "value") do |reader|
        reader.read_numeric_mark_range("value", 0, 1, UInt32).should eq([1_u32, 2_u32])
        File.rename(path, path + "-old")
        File.rename(other, path)
        dst = Slice(UInt32).new(2, 99_u32)
        expect_raises(CrystalClick::CorruptPartError) { reader.read_numeric_mark_range_into("value", 0, 1, dst) }
        dst.to_a.should eq([99_u32, 99_u32])
        File.rename(path, other)
        File.rename(path + "-old", path)
        expect_raises(CrystalClick::CorruptPartError) { reader.read_numeric_mark_range("value", 0, 1, UInt32) }
      end
      CrystalClick::WidePart.open_reusable_numeric(other, "value") do |fresh|
        fresh.read_numeric_mark_range("value", 0, 1, UInt32).should eq([11_u32, 12_u32])
      end
    end
  end

  it "expires on return and preserves independent data across repeated reads" do
    with_reusable_part do |path, _|
      dst = Slice(UInt32).new(6, 99_u32)
      escaped, saved = CrystalClick::WidePart.open_reusable_numeric(path, "value") do |reader|
        reader.column_type.should eq("UInt32")
        reader.row_count.should eq(6)
        reader.mark_count.should eq(3)
        reader.mark_row_counts.fill(0_u64)
        reader.mark_row_counts.should eq([2_u64, 2_u64, 2_u64])
        values = reader.read_numeric_mark_range("value", 1, 2, UInt32)
        reader.read_numeric_mark_range_into("value", 0, 2, dst[1, 4])
        {reader.dup, values}
      end
      GC.collect
      dst.to_a.should eq([99_u32, 1_u32, 2_u32, 3_u32, 4_u32, 99_u32])
      saved.should eq([3_u32, 4_u32, 5_u32, 6_u32])
      expect_raises(CrystalClick::CorruptPartError) { escaped.read_numeric_mark_range("value", 0, 1, UInt32) }
      expect_raises(CrystalClick::CorruptPartError) { escaped.row_count }
    end
  end

  it "expires on a bad frame checksum even if the caller rescues the error" do
    with_reusable_part do |path, base|
      File.open(base + ".bin", "r+b") do |io|
        corrupt = io.read_byte.not_nil! ^ 1_u8
        io.rewind
        io.write_byte(corrupt)
      end
      CrystalClick::WidePart.open_reusable_numeric(path, "value") do |reader|
        expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) { reader.read_numeric_mark_range("value", 0, 1, UInt32) }
        expect_raises(CrystalClick::CorruptPartError, /invalid/) { reader.read_numeric_mark_range("value", 0, 1, UInt32) }
      end
    end
  end

  it "expires on exceptional exit without swallowing the callback error" do
    with_reusable_part do |path, _|
      escaped = nil.as(CrystalClick::WidePart::ReusableNumericReader?)
      expect_raises(Exception, "callback failed") do
        CrystalClick::WidePart.open_reusable_numeric(path, "value") do |reader|
          escaped = reader
          raise "callback failed"
        end
      end
      dst = Slice(UInt32).new(2, 99_u32)
      expect_raises(CrystalClick::CorruptPartError) { escaped.not_nil!.read_numeric_mark_range_into("value", 0, 1, dst) }
      dst.to_a.should eq([99_u32, 99_u32])
    end
  end

  it "rejects foreign fibers and caller errors without poisoning the owner's reader" do
    with_reusable_part do |path, _|
      CrystalClick::WidePart.open_reusable_numeric(path, "value") do |reader|
        dst = Slice(UInt32).new(2, 99_u32)
        channel = Channel(Exception?).new
        spawn do
          begin
            reader.read_numeric_mark_range_into("value", 0, 1, dst)
            channel.send(nil)
          rescue ex
            channel.send(ex)
          end
        end
        channel.receive.should be_a(ArgumentError)
        expect_raises(CrystalClick::BoundsError) { reader.read_numeric_mark_range_into("value", 0, 0, dst) }
        expect_raises(CrystalClick::BoundsError) { reader.read_numeric_mark_range_into("value", 2, 2, dst) }
        expect_raises(CrystalClick::BoundsError) { reader.read_numeric_mark_range_into("value", 0, 2, dst) }
        readonly = Slice.new(dst.to_unsafe, dst.size, read_only: true)
        expect_raises(CrystalClick::BoundsError) { reader.read_numeric_mark_range_into("value", 0, 1, readonly) }
        expect_raises(CrystalClick::UnsupportedFormatError) { reader.read_numeric_mark_range("value", 0, 1, Int32) }
        expect_raises(CrystalClick::UnsupportedFormatError) { reader.read_numeric_mark_range_into("pk", 0, 1, dst) }
        dst.to_a.should eq([99_u32, 99_u32])
        reader.read_numeric_mark_range_into("value", 2, 1, dst)
        dst.to_a.should eq([5_u32, 6_u32])
      end
    end
  end

  it "detects same-length writes with restored mtime to each input used for admission" do
    with_reusable_part do |path, base|
      paths = %w(columns.txt count.txt columns_substreams.txt default_compression_codec.txt).map { |name| File.join(path, name) }
      paths.concat([base + ".mrk2", base + ".bin"])
      paths.each do |file|
        stamp = Time.utc(2025, 1, 1)
        File.utime(stamp, stamp, file)
        original = File.read(file)
        CrystalClick::WidePart.open_reusable_numeric(path, "value") do |reader|
          3.times { reader.read_numeric_mark_range("value", 0, 1, UInt32) }
          # Cross a filesystem clock tick before restoring mtime.
          sleep 10.milliseconds
          File.open(file, "r+b") { |io| io.write_byte(original.byte_at(0) ^ 1_u8) }
          File.utime(stamp, stamp, file)
          File.info(file).modification_time.should eq(stamp)
          dst = Slice(UInt32).new(2, 99_u32)
          expect_raises(CrystalClick::CorruptPartError, /source changed/) { reader.read_numeric_mark_range_into("value", 0, 1, dst) }
          dst.to_a.should eq([99_u32, 99_u32])
        end
        File.write(file, original)
      end
    end
  end

  it "rejects new competing streams and missing input files before reading the mapping" do
    with_reusable_part do |path, base|
      CrystalClick::WidePart.open_reusable_numeric(path, "value") do |reader|
        FileUtils.cp(base + ".mrk2", base + ".cmrk2")
        expect_raises(CrystalClick::CorruptPartError) { reader.read_numeric_mark_range("value", 0, 1, UInt32) }
      end
      File.delete(base + ".cmrk2")
      CrystalClick::WidePart.open_reusable_numeric(path, "value") do |reader|
        File.delete(base + ".bin")
        expect_raises(CrystalClick::CorruptPartError) { reader.read_numeric_mark_range("value", 0, 1, UInt32) }
      end
    end
  end

  it "rejects symlinked parts, metadata and selected streams at admission" do
    with_reusable_part do |path, base|
      [path, File.join(path, "count.txt"), base + ".mrk2", base + ".bin"].each do |file|
        File.rename(file, file + ".real")
        File.symlink(file + ".real", file)
        expect_raises(CrystalClick::CorruptPartError) do
          CrystalClick::WidePart.open_reusable_numeric(path + "/", "value") { fail "unexpected admission" }
        end
        File.delete(file)
        File.rename(file + ".real", file)
      end
    end
  end

  it "requires the selected column to be a direct primitive number" do
    part = File.expand_path("../test/fixtures/public/wide_string_empty/part", __DIR__)
    {"value", "missing"}.each do |column|
      expect_raises(CrystalClick::UnsupportedFormatError) do
        CrystalClick::WidePart.open_reusable_numeric(part, column) { fail "unexpected admission" }
      end
    end
  end

  it "reads plain and compressed marks, including later ranges and multi-codec frames" do
    {"wide_u64_lz4", "wide_u64_zstd_cmrk2", "wide_u64_delta_zstd"}.each do |fixture|
      path = File.expand_path("../test/fixtures/public/#{fixture}/part", __DIR__)
      expected = CrystalClick::WidePart.open(path, "value", verify_data_checksums: true).read_uint64("value")
      CrystalClick::WidePart.open_reusable_numeric(path, "value") do |reader|
        marks = reader.mark_row_counts
        dst = Slice(UInt64).new(marks[1].to_i)
        4.times do
          reader.read_numeric_mark_range_into("value", 1, 1, dst)
          dst.to_a.should eq(expected[marks.first.to_i, dst.size])
        end
        4.times { reader.read_numeric_mark_range("value", 0, reader.mark_count, UInt64).should eq(expected) }
      end
    end
  end

  it "checks the identity of the file descriptor even when the new file has the same size and mtime" do
    with_reusable_part do |_, base|
      file = base + ".bin"
      stamp = Time.utc(2025, 1, 1)
      File.utime(stamp, stamp, file)
      expected = File.info(file)
      File.rename(file, file + "-old")
      FileUtils.cp(file + "-old", file)
      File.utime(stamp, stamp, file)
      File.info(file).modification_time.should eq(expected.modification_time)
      expect_raises(CrystalClick::CorruptPartError, /source changed before mmap/) do
        CrystalClick::WideScanImage.open_bound(file, expected).close
      end
    end
  end

  it "keeps filesystem path semantics when a parent symlink precedes .." do
    with_reusable_part do |path, _|
      root = File.dirname(path)
      Dir.mkdir_p(File.join(root, "nested", "child"))
      File.symlink(File.join(root, "nested", "child"), File.join(root, "link"))
      write_reusable_part(File.join(root, "nested", "part"), 11)
      selected = File.join(root, "link", "..", "part")
      CrystalClick::WidePart.open_reusable_numeric(selected, "value") do |reader|
        reader.read_numeric_mark_range("value", 0, 1, UInt32).should eq([11_u32, 12_u32])
      end
    end
  end

  it "anchors a relative part path across a change of working directory" do
    with_reusable_part do |path, _|
      Dir.cd(File.dirname(path)) do
        CrystalClick::WidePart.open_reusable_numeric("part", "value") do |reader|
          Dir.cd("part") do
            reader.read_numeric_mark_range("value", 0, 1, UInt32).should eq([1_u32, 2_u32])
          end
        end
      end
    end
  end
end
