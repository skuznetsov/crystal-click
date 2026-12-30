require "./spec_helper"

# Observe source files at open time, before the next granule can be read.
# The staged output lives in a separate temporary directory.
class CrystalClick::WideMergeCursor
  class_property source_open_for_spec : Proc(Array(File), Nil)?

  private def open_data_files : Nil
    previous_def
    if observe = CrystalClick::WideMergeCursor.source_open_for_spec
      observe.call(@data_files) if File.basename(@layout.path).starts_with?("all_")
    end
  end
end

private def with_descriptor_inputs(count, multi_first = false, &)
  root = File.tempname("wide-merge-descriptors")
  begin
    table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
    names = Array.new(count) do |i|
      table.insert_stream(rows_per_mark: i == 0 && multi_first ? 1 : 2) do |sink|
        sink.append(i.to_u64, Bytes.empty)
        sink.append((i + count).to_u64, i == 0 ? Bytes.empty : "a\0b".to_slice)
      end
    end
    yield table, names, root
  ensure
    CrystalClick::WideMergeCursor.source_open_for_spec = nil
    FileUtils.rm_rf(root)
  end
end

describe CrystalClick::EmbeddedMergeTreeTable do
  [false, true].each do |multi_first|
    it "releases fully decoded data files in both passes with multi_first=#{multi_first}" do
      count = multi_first ? 4 : 16
      with_descriptor_inputs(count, multi_first) do |table, names|
        files = [] of File
        counts = [] of Int32
        CrystalClick::WideMergeCursor.source_open_for_spec = ->(opened : Array(File)) {
          files.concat(opened)
          counts << files.count { |f| !f.closed? }
          nil
        }
        table.merge_parts(names, rows_per_mark: 3)
        # The first multi-mark input stays live until its refill.
        counts.should eq(multi_first ? [3, 6, 6, 6] * 2 : [3] * 32)
        files.all?(&.closed?).should be_true
      end
    end
  end

  [1, 2].each do |pass|
    it "checks an empty lane's size at EOF after decode in pass #{pass}" do
      with_descriptor_inputs(4) do |table, names, root|
        files = [] of File
        CrystalClick::WideMergeCursor.source_open_for_spec = ->(opened : Array(File)) {
          if files.size == (pass - 1) * 12 + 3
            path = files.last.path
            File.size(path).should eq(0)
            File.write(path, "x")
          end
          files.concat(opened)
          nil
        }
        expect_raises(CrystalClick::CorruptPartError, /data file changed size while reading/) { table.merge_parts(names) }
        files.size.should eq(pass * 12)
        files.all?(&.closed?).should be_true
        Dir.children(File.join(root, "parts")).sort.should eq(names)
        Dir.children(File.join(root, "committed")).sort.should eq(names)
      end
    end
  end

  it "reopens a same-size replacement in the second pass and aborts on a bad frame" do
    with_descriptor_inputs(4) do |table, names, root|
      files = [] of File
      CrystalClick::WideMergeCursor.source_open_for_spec = ->(opened : Array(File)) {
        if files.size == 3
          path = files.first.path
          replacement = File.join(root, "replacement")
          FileUtils.cp(path, replacement)
          File.open(replacement, "r+b") do |file|
            first = file.read_byte.not_nil!
            file.rewind
            file.write_byte(first ^ 1_u8)
          end
          File.rename(replacement, path)
        end
        files.concat(opened)
        nil
      }
      expect_raises(CrystalClick::CorruptPartError, /compressed frame checksum/) { table.merge_parts(names) }
      files.size.should eq(15)
      files.all?(&.closed?).should be_true
      Dir.children(File.join(root, "parts")).sort.should eq(names)
      Dir.children(File.join(root, "committed")).sort.should eq(names)
    end
  end
end
