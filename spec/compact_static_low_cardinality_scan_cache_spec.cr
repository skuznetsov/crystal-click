require "./spec_helper"

class CrystalClick::CompactPartPhysicalContext
  class_property compact_lc_scan_probe_enabled = false
  class_property compact_lc_scan_probe_part_path = ""
  class_property compact_lc_scan_probe_events = [] of Tuple(Int32, Int32)

  def read_window(
    column_name : String,
    first_mark : Int,
    mark_count : Int,
  ) : CompactPartPhysicalWindow
    if self.class.compact_lc_scan_probe_enabled &&
       File.dirname(@data_input.data_path) == self.class.compact_lc_scan_probe_part_path &&
       column_name == "lc"
      self.class.compact_lc_scan_probe_events << {first_mark.to_i32, mark_count.to_i32}
    end
    previous_def
  end
end

class CrystalClick::BinaryLowCardinalityStringScanPlan
  class_property compact_lc_scan_probe_enabled = false
  class_property compact_lc_scan_probe_mark_captures = 0_i32
  class_property compact_lc_scan_probe_materialize_enabled = false
  class_property compact_lc_scan_probe_materialized_keys = 0_i32

  def add_mark(dictionary : Array(Bytes), row_ids_start : UInt64, width : Int32, row_count : UInt64) : Nil
    if self.class.compact_lc_scan_probe_enabled
      self.class.compact_lc_scan_probe_mark_captures += 1
    end
    previous_def
  end

  private def materialize_key(bytes : Bytes) : String
    if self.class.compact_lc_scan_probe_materialize_enabled
      self.class.compact_lc_scan_probe_materialized_keys += 1
    end
    previous_def
  end
end

private def compact_lc_scan_type : CrystalClick::BinaryDataType
  CrystalClick::StaticBinaryBulkColumnDeclaration.parse("LowCardinality(String)").not_nil!
end

private def compact_lc_scan_value(value : String) : CrystalClick::BinaryValue
  type = compact_lc_scan_type
  CrystalClick::BinaryValue.low_cardinality(
    type,
    CrystalClick::BinaryValue.string(type.child_at(0), value.to_slice),
  )
end

describe CrystalClick::CompactPartTable do
  it "normalizes the exact static LowCardinality(String) grid once per scan" do
    root = File.tempname("crystal-click-compact-lc-scan-")
    part_path = File.join(root, "all_1_1_0")
    type = compact_lc_scan_type
    values = [
      "first\u0000value", "shared",
      "shared", "second",
      "", "third\u00ff",
      "fourth", "first\u0000value",
    ] of String
    expected = values.map(&.to_slice.hexstring)
    granules = values.each_slice(2).map do |rows|
      rows.map { |value| compact_lc_scan_value(value) }
    end.to_a
    column = CrystalClick::CompactPartColumn.binary_bulk("lc", type, granules)
    keys = Slice(UInt64).new(values.size) { |index| index.to_u64 + 1_u64 }

    begin
      Dir.mkdir(root)
      [CrystalClick::CompactMarkFormat::Mrk3, CrystalClick::CompactMarkFormat::Mrk4].each do |mark_format|
        suffix = mark_format.mrk3? ? "mrk3" : "mrk4"
        current_root = File.join(root, suffix)
        Dir.mkdir(current_root)
        current_part = File.join(current_root, "all_1_1_0")
        CrystalClick::CompactPartWriter.write_uint64_columns(
          current_part,
          "pk",
          keys,
          [column],
          rows_per_mark: 2,
          frame_bytes: 11,
          mark_format: mark_format,
        )
        table = CrystalClick::CompactPartTable.open_selected_typed([current_part], ["lc"])

        CrystalClick::CompactPartPhysicalContext.compact_lc_scan_probe_part_path = current_part
        CrystalClick::CompactPartPhysicalContext.compact_lc_scan_probe_events = [] of Tuple(Int32, Int32)
        CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_mark_captures = 0_i32
        CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_materialized_keys = 0_i32
        CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_enabled = true
        CrystalClick::CompactPartPhysicalContext.compact_lc_scan_probe_enabled = true
        2.times do
          observed = [] of String
          CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_materialize_enabled = true
          CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_materialized_keys = 0_i32
          table.scan_typed(batch_rows: 1) do |batch|
            batch.low_cardinality_strings_for("lc").each do |value|
              observed << value.to_slice.hexstring
            end
          end
          CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_materialize_enabled = false
          observed.should eq(expected)
          CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_materialized_keys.should eq(8)
        end

        # A selected-mark scan still validates and owns the full grid once,
        # but only materializes Strings referenced by the selected mark.
        selected = [] of String
        CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_materialize_enabled = true
        CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_materialized_keys = 0_i32
        table.scan_typed_mark_indices([0], 2) do |batch|
          batch.low_cardinality_strings_for("lc").each do |value|
            selected << value.to_slice.hexstring
          end
        end
        CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_materialize_enabled = false
        selected.should eq(expected[0, 2])
        CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_materialized_keys.should eq(2)

        CrystalClick::CompactPartPhysicalContext.compact_lc_scan_probe_enabled = false
        CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_enabled = false

        CrystalClick::CompactPartPhysicalContext.compact_lc_scan_probe_events.should eq(
          [{0, 4}, {0, 4}, {0, 4}] of Tuple(Int32, Int32),
        )
        CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_mark_captures.should eq(12)
      end
    ensure
      CrystalClick::CompactPartPhysicalContext.compact_lc_scan_probe_enabled = false
      CrystalClick::CompactPartPhysicalContext.compact_lc_scan_probe_part_path = ""
      CrystalClick::CompactPartPhysicalContext.compact_lc_scan_probe_events = [] of Tuple(Int32, Int32)
      CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_enabled = false
      CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_mark_captures = 0_i32
      CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_materialize_enabled = false
      CrystalClick::BinaryLowCardinalityStringScanPlan.compact_lc_scan_probe_materialized_keys = 0_i32
      FileUtils.rm_rf(root)
    end
  end
end
