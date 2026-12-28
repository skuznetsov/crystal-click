require "./spec_helper"

describe CrystalClick::EmbeddedMergeTreeTable do
  it "preserves each reader's bounds and offsets when a streamed part and a legacy wide String coexist" do
    parent = File.tempname("crystal-click-stream-mixed")
    Dir.mkdir(parent)
    begin
      path = File.join(parent, "db")
      table = CrystalClick::EmbeddedMergeTreeTable.create(path, "pk", "v")
      rows = CrystalClick::WidePartTable::MAX_MARKS_PER_READER + 1
      table.insert_stream(rows_per_mark: 1) do |sink|
        rows.times { |i| sink.append(i.to_u64, Bytes.empty) }
      end
      # A legal single value in the pre-existing writer can exceed the
      # streaming sink's whole-granule cap. Keep that reader for this part.
      value = "x" * (CrystalClick::WideMergeSink::MAX_STRING_GRANULE_BYTES + 1)
      table.insert(Slice[rows.to_u64], Slice[value])
      reopened = CrystalClick::EmbeddedMergeTreeTable.open(path)
      count = 0_u64
      reopened.scan_typed(["v", "pk"]) do |batch|
        keys = batch.values_for("pk", UInt64)
        strings = batch.strings_for("v")
        batch.source_row_offset.should eq(count)
        if count == rows
          batch.part_index.should eq(1)
          batch.mark_index.should eq(0)
          batch.part_row_offset.should eq(0_u64)
          strings[0].should eq(value)
        else
          batch.part_index.should eq(0)
          batch.mark_index.should eq(count)
          strings[0].should be_empty
        end
        keys[0].should eq(count)
        count += keys.size
      end
      count.should eq(rows + 1)
    ensure
      FileUtils.rm_rf(parent)
    end
  end
end
