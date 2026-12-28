require "./spec_helper"

private def packed_length_bytes(*sizes : UInt64) : Bytes
  out_bytes = IO::Memory.new
  sizes.each { |size| out_bytes.write_bytes(size, IO::ByteFormat::LittleEndian) }
  out_bytes.to_slice
end

describe CrystalClick::WidePart::PackedStringMark do
  it "checks every length before requesting any payload" do
    called = false
    [packed_length_bytes(1_u64, UInt64::MAX), packed_length_bytes(3_u64, 2_u64),
     packed_length_bytes(4_u64, 0_u64)[0, 15]].each do |lengths|
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::WidePart::PackedStringMark.read(lengths, 4) do |_bytes|
          called = true
          Bytes.empty
        end
      end
    end
    called.should be_false
  end

  it "rejects both excess and truncated payloads before producing a window" do
    [3, 5].each do |actual|
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::WidePart::PackedStringMark.read(packed_length_bytes(0_u64, 4_u64), 5) { Bytes.new(actual) }
      end
    end
  end

  it "keeps byte offsets exact across repeated ends and the UInt16 boundary" do
    payload = Bytes.new(65538, 0xff_u8)
    payload[65536] = 0_u8
    lengths = packed_length_bytes(0_u64, 65536_u64, 0_u64, 2_u64, 0_u64)
    mark = CrystalClick::WidePart::PackedStringMark.read(lengths, payload.size) do |bytes|
      bytes.should eq(payload.size)
      payload
    end
    mark.size.should eq(5)
    mark.materialize(2, 3).should eq(["", "\0\xff", ""])
    mark.materialize(1, 1).first.to_slice.should eq(payload[0, 65536])
    mark.materialize(5, 0).should be_empty
    [{-1, 1}, {1, -1}, {4, 2}, {Int32::MAX, 1}, {1, Int32::MAX}].each do |offset, count|
      expect_raises(CrystalClick::BoundsError) { mark.materialize(offset, count) }
    end
  end
end

# Test-only observation of the publication point. No diagnostic state is
# added to the library or exposed to a scan consumer.
class CrystalClick::WidePart::PackedStringMark::Window
  def offsets_spec_materialized? : Bool
    !@values.get.nil?
  end
end

struct CrystalClick::WidePartTableBatch
  def offsets_spec_window
    @column_values.as(PackedStringPairValues).view
  end
end

describe "packed String callback windows" do
  it "materializes only the requested window and publishes the same slice to batch copies" do
    root = File.tempname("crystal-click-offsets-")
    begin
      table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
      table.insert(Slice[0_u64, 1_u64, 2_u64, 3_u64, 4_u64], Slice["", "abc", "a\0", "\xff", "last"], rows_per_mark: 5)
      calls = 0
      table.scan_typed(["pk", "v"], batch_rows: 2) do |batch|
        window = batch.offsets_spec_window
        window.offsets_spec_materialized?.should be_false
        batch.values_for("pk", UInt64).first.should eq((calls * 2).to_u64)
        window.offsets_spec_materialized?.should be_false
        if calls == 1
          copy = batch
          first = batch.strings_for("v")
          window.offsets_spec_materialized?.should be_true
          first.to_a.should eq(["a\0", "\xff"])
          copy.strings_for("v").to_unsafe.should eq(first.to_unsafe)
          first[0] = "replacement"
          copy.strings_for("v")[0].should eq("replacement")
        end
        calls += 1
      end
      calls.should eq(3)
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
