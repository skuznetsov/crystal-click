require "./spec_helper"
require "./support/offline_materialized_view_compact_transform_w286_fixture"

private module PartOffsetProjectionFixture
  extend self

  alias Projection = CrystalClick::WidePartProjection | CrystalClick::CompactPartProjection

  IDS      = Slice[1_u64, 5_u64, 8_u64, 40_u64, 50_u64, 55_u64, 900_u64]
  VALUES   = Slice[7_u64, 2_u64, 7_u64, 0_u64, 2_u64, UInt64::MAX, 7_u64]
  OFFSETS  = [3_u64, 4_u64, 1_u64, 6_u64, 0_u64, 2_u64, 5_u64]
  NEW_PART = "all_8_8_0"
  UINT64   = CrystalClick::BinaryDataType.primitive("UInt64")
  STRING   = CrystalClick::BinaryDataType.primitive("String")

  def with_catalog(key_name = "value", extra_columns = "", & : CrystalClick::OfflineCatalog, String -> Nil)
    root = File.tempname("crystal-click-w302")
    _, metadata, target = CompactMaterializedViewTransformW286Fixture.catalog(root, target_value_declaration: "UInt64")
    table = File.join(metadata, "target.sql")
    File.write(table, File.read(table).sub("`label` String\n)",
      "`label` String#{extra_columns}, PROJECTION by_value (SELECT #{key_name}, _part_offset ORDER BY #{key_name})\n)"))
    yield CrystalClick::OfflineCatalog.open(root), target
  ensure
    FileUtils.rm_rf(root) if root
  end

  def child(compact : Bool, offsets : Array(UInt64) = OFFSETS, rows_per_mark : Int32 = 2,
            key_name = "value", column_name = "_parent_part_offset") : Projection
    keys = key_name == "id" ? IDS : Slice[0_u64, 2_u64, 2_u64, 7_u64, 7_u64, 7_u64, UInt64::MAX]
    offsets = offsets.map { |offset| CrystalClick::BinaryValue.uint64(offset) }.each_slice(rows_per_mark).to_a
    if compact
      values = CrystalClick::CompactPartColumn.binary_bulk(column_name, UINT64, offsets)
      CrystalClick::CompactPartProjection.precomputed("by_value", key_name, keys, [values],
        rows_per_mark: rows_per_mark, mark_format: CrystalClick::CompactMarkFormat::Mrk4)
    else
      values = CrystalClick::WidePartColumn.binary_bulk(column_name, UINT64, offsets)
      CrystalClick::WidePartProjection.precomputed("by_value", key_name, keys, [values], rows_per_mark: rows_per_mark)
    end
  end

  def transform(catalog : CrystalClick::OfflineCatalog, compact : Bool, child : Projection, physical_offset : UInt64? = nil) : String
    if compact
      catalog.transform_materialized_view_part("lab", "view", "all_1_1_0", ["k"], NEW_PART,
        rows_per_mark: 2, mark_format: CrystalClick::CompactMarkFormat::Mrk4) do |input|
        columns = read_source(input, physical_offset).map { |name, type, values| CrystalClick::CompactPartColumn.binary_bulk(name, type, values) }
        CrystalClick::CompactPartTransformOutput.new(IDS, columns, projections: [child])
      end
    else
      catalog.transform_materialized_view_part("lab", "view", "all_1_1_0", ["k"], NEW_PART, rows_per_mark: 2) do |input|
        columns = read_source(input, physical_offset).map { |name, type, values| CrystalClick::WidePartColumn.binary_bulk(name, type, values) }
        CrystalClick::WidePartTransformOutput.new(IDS, columns, projections: [child])
      end
    end
  end

  private def read_source(input : CrystalClick::OfflinePartTransformInput, physical_offset : UInt64?)
    source = [] of UInt64
    input.each_batch { |batch| source.concat(batch.values_for("k")) }
    source.should eq([1_u64, 2_u64, 3_u64, 4_u64])
    values = VALUES.map { |value| CrystalClick::BinaryValue.uint64(value) }.each_slice(2).to_a
    labels = IDS.map { |id| CrystalClick::BinaryValue.string("row-#{id}") }.each_slice(2).to_a
    columns = [{"value", UINT64, values}, {"label", STRING, labels}]
    if stored_offset = physical_offset
      offsets = Array(CrystalClick::BinaryValue).new(IDS.size) { CrystalClick::BinaryValue.uint64(stored_offset) }.each_slice(2).to_a
      columns << {"_part_offset", UINT64, offsets}
    end
    columns
  end
end

private alias W302 = PartOffsetProjectionFixture

describe "W302 ordered MV projections with parent row offsets" do
  it "publishes and reopens interleaved parent offsets in all four layout pairs" do
    [false, true].each do |compact_parent|
      [false, true].each do |compact_child|
        W302.with_catalog do |catalog, target|
          part = W302.transform(catalog, compact_parent, W302.child(compact_child, rows_per_mark: 3))
          File.rename(part, File.join(target, File.basename(part)))
          table = CrystalClick::OfflineCatalog.open(catalog.root)["lab"]["target"]
          offsets = [] of UInt64
          values = [] of UInt64
          table.scan_projection_typed_window("by_value", ["value", "_parent_part_offset"], 1_u64, 5) do |batch|
            values.concat(batch.values_for("value"))
            offsets.concat(batch.values_for("_parent_part_offset"))
          end
          offsets.should eq(W302::OFFSETS[1, 5])
          values.should eq(offsets.map { |offset| W302::VALUES[offset] })
        end
      end
    end
  end

  it "rejects an otherwise valid child with a repeated parent offset, before publication" do
    W302.with_catalog do |catalog, target|
      offsets = W302::OFFSETS.dup
      offsets[2] = offsets[1]
      expect_raises(CrystalClick::UnsupportedFormatError, /offset.*(repeats|duplicate)/i) do
        W302.transform(catalog, true, W302.child(false, offsets))
      end
      Dir.children(File.join(target, "detached")).should be_empty
    end
  end

  it "rejects an out-of-range offset and a permutation that pairs different keys" do
    W302.with_catalog do |catalog, target|
      offsets = W302::OFFSETS.dup
      offsets[-1] = UInt64::MAX
      expect_raises(CrystalClick::UnsupportedFormatError, /offset.*(range|outside)/i) do
        W302.transform(catalog, false, W302.child(true, offsets))
      end

      offsets = W302::OFFSETS.dup
      offsets.swap(0, 1)
      expect_raises(CrystalClick::UnsupportedFormatError, /offset.*key/i) do
        W302.transform(catalog, false, W302.child(true, offsets))
      end
      Dir.children(File.join(target, "detached")).should be_empty
    end
  end

  it "rejects a misnamed offset column and an overlong final granule before publication" do
    W302.with_catalog do |catalog, target|
      expect_raises(CrystalClick::UnsupportedFormatError, /offset.*schema/i) do
        W302.transform(catalog, true, W302.child(false, column_name: "_part_offset"))
      end
      expect_raises(CrystalClick::UnsupportedFormatError, /offset.*row-aligned/i) do
        W302.transform(catalog, true, W302.child(false, W302::OFFSETS + [0_u64], rows_per_mark: 3))
      end
      Dir.children(File.join(target, "detached")).should be_empty
    end
  end

  it "binds offsets against the sorted parent primary key when it is the projection key" do
    W302.with_catalog(key_name: "id") do |catalog, target|
      identity = Array.new(W302::IDS.size, &.to_u64)
      part = W302.transform(catalog, false, W302.child(true, identity, key_name: "id"))
      File.rename(part, File.join(target, File.basename(part)))
      table = CrystalClick::OfflineCatalog.open(catalog.root)["lab"]["target"]
      actual = [] of UInt64
      table.scan_projection_typed_window("by_value", ["_parent_part_offset"], 2_u64, 3) do |batch|
        actual.concat(batch.values_for("_parent_part_offset"))
      end
      actual.should eq(identity[2, 3])
    end
  end

  it "rejects the virtual projection when the target occupies either reserved name" do
    ["_parent_part_offset", "_part_index"].each do |reserved|
      W302.with_catalog(extra_columns: ", `#{reserved}` UInt64") do |catalog, target|
        expect_raises(CrystalClick::UnsupportedFormatError, /reserved.*column/i) do
          catalog.transform_materialized_view_part("lab", "view", "all_1_1_0", ["k"], W302::NEW_PART,
            rows_per_mark: 2) { fail "reserved offset collision must fail before calling the transform" }
        end
        Dir.children(File.join(target, "detached")).should be_empty
      end
    end
  end

  it "keeps a physical _part_offset column on the ordinary projection path" do
    W302.with_catalog(extra_columns: ", `_part_offset` UInt64") do |catalog, target|
      values = Array.new(W302::IDS.size, UInt64::MAX)
      child = W302.child(true, values, column_name: "_part_offset")
      part = W302.transform(catalog, false, child, physical_offset: UInt64::MAX)
      File.rename(part, File.join(target, File.basename(part)))
      table = CrystalClick::OfflineCatalog.open(catalog.root)["lab"]["target"]
      actual = [] of UInt64
      table.scan_projection_typed_window("by_value", ["_part_offset"], 0_u64, values.size) do |batch|
        actual.concat(batch.values_for("_part_offset"))
      end
      actual.should eq(values)
    end
  end
end
