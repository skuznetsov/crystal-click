require "./spec_helper"
require "./support/compact_part_writer_w264_fixture"
require "./support/compact_part_writer_w265_fixture"

class CrystalClick::CompressedFrameIndex
  class_property array_nullable_uint64_w285_reindex_probe_enabled = false
  class_property array_nullable_uint64_w285_reindex_probe_calls = 0

  def initialize(data : Bytes, limits : CrystalClick::CompressedStreamLimits, budget : CrystalClick::CompressedStreamBudget)
    if CompressedFrameIndex.array_nullable_uint64_w285_reindex_probe_enabled
      CompressedFrameIndex.array_nullable_uint64_w285_reindex_probe_calls += 1
    end
    previous_def
  end
end

class CrystalClick::BinaryBulkStream
  def array_nullable_uint64_w285_authenticated_window_owner? : Bool
    !@authenticated_window_owner.nil?
  end
end

class CrystalClick::CompactBinaryBulkLaneBuilder
  class_property array_nullable_uint64_w285_borrow_probe_enabled = false
  class_property array_nullable_uint64_w285_borrowed_build_roles = [] of String

  def build : CrystalClick::BinaryBulkStream
    stream = previous_def
    if CompactBinaryBulkLaneBuilder.array_nullable_uint64_w285_borrow_probe_enabled && @borrowed_window_owner
      unless stream.array_nullable_uint64_w285_authenticated_window_owner?
        raise CrystalClick::CorruptPartError.new("authenticated Compact lane lost its physical window owner")
      end
      CompactBinaryBulkLaneBuilder.array_nullable_uint64_w285_borrowed_build_roles << String.new(@role.to_slice)
    end
    stream
  end
end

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
  it "borrows three authenticated MRK4 lanes without rebuilding frame geometry" do
    root = File.tempname("crystal-click-array-nullable-uint64-borrow-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      CompactPartWriterW265Fixture.write(part_path)
      table = CrystalClick::CompactPartTable.open_selected_typed([part_path], ["arr"])

      CrystalClick::CompressedFrameIndex.array_nullable_uint64_w285_reindex_probe_calls = 0
      CrystalClick::CompressedFrameIndex.array_nullable_uint64_w285_reindex_probe_enabled = true
      CrystalClick::CompactBinaryBulkLaneBuilder.array_nullable_uint64_w285_borrowed_build_roles.clear
      CrystalClick::CompactBinaryBulkLaneBuilder.array_nullable_uint64_w285_borrow_probe_enabled = true
      actual = [] of Array(UInt64?)
      begin
        table.scan_typed(batch_rows: 1) do |batch|
          actual << batch.array_nullable_uint64s_for("arr")[0].to_a
        end
      ensure
        CrystalClick::CompressedFrameIndex.array_nullable_uint64_w285_reindex_probe_enabled = false
        CrystalClick::CompactBinaryBulkLaneBuilder.array_nullable_uint64_w285_borrow_probe_enabled = false
      end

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
      CrystalClick::CompressedFrameIndex.array_nullable_uint64_w285_reindex_probe_calls.should eq(0)
      CrystalClick::CompactBinaryBulkLaneBuilder.array_nullable_uint64_w285_borrowed_build_roles.size.should eq(12)
      CrystalClick::CompactBinaryBulkLaneBuilder.array_nullable_uint64_w285_borrowed_build_roles.uniq.sort.should eq([
        "root.elements.nested.data",
        "root.elements.nulls",
        "root.sizes",
      ])
    ensure
      CrystalClick::CompressedFrameIndex.array_nullable_uint64_w285_reindex_probe_enabled = false
      CrystalClick::CompactBinaryBulkLaneBuilder.array_nullable_uint64_w285_borrow_probe_enabled = false
      FileUtils.rm_rf(root)
    end
  end

  it "rejects a late array-frame checksum change after retaining an earlier typed row" do
    root = File.tempname("crystal-click-array-nullable-uint64-late-checksum-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      CompactPartWriterW265Fixture.write(part_path)

      physical = CrystalClick::CompactPartPhysicalContext.open(part_path)
      first_window = physical.read_window("arr", 0, 1)
      first_shard = first_window.granules.first.shards.find do |shard|
        shard.logical_end > shard.logical_start
      end || raise "first Array(Nullable(UInt64)) mark has no nonempty lane"
      first_bounds = physical.frame_index.touched_frame_bounds(first_shard.logical_start, first_shard.logical_end)

      late_mark = physical.granule_count - 1
      late_window = physical.read_window("arr", late_mark, 1)
      late_shard = late_window.granules.first.shards.find do |shard|
        shard.logical_end > shard.logical_start
      end || raise "late Array(Nullable(UInt64)) mark has no nonempty lane"
      late_bounds = physical.frame_index.touched_frame_bounds(late_shard.logical_start, late_shard.logical_end)
      late_frame = physical.frame_index.frames[late_bounds[1] - 1]
      late_frame.compressed_offset.should be > physical.frame_index.frames[first_bounds[1] - 1].compressed_offset

      table = CrystalClick::CompactPartTable.open_selected_typed([part_path], ["arr"])
      data_path = File.join(part_path, "data.bin")
      original = File.read(data_path).to_slice.dup
      retained_row = [] of UInt64?
      callbacks = 0
      error = expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
        table.scan_typed(batch_rows: 1) do |batch|
          retained_row = batch.array_nullable_uint64s_for("arr")[0].to_a if callbacks == 1
          callbacks += 1
          if callbacks == 2
            mutated = File.read(data_path).to_slice.dup
            checksum_offset = late_frame.compressed_offset.to_i
            mutated[checksum_offset] = mutated[checksum_offset] ^ 0x01_u8
            File.open(data_path, "wb") { |file| file.write(mutated) }
          end
        end
      end
      error.message.not_nil!.should contain("checksum mismatch")
      callbacks.should be < CompactPartWriterW264Fixture::ROW_COUNT
      retained_row.should eq([nil] of UInt64?)
    ensure
      # The directory is test-owned; cleanup also removes any checksum-mutated
      # fixture left by an assertion failure.
      FileUtils.rm_rf(root)
    end
  end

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
