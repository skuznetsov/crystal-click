require "./spec_helper"
require "./support/compact_part_writer_w264_fixture"
require "./support/compact_part_writer_w265_fixture"

class CrystalClick::CompactBinaryBulkColumnReader
  class_property array_nullable_uint64_w281_binary_value_probe_enabled = false
  class_property array_nullable_uint64_w281_binary_value_probe_calls = 0

  def read_marks(
    first_mark : Int,
    mark_count : Int,
    workspace_observer : Proc(UInt64, Nil),
  ) : Array(Array(CrystalClick::BinaryValue))
    if CompactBinaryBulkColumnReader.array_nullable_uint64_w281_binary_value_probe_enabled
      CompactBinaryBulkColumnReader.array_nullable_uint64_w281_binary_value_probe_calls += 1
    end
    previous_def
  end
end

describe "Compact direct Array(Nullable(UInt64)) marks" do
  it "keeps ordinary MRK4 scans off the recursive BinaryValue reader" do
    root = File.tempname("crystal-click-array-nullable-uint64-direct-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      CompactPartWriterW265Fixture.write(part_path)
      table = CrystalClick::CompactPartTable.open_selected_typed([part_path], ["arr", "u"])

      actual = [] of Array(UInt64?)
      retained_row = [] of UInt64?
      CrystalClick::CompactBinaryBulkColumnReader.array_nullable_uint64_w281_binary_value_probe_calls = 0
      CrystalClick::CompactBinaryBulkColumnReader.array_nullable_uint64_w281_binary_value_probe_enabled = true
      begin
        table.scan_typed(batch_rows: 1) do |batch|
          row = batch.array_nullable_uint64s_for("arr")[0]
          retained_row = row if actual.size == 2
          actual << row.to_a
        end
      ensure
        CrystalClick::CompactBinaryBulkColumnReader.array_nullable_uint64_w281_binary_value_probe_enabled = false
      end

      CrystalClick::CompactBinaryBulkColumnReader.array_nullable_uint64_w281_binary_value_probe_calls.should eq(0)
      retained_row.should eq([0_u64, nil, 5_u64])
      actual.should eq([
        [] of UInt64?,
        [nil] of UInt64?,
        [0_u64, nil, 5_u64],
        [] of UInt64?,
        [50_u64] of UInt64?,
        [nil, 0_u64],
        [42_u64, 42_u64, 42_u64],
        [1_u64],
      ])
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "keeps MRK3 Array(Nullable(UInt64)) scans on the recursive reader" do
    root = File.tempname("crystal-click-array-nullable-uint64-mrk3-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      CompactPartWriterW265Fixture.write(part_path, mark_format: CrystalClick::CompactMarkFormat::Mrk3)
      table = CrystalClick::CompactPartTable.open_selected_typed([part_path], ["arr"])

      actual = [] of Array(UInt64?)
      CrystalClick::CompactBinaryBulkColumnReader.array_nullable_uint64_w281_binary_value_probe_calls = 0
      CrystalClick::CompactBinaryBulkColumnReader.array_nullable_uint64_w281_binary_value_probe_enabled = true
      begin
        table.scan_typed(batch_rows: 1) do |batch|
          actual << batch.array_nullable_uint64s_for("arr")[0].to_a
        end
      ensure
        CrystalClick::CompactBinaryBulkColumnReader.array_nullable_uint64_w281_binary_value_probe_enabled = false
      end

      CrystalClick::CompactBinaryBulkColumnReader.array_nullable_uint64_w281_binary_value_probe_calls.should be > 0
      actual.should eq([
        [] of UInt64?,
        [nil] of UInt64?,
        [0_u64, nil, 5_u64],
        [] of UInt64?,
        [50_u64] of UInt64?,
        [nil, 0_u64],
        [42_u64, 42_u64, 42_u64],
        [1_u64],
      ])
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "matches the recursive BinaryValue budget and adapter estimate" do
    type = CrystalClick::StaticBinaryBulkColumnDeclaration.parse("Array(Nullable(UInt64))").not_nil!
    nullable_type = type.child_at(0)
    rows = [
      [] of UInt64?,
      [nil, 7_u64, nil] of UInt64?,
      [42_u64] of UInt64?,
    ]
    values = Array(CrystalClick::BinaryValue).new(rows.size) do |row_index|
      children = Array(CrystalClick::BinaryValue).new(rows[row_index].size) do |element_index|
        if value = rows[row_index][element_index]
          CrystalClick::BinaryValue.nullable(nullable_type, CrystalClick::BinaryValue.uint64(value))
        else
          CrystalClick::BinaryValue.nullable(nullable_type)
        end
      end
      CrystalClick::BinaryValue.array(type, children)
    end
    value_slice = Slice.new(values.to_unsafe, values.size)

    legacy = CrystalClick::ObjectValuesMaterializationBudget.new(logical_limit: UInt64::MAX)
    legacy.reserve_binary_values_base(rows.size.to_u64)
    legacy.charge_binary_values(values)

    direct = CrystalClick::ObjectValuesMaterializationBudget.new(logical_limit: UInt64::MAX)
    direct.reserve_binary_values_base(rows.size.to_u64)
    direct.charge_binary_array_nullable_uint64_mark(type, rows.size.to_u64, 4_u64, 2_u64)

    {
      direct.retained_logical_bytes,
      direct.string_payload_bytes,
      direct.tuple_cells,
      direct.node_count,
      direct.element_count,
    }.should eq({
      legacy.retained_logical_bytes,
      legacy.string_payload_bytes,
      legacy.tuple_cells,
      legacy.node_count,
      legacy.element_count,
    })

    direct_estimate = CrystalClick::BinaryValueTypedBatchAdapter.estimated_array_nullable_uint64_materialization_bytes(
      rows.size.to_u64,
      4_u64,
      2_u64,
    ).not_nil!
    legacy_estimate = CrystalClick::BinaryValueTypedBatchAdapter.estimated_materialization_bytes(type, value_slice).not_nil!
    direct_estimate.should eq(legacy_estimate)
  end

  it "rejects an invalid null flag at the direct decoder seam before owner delivery" do
    type = CrystalClick::StaticBinaryBulkColumnDeclaration.parse("Array(Nullable(UInt64))").not_nil!
    size_bytes = Bytes.new(8, 0_u8)
    size_bytes[0] = 2_u8
    streams = CrystalClick::BinaryBulkStreams.new(1, {
      "root.elements.nested.data" => CrystalClick::BinaryBulkStream.new(Bytes.new(16, 0_u8), [0_u64, 16_u64]),
      "root.elements.nulls"       => CrystalClick::BinaryBulkStream.new(Bytes[0_u8, 2_u8], [0_u64, 2_u64]),
      "root.sizes"                => CrystalClick::BinaryBulkStream.new(size_bytes, [0_u64, 8_u64]),
    })
    owner_delivered = false
    legacy_owner_charge = ->(_elements : UInt64, _present : UInt64) do
      owner_delivered = true
      nil
    end
    typed_output_preflight = ->(_bytes : UInt64) { nil }

    expect_raises(CrystalClick::CorruptPartError, "null-map flag") do
      CrystalClick::CompactArrayNullableUInt64Mark.materialize_typed(
        type,
        streams,
        [1_u64],
        CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS),
        legacy_owner_charge,
        typed_output_preflight,
      )
    end
    owner_delivered.should be_false
  end

  it "rejects a shortened UInt64 lane before owner delivery" do
    type = CrystalClick::StaticBinaryBulkColumnDeclaration.parse("Array(Nullable(UInt64))").not_nil!
    size_bytes = Bytes.new(8, 0_u8)
    size_bytes[0] = 1_u8
    streams = CrystalClick::BinaryBulkStreams.new(1, {
      "root.elements.nested.data" => CrystalClick::BinaryBulkStream.new(Bytes.new(7, 0_u8), [0_u64, 7_u64]),
      "root.elements.nulls"       => CrystalClick::BinaryBulkStream.new(Bytes[1_u8], [0_u64, 1_u64]),
      "root.sizes"                => CrystalClick::BinaryBulkStream.new(size_bytes, [0_u64, 8_u64]),
    })
    owner_delivered = false
    legacy_owner_charge = ->(_elements : UInt64, _present : UInt64) do
      owner_delivered = true
      nil
    end
    typed_output_preflight = ->(_bytes : UInt64) { nil }

    expect_raises(CrystalClick::CorruptPartError, "UInt64 lane differs") do
      CrystalClick::CompactArrayNullableUInt64Mark.materialize_typed(
        type,
        streams,
        [1_u64],
        CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS),
        legacy_owner_charge,
        typed_output_preflight,
      )
    end
    owner_delivered.should be_false
  end
end
