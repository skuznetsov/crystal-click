require "./spec_helper"

# Observe only changes in capacity, with no production counters or hooks.
class CrystalClick::WideMergeSink
  class_property merge_growth_for_spec : Array(Int32)?

  private def ensure_value_capacity(required : Int32) : Nil
    before = @value_raw.size
    previous_def
    if before != @value_raw.size
      CrystalClick::WideMergeSink.merge_growth_for_spec.try(&.push(@value_raw.size))
    end
    nil
  end
end

private def merge_growth(last_input_rows : Int32, output_rows : Int32, length = 40_000, extra = 0)
  root = File.tempname("wide-merge-reservation")
  begin
    table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
    names = Array.new(4) do |part|
      value = Bytes.new(length, part.to_u8)
      rows = part == 3 ? last_input_rows : 2
      table.insert_stream(rows_per_mark: rows) do |sink|
        sink.append(part.to_u64, value)
        tail = part == 3 && extra > 0 ? Bytes.new(length + extra, part.to_u8) : value
        sink.append((4 + part).to_u64, tail)
      end
    end
    growth = [] of Int32
    CrystalClick::WideMergeSink.merge_growth_for_spec = growth
    table.merge_parts(names, rows_per_mark: output_rows)
    growth
  ensure
    CrystalClick::WideMergeSink.merge_growth_for_spec = nil
    FileUtils.rm_rf(root)
  end
end

describe CrystalClick::EmbeddedMergeTreeTable do
  it "reserves the decoded String total once for a complete interleaved output mark" do
    merge_growth(2, 8).should eq([320_000])
    merge_growth(2, 9).should eq([320_000])
    merge_growth(2, 8, 0).should be_empty
  end

  it "respects the String byte limit independently of the row count" do
    limit = CrystalClick::WideMergeSink::MAX_STRING_GRANULE_BYTES
    length = limit // 8
    merge_growth(2, 8, length).should eq([limit])
    merge_growth(2, 8, length, extra: 1).first.should eq(length)
  end

  it "keeps incremental growth when one mark cannot describe the merge" do
    merge_growth(2, 7).first.should eq(64 * 1024)
    merge_growth(1, 8).first.should eq(64 * 1024)
  end
end
