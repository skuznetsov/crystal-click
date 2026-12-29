require "./spec_helper"

# Count actual slow-path admissions without changing the library API.
private class CatalogCountingTable < CrystalClick::EmbeddedMergeTreeTable
  getter catalog_admissions_in_spec : Int32 = 0

  def initialize(root : String)
    super(root, "pk", "v")
    part_paths
  end

  private def read_part_metadata(part_path : String, name : String) : String
    @catalog_admissions_in_spec += 1 if name == "columns.txt"
    super(part_path, name)
  end
end

describe "embedded WidePart catalog reuse" do
  it "uses the validated reader on repeats and admits only new active generations" do
    root = File.tempname("crystal-click-catalog-reuse-")
    begin
      writer = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
      left = writer.insert(Slice[1_u64, 2_u64], Slice["a", "bb"])
      reader = CatalogCountingTable.new(root)
      reader.catalog_admissions_in_spec.should eq(1)
      2.times do
        reader.part_paths.size.should eq(1)
        reader.scan_typed(["pk", "v"]) { |b| b.values_for("pk", UInt64).size.should eq(2) }
      end
      reader.catalog_admissions_in_spec.should eq(1)
      right = writer.insert(Slice[3_u64], Slice["c"])
      reader.part_paths.size.should eq(2)
      reader.catalog_admissions_in_spec.should eq(2)
      writer.merge_adjacent(left, right)
      reader.part_paths.size.should eq(1)
      reader.catalog_admissions_in_spec.should eq(3)
      writer.reclaim_obsolete!
      reader.scan_typed(["pk", "v"]) { |b| b.string_view_for("v").size.should eq(3) }
      reader.catalog_admissions_in_spec.should eq(3)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "falls back to admission on each inventory beyond the metadata budget" do
    root = File.tempname("crystal-click-catalog-budget-")
    begin
      writer = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
      part = writer.insert(Slice(UInt64).new(3700) { |i| i.to_u64 }, Slice(String).new(3700, "v"), rows_per_mark: 1)
      Dir.glob(File.join(root, "parts", part, "*.mrk2")).sum { |file| File.size(file) }.should be > 256 * 1024
      reader = CatalogCountingTable.new(root)
      reader.part_paths.size.should eq(1)
      reader.catalog_admissions_in_spec.should eq(2)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "keeps scan buffers private across nested reads on the same handle" do
    root = File.tempname("crystal-click-catalog-scans-")
    begin
      writer = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
      writer.insert(Slice[1_u64, 2_u64], Slice["first", "last"], rows_per_mark: 1)
      reader = CatalogCountingTable.new(root)
      outer = [] of UInt64
      reader.scan_typed(["pk", "v"], batch_rows: 1) do |batch|
        key = batch.values_for("pk", UInt64)[0]
        view = batch.string_view_for("v")
        inner = [] of UInt64
        reader.scan_typed(["pk", "v"]) { |other| inner.concat(other.values_for("pk", UInt64).to_a) }
        inner.should eq([1_u64, 2_u64])
        view[0].bytes_equal?((key == 1 ? "first" : "last").to_slice).should be_true
        outer << batch.values_for("pk", UInt64)[0]
      end
      outer.should eq([1_u64, 2_u64])
      reader.catalog_admissions_in_spec.should eq(1)
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
