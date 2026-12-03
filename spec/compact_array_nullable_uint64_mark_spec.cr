require "./spec_helper"
require "./support/compact_part_writer_w264_fixture"
require "./support/compact_part_writer_w265_fixture"

class CrystalClick::CompressedFrameIndex
  class_property array_nullable_uint64_w285_reindex_probe_enabled = false
  class_property array_nullable_uint64_w285_reindex_probe_calls = 0
  class_property array_nullable_uint64_pair_reindex_probe_enabled = false
  class_property array_nullable_uint64_pair_reindex_probe_calls = 0
  class_property array_nullable_uint64_pair_geometry_probe_enabled = false
  class_property array_nullable_uint64_pair_geometry_calls = 0

  def initialize(data : Bytes, limits : CrystalClick::CompressedStreamLimits, budget : CrystalClick::CompressedStreamBudget)
    if CompressedFrameIndex.array_nullable_uint64_w285_reindex_probe_enabled
      CompressedFrameIndex.array_nullable_uint64_w285_reindex_probe_calls += 1
    end
    if CompressedFrameIndex.array_nullable_uint64_pair_reindex_probe_enabled
      CompressedFrameIndex.array_nullable_uint64_pair_reindex_probe_calls += 1
    end
    previous_def
  end

  def validate_data_geometry!(data : Bytes, limits : CrystalClick::CompressedStreamLimits, budget : CrystalClick::CompressedStreamBudget) : Nil
    if CompressedFrameIndex.array_nullable_uint64_pair_geometry_probe_enabled
      CompressedFrameIndex.array_nullable_uint64_pair_geometry_calls += 1
    end
    previous_def
  end
end

module CrystalClick
  class CompactPartPhysicalContext
    class_property array_nullable_uint64_pair_probe_enabled = false
    class_property array_nullable_uint64_pair_context_opens = 0

    def self.open(
      part_path : String,
      budget : CompressedStreamBudget = CompressedStreamBudget.read_default,
    ) : CompactPartPhysicalContext
      if CompactPartPhysicalContext.array_nullable_uint64_pair_probe_enabled
        CompactPartPhysicalContext.array_nullable_uint64_pair_context_opens += 1
      end
      previous_def
    end
  end
end

module CrystalClick::MMapDataSource
  class_property array_nullable_uint64_pair_probe_enabled = false
  class_property array_nullable_uint64_pair_transient_maps = 0

  def self.with_file(
    path : String,
    expected_size : Int64,
    max_size : Int64,
    retained_mapping_cache : CrystalClick::CompactRetainedDataMappingCache? = nil,
    & : Bytes ->
  ) : Nil
    if MMapDataSource.array_nullable_uint64_pair_probe_enabled && File.basename(path) == "data.bin"
      MMapDataSource.array_nullable_uint64_pair_transient_maps += 1
    end
    previous_def(path, expected_size, max_size, retained_mapping_cache) { |bytes| yield bytes }
  end
end

class CrystalClick::CompactRetainedDataMapping
  class_property array_nullable_uint64_pair_probe_enabled = false
  class_property array_nullable_uint64_pair_mapping_opens = 0
  class_property array_nullable_uint64_pair_mapping_closes = 0

  def initialize(
    data_path : String,
    data_size : Int64,
    budget : CrystalClick::CompressedStreamBudget,
    charge_once_per_scan : Bool = false,
  )
    if CompactRetainedDataMapping.array_nullable_uint64_pair_probe_enabled
      CompactRetainedDataMapping.array_nullable_uint64_pair_mapping_opens += 1
    end
    previous_def
  end

  def close : Nil
    if CompactRetainedDataMapping.array_nullable_uint64_pair_probe_enabled
      CompactRetainedDataMapping.array_nullable_uint64_pair_mapping_closes += 1
    end
    previous_def
  end
end

class CrystalClick::BinaryBulkStream
  def array_nullable_uint64_w285_authenticated_window_owner? : Bool
    !@authenticated_window_owner.nil?
  end

  def self.row_each_borrow(bytes : Bytes, owner : CrystalClick::CompactPartPhysicalWindow) : CrystalClick::BinaryBulkStream
    borrow_authenticated_window_event(bytes, [0_u64, bytes.size.to_u64], owner)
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

class CrystalClick::CompactArrayNullableUInt64Mark
  def array_nullable_uint64_w290_lane_owner? : Bool
    @streams.is_a?(CompactArrayNullableUInt64LaneOwner)
  end
end

struct CrystalClick::CompactArrayNullableUInt64View
  def array_nullable_uint64_w290_lane_owner? : Bool
    @owner.array_nullable_uint64_w290_lane_owner?
  end
end

struct CrystalClick::WidePartTableBatch
  def array_nullable_uint64_w290_sidecar_present? : Bool
    !@batch_sidecar.nil?
  end
end

class CrystalClick::CompactArrayNullableUInt64Mark
  class_property array_nullable_uint64_w286_size_decode_probe_enabled = false
  class_property array_nullable_uint64_w286_size_decode_probe_calls = 0

  private def self.read_u64_le(bytes : Bytes, offset : Int) : UInt64
    if CompactArrayNullableUInt64Mark.array_nullable_uint64_w286_size_decode_probe_enabled
      CompactArrayNullableUInt64Mark.array_nullable_uint64_w286_size_decode_probe_calls += 1
    end
    previous_def(bytes, offset)
  end

  def array_nullable_uint64_w286_legacy_rows_materialized? : Bool
    mutex = @legacy_rows_mutex.get
    mutex ? mutex.synchronize { !@legacy_rows.nil? } : false
  end
end

struct CrystalClick::CompactArrayNullableUInt64View
  def array_nullable_uint64_w286_legacy_rows_materialized? : Bool
    @owner.array_nullable_uint64_w286_legacy_rows_materialized?
  end
end

class CrystalClick::CompactArrayNullableUInt64CensusProbe
  def self.materialize(
    type : BinaryDataType,
    streams : BinaryBulkStreams,
    rows_per_mark : Array(UInt64),
    budget : BinaryCodecBudget,
    legacy_owner_charge : Proc(UInt64, UInt64, Nil),
    typed_output_preflight : Proc(UInt64, Nil),
  ) : CompactArrayNullableUInt64Mark
    CompactArrayNullableUInt64Mark.materialize_normalized_typed(
      type,
      streams,
      rows_per_mark,
      budget,
      legacy_owner_charge,
      typed_output_preflight,
    )
  end
end

describe "Compact direct Array(Nullable(UInt64)) marks" do
  it "uses the direct typed array path without rebuilding frame geometry or lane streams" do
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
      CrystalClick::CompactArrayNullableUInt64Mark.array_nullable_uint64_w286_size_decode_probe_calls = 0
      CrystalClick::CompactArrayNullableUInt64Mark.array_nullable_uint64_w286_size_decode_probe_enabled = true
      actual = [] of Array(UInt64?)
      begin
        table.scan_typed(batch_rows: 1) do |batch|
          actual << batch.array_nullable_uint64s_for("arr")[0].to_a
        end
      ensure
        CrystalClick::CompressedFrameIndex.array_nullable_uint64_w285_reindex_probe_enabled = false
        CrystalClick::CompactBinaryBulkLaneBuilder.array_nullable_uint64_w285_borrow_probe_enabled = false
        CrystalClick::CompactArrayNullableUInt64Mark.array_nullable_uint64_w286_size_decode_probe_enabled = false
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
      CrystalClick::CompactArrayNullableUInt64Mark.array_nullable_uint64_w286_size_decode_probe_calls.should eq(8)
      CrystalClick::CompactBinaryBulkLaneBuilder.array_nullable_uint64_w285_borrowed_build_roles.should be_empty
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
      retained_view = nil.as(CrystalClick::CompactArrayNullableUInt64View?)
      retained_row = nil.as(CrystalClick::CompactArrayNullableUInt64View::Row?)
      callbacks = 0
      error = expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
        table.scan_typed(batch_rows: 1) do |batch|
          if callbacks == 1
            retained_view = batch.array_nullable_uint64_view_for("arr")
            retained_view.not_nil!.array_nullable_uint64_w286_legacy_rows_materialized?.should be_false
            retained_row = retained_view.not_nil![0]
          end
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
      retained_row.not_nil!.to_a.should eq([nil] of UInt64?)
      retained_view.not_nil!.array_nullable_uint64_w286_legacy_rows_materialized?.should be_false
    ensure
      # The directory is test-owned; cleanup also removes any checksum-mutated
      # fixture left by an assertion failure.
      FileUtils.rm_rf(root)
    end
  end

  it "revalidates a retained pair mapping before the next sparse callback" do
    [
      {"checksum", "checksum mismatch"},
      {"geometry", "compressed data frame geometry changed"},
      {"identity", "Compact data source changed"},
    ].each do |mutation, expected_message|
      root = File.tempname("crystal-click-array-nullable-uint64-pair-#{mutation}-")
      part_path = File.join(root, "all_1_1_0")
      begin
        Dir.mkdir(root)
        CompactPartWriterW265Fixture.write(part_path)
        data_path = File.join(part_path, "data.bin")
        stable_mtime = Time.unix(1_700_000_000)
        File.utime(stable_mtime, stable_mtime, data_path)
        original_data = File.read(data_path).to_slice.dup
        admitted_info = File.info(data_path)
        physical = CrystalClick::CompactPartPhysicalContext.open(part_path)
        selected_marks = [0, physical.granule_count - 1]
        selected_intervals = [] of Tuple(Int64, Int64)
        selected_marks.each do |mark|
          ["u", "arr"].each do |column|
            physical.read_window(column, mark, 1).granules.each do |granule|
              granule.shards.each do |shard|
                if shard.logical_end > shard.logical_start
                  selected_intervals << {shard.logical_start, shard.logical_end}
                end
              end
            end
          end
        end

        late_mark = selected_marks.last
        late_window = physical.read_window("arr", late_mark, 1)
        late_shard = late_window.granules.first.shards.find do |shard|
          shard.logical_end > shard.logical_start
        end || raise "last Array(Nullable(UInt64)) mark has no nonempty lane"
        late_bounds = physical.frame_index.touched_frame_bounds(late_shard.logical_start, late_shard.logical_end)
        if mutation == "checksum"
          late_frame = physical.frame_index.frames[late_bounds[1] - 1]
        end

        unselected_mark = 1
        unselected_intervals = [] of Tuple(Int64, Int64)
        ["u", "arr"].each do |column|
          physical.read_window(column, unselected_mark, 1).granules.each do |granule|
            granule.shards.each do |shard|
              if shard.logical_end > shard.logical_start
                unselected_intervals << {shard.logical_start, shard.logical_end}
              end
            end
          end
        end
        if mutation == "geometry"
          unselected_frame = physical.frame_index.frames.find do |frame|
            unselected_intervals.any? do |start, finish|
              frame.logical_start < finish && frame.logical_end > start
            end && selected_intervals.none? do |start, finish|
              frame.logical_start < finish && frame.logical_end > start
            end
          end || raise "fixture has no unselected mark frame outside the sparse selection"
        end

        table = CrystalClick::CompactPartTable.open_selected_typed([part_path], ["u", "arr"])
        callbacks = 0
        error = expect_raises(CrystalClick::CorruptPartError, expected_message) do
          table.scan_typed_candidate_marks([[0, physical.granule_count - 1]]) do |batch|
            if callbacks == 0
              batch.source_row_offset.should eq(0_u64)
              case mutation
              when "checksum"
                mutated = original_data.dup
                checksum_offset = late_frame.not_nil!.compressed_offset.to_i
                mutated[checksum_offset] = mutated[checksum_offset] ^ 0x01_u8
                File.open(data_path, "r+") do |file|
                  file.seek(checksum_offset)
                  file.write_byte(mutated[checksum_offset])
                end
                File.utime(stable_mtime, stable_mtime, data_path)
                changed_info = File.info(data_path)
                changed_info.same_file?(admitted_info).should be_true
                changed_info.size.should eq(admitted_info.size)
                changed_info.modification_time.should eq(admitted_info.modification_time)
              when "geometry"
                mutated = original_data.dup
                geometry_offset = unselected_frame.not_nil!.compressed_offset.to_i +
                                  CrystalClick::CompressedBlock::CHECKSUM_SIZE + 5
                decoded_size = IO::ByteFormat::LittleEndian.decode(UInt32, mutated[geometry_offset, 4])
                IO::ByteFormat::LittleEndian.encode(decoded_size + 1_u32, mutated[geometry_offset, 4])
                File.open(data_path, "r+") do |file|
                  file.seek(geometry_offset)
                  file.write(mutated[geometry_offset, 4])
                end
                File.utime(stable_mtime, stable_mtime, data_path)
                changed_info = File.info(data_path)
                changed_info.same_file?(admitted_info).should be_true
                changed_info.size.should eq(admitted_info.size)
                changed_info.modification_time.should eq(admitted_info.modification_time)
              when "identity"
                replacement_path = File.join(root, "replacement.data")
                File.write(replacement_path, original_data)
                File.utime(stable_mtime, stable_mtime, replacement_path)
                File.rename(replacement_path, data_path)
                File.utime(stable_mtime, stable_mtime, data_path)
                changed_info = File.info(data_path)
                changed_info.same_file?(admitted_info).should be_false
                changed_info.size.should eq(admitted_info.size)
                changed_info.modification_time.should eq(admitted_info.modification_time)
              else
                raise "unknown retained-mapping mutation: #{mutation}"
              end
            end
            callbacks += 1
          end
        end
        error.message.not_nil!.should contain(expected_message)
        callbacks.should eq(1)
      ensure
        FileUtils.rm_rf(root)
      end
    end
  end

  it "charges one whole-file credit across a serial nullable-pair scan mapping" do
    root = File.tempname("crystal-click-array-nullable-uint64-pair-file-credit-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      CompactPartWriterW265Fixture.write(part_path)

      # Reader admission charges are deterministic for the same part. Leave
      # exactly one additional data-file allowance for the scan-owned mapping.
      limits = CrystalClick::CompressedStreamLimits.new
      admission_budget = CrystalClick::CompressedStreamBudget.new(limits)
      CrystalClick::CompactPartTable.open_selected_typed_with_transport_budget(
        [part_path], ["u", "arr"], admission_budget,
      )
      admission_file_bytes = admission_budget.file_byte_count
      data_size = File.size(File.join(part_path, "data.bin"))
      scan_budget = CrystalClick::CompressedStreamBudget.new(limits)
      precharged_bytes = limits.max_file_bytes - admission_file_bytes - data_size
      precharged_bytes.should be >= 0_i64
      scan_budget.reserve_file_bytes(precharged_bytes)
      table = CrystalClick::CompactPartTable.open_selected_typed_with_transport_budget(
        [part_path], ["u", "arr"], scan_budget,
      )
      scan_budget.file_byte_count.should eq(precharged_bytes + admission_file_bytes)
      scan_budget.preflight_file_bytes(data_size)

      CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_geometry_calls = 0
      CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_geometry_probe_enabled = true
      callbacks = 0
      table.scan_typed(batch_rows: 1) do |_batch|
        callbacks += 1
      end

      callbacks.should eq(CompactPartWriterW264Fixture::ROW_COUNT)
      scan_budget.file_byte_count.should eq(limits.max_file_bytes)
      CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_geometry_calls.should eq(
        CompactPartWriterW264Fixture::ROW_COUNT // CompactPartWriterW264Fixture::ROWS_PER_MARK * 2,
      )

      # A new scan owns a new mapping. It cannot reuse the completed scan's
      # one-file credit, and must fail before charging or delivering a row.
      before_fresh_mapping = scan_budget.charge_snapshot
      fresh_mapping_callbacks = 0
      expect_raises(CrystalClick::CorruptPartError, /file-byte limit exceeded/) do
        table.scan_typed(batch_rows: 1) do |_batch|
          fresh_mapping_callbacks += 1
        end
      end
      fresh_mapping_callbacks.should eq(0)
      after_fresh_mapping = scan_budget.charge_snapshot
      after_fresh_mapping.file_bytes.should eq(before_fresh_mapping.file_bytes)
      after_fresh_mapping.records.should eq(before_fresh_mapping.records)
      after_fresh_mapping.decoded_bytes.should eq(before_fresh_mapping.decoded_bytes)
      after_fresh_mapping.result_bytes.should eq(before_fresh_mapping.result_bytes)
      CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_geometry_calls.should eq(
        CompactPartWriterW264Fixture::ROW_COUNT // CompactPartWriterW264Fixture::ROWS_PER_MARK * 2,
      )
    ensure
      CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_geometry_probe_enabled = false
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

  it "probes per-column physical work for the ordinary UInt64 and nullable-array pair" do
    root = File.tempname("crystal-click-array-nullable-uint64-pair-probe-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      CompactPartWriterW265Fixture.write(part_path)

      [["u", "arr"], ["arr", "u"]].each do |columns|
        CrystalClick::CompactPartPhysicalContext.array_nullable_uint64_pair_context_opens = 0
        CrystalClick::MMapDataSource.array_nullable_uint64_pair_transient_maps = 0
        CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_mapping_opens = 0
        CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_mapping_closes = 0
        CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_reindex_probe_calls = 0
        CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_geometry_calls = 0

        CrystalClick::CompactPartPhysicalContext.array_nullable_uint64_pair_probe_enabled = true
        CrystalClick::MMapDataSource.array_nullable_uint64_pair_probe_enabled = true
        CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_probe_enabled = true
        CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_reindex_probe_enabled = true
        CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_geometry_probe_enabled = true
        actual_uint64 = [] of UInt64
        actual_arrays = [] of Array(UInt64?)
        begin
          table = CrystalClick::CompactPartTable.open_selected_typed([part_path], columns)
          CrystalClick::MMapDataSource.array_nullable_uint64_pair_transient_maps = 0
          CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_reindex_probe_calls = 0
          CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_geometry_calls = 0
          table.scan_typed(batch_rows: 1) do |batch|
            actual_uint64.concat(batch.values_for("u").to_a)
            batch.array_nullable_uint64_view_for("arr").each do |row|
              actual_arrays << row.to_a
            end
          end
        ensure
          CrystalClick::CompactPartPhysicalContext.array_nullable_uint64_pair_probe_enabled = false
          CrystalClick::MMapDataSource.array_nullable_uint64_pair_probe_enabled = false
          CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_probe_enabled = false
          CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_reindex_probe_enabled = false
          CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_geometry_probe_enabled = false
        end

        actual_uint64.should eq(CompactPartWriterW264Fixture.values_for("u").map(&.as_uint64))
        actual_arrays.should eq([
          [] of UInt64?,
          [nil] of UInt64?,
          [0_u64, nil, 5_u64],
          [] of UInt64?,
          [50_u64] of UInt64?,
          [nil, 0_u64],
          [42_u64, 42_u64, 42_u64],
          [1_u64],
        ])
        CrystalClick::CompactPartPhysicalContext.array_nullable_uint64_pair_context_opens.should eq(1)
        CrystalClick::MMapDataSource.array_nullable_uint64_pair_transient_maps.should eq(0)
        CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_mapping_opens.should eq(1)
        CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_mapping_closes.should eq(1)
        CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_reindex_probe_calls.should eq(0)
        CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_geometry_calls.should eq(8)
      end

      table = CrystalClick::CompactPartTable.open_selected_typed([part_path], ["u", "arr"])
      CrystalClick::MMapDataSource.array_nullable_uint64_pair_probe_enabled = true
      CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_probe_enabled = true
      CrystalClick::MMapDataSource.array_nullable_uint64_pair_transient_maps = 0
      CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_mapping_opens = 0
      CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_mapping_closes = 0
      callback_count = 0
      table.scan_typed_candidate_marks([[] of Int32]) { |_batch| callback_count += 1 }
      callback_count.should eq(0)
      CrystalClick::MMapDataSource.array_nullable_uint64_pair_transient_maps.should eq(0)
      CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_mapping_opens.should eq(0)
      CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_mapping_closes.should eq(0)

      callback_error = expect_raises(ArgumentError, /pair callback failure/) do
        table.scan_typed(batch_rows: 1) do |_batch|
          raise ArgumentError.new("pair callback failure")
        end
      end
      callback_error.message.should eq("pair callback failure")
      CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_mapping_opens.should eq(1)
      CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_mapping_closes.should eq(1)
      CrystalClick::MMapDataSource.array_nullable_uint64_pair_transient_maps.should eq(0)
    ensure
      CrystalClick::CompactPartPhysicalContext.array_nullable_uint64_pair_probe_enabled = false
      CrystalClick::MMapDataSource.array_nullable_uint64_pair_probe_enabled = false
      CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_probe_enabled = false
      CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_reindex_probe_enabled = false
      CrystalClick::CompressedFrameIndex.array_nullable_uint64_pair_geometry_probe_enabled = false
      FileUtils.rm_rf(root)
    end
  end

  it "streams immutable flat views in batch order and keeps a copied row alive" do
    root = File.tempname("crystal-click-array-nullable-uint64-flat-view-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      CompactPartWriterW265Fixture.write(part_path)
      table = CrystalClick::CompactPartTable.open_selected_typed([part_path], ["arr"])

      expected = [
        [] of UInt64?,
        [nil] of UInt64?,
        [0_u64, nil, 5_u64],
        [] of UInt64?,
        [50_u64] of UInt64?,
        [nil, 0_u64],
        [42_u64, 42_u64, 42_u64],
        [1_u64],
      ]
      actual = [] of Array(UInt64?)
      retained_views = [] of CrystalClick::CompactArrayNullableUInt64View
      retained_rows = [] of CrystalClick::CompactArrayNullableUInt64View::Row

      table.scan_typed(batch_rows: 1) do |batch|
        view = batch.array_nullable_uint64_view_for("arr")
        retained_views << view
        view.each do |row|
          actual << row.to_a
          retained_rows << row if row.size == 3 && retained_rows.empty?
        end
      end

      actual.should eq(expected)
      retained_views.size.should eq(8)
      retained_rows.size.should eq(1)
      retained_views.each { |view| view.size.should be > 0 }
      retained_views.clear
      GC.collect
      retained_rows[0].size.should eq(3)
      retained_rows[0].to_a.should eq([0_u64, nil, 5_u64])
    ensure
      FileUtils.rm_rf(root)
    end
  end

  {% if flag?(:unix) && !flag?(:without_mt) && (!flag?(:preview_mt) || flag?(:execution_context)) %}
    it "retains the coalesced owner through parallel acknowledgement, part removal, and GC" do
      root = File.tempname("crystal-click-array-nullable-uint64-parallel-owner-")
      part_path = File.join(root, "all_1_1_0")
      retained_row = nil.as(CrystalClick::CompactArrayNullableUInt64View::Row?)
      callbacks = 0
      begin
        Dir.mkdir(root)
        CompactPartWriterW265Fixture.write(part_path)
        table = CrystalClick::TypedPartTable.open_selected_typed([part_path], ["pk", "arr"])

        table.scan_typed_parallel(workers: 4, batch_rows: 1) do |batch|
          batch.array_nullable_uint64_w290_sidecar_present?.should be_false
          if batch.source_row_offset == 2_u64
            view = batch.array_nullable_uint64_view_for("arr")
            view.array_nullable_uint64_w290_lane_owner?.should be_true
            retained_row = view[0]
          end
          callbacks += 1
        end

        callbacks.should eq(8)
        retained_row.should_not be_nil
        FileUtils.rm_rf(root)
        GC.collect
        retained_row.not_nil!.to_a.should eq([0_u64, nil, 5_u64])
      ensure
        FileUtils.rm_rf(root)
      end
    end
  {% end %}

  it "defers legacy nested rows and preserves exact/generic mutable aliasing" do
    root = File.tempname("crystal-click-array-nullable-uint64-lazy-legacy-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      CompactPartWriterW265Fixture.write(part_path)
      table = CrystalClick::CompactPartTable.open_selected_typed([part_path], ["arr"])
      callbacks = 0

      table.scan_typed(batch_rows: 2) do |batch|
        next unless callbacks == 0
        callbacks += 1

        view = batch.array_nullable_uint64_view_for("arr")
        view.array_nullable_uint64_w286_legacy_rows_materialized?.should be_false
        batch.array_nullable_uint64_view_for("arr").array_nullable_uint64_w286_legacy_rows_materialized?.should be_false

        exact = batch.array_nullable_uint64s_for("arr")
        view.array_nullable_uint64_w286_legacy_rows_materialized?.should be_true
        generic = batch.array_nullable_numeric_values("arr", UInt64)
        exact[1].same?(generic[1]).should be_true
        exact[1] << UInt64::MAX
        generic[1].should eq([nil, UInt64::MAX])
      end

      callbacks.should eq(1)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "reads empty, NULL, zero, and UInt64::MAX rows through the borrowed lanes" do
    type = CrystalClick::StaticBinaryBulkColumnDeclaration.parse("Array(Nullable(UInt64))").not_nil!
    sizes = Bytes.new(24, 0_u8)
    [0_u64, 3_u64, 1_u64].each_with_index do |count, index|
      IO::ByteFormat::LittleEndian.encode(count, sizes[index * 8, 8])
    end
    nulls = Bytes[1_u8, 0_u8, 0_u8, 0_u8]
    data = Bytes.new(32, 0_u8)
    [0_u64, 0_u64, UInt64::MAX, UInt64::MAX].each_with_index do |value, index|
      IO::ByteFormat::LittleEndian.encode(value, data[index * 8, 8])
    end
    data_storage = Bytes.new(data.size + 9, 0x6d_u8)
    data_storage[1, data.size].copy_from(data)
    shifted_data = Bytes.new(data_storage.to_unsafe + 1, data.size, read_only: true)
    window = CrystalClick::CompactPartPhysicalWindow.new(
      CrystalClick::CompactMarkFormat::Mrk4,
      "payload",
      0,
      0_u64,
      [] of CrystalClick::CompactPartPhysicalGranule,
    )
    streams = CrystalClick::BinaryBulkStreams.new(1, {
      "root.elements.nested.data" => CrystalClick::BinaryBulkStream.row_each_borrow(shifted_data, window),
      "root.elements.nulls"       => CrystalClick::BinaryBulkStream.new(nulls, [0_u64, nulls.size.to_u64]),
      "root.sizes"                => CrystalClick::BinaryBulkStream.new(sizes, [0_u64, sizes.size.to_u64]),
    })
    owner_charge = {0_u64, 0_u64}
    CrystalClick::CompactArrayNullableUInt64Mark.array_nullable_uint64_w286_size_decode_probe_calls = 0
    mark = begin
      CrystalClick::CompactArrayNullableUInt64Mark.array_nullable_uint64_w286_size_decode_probe_enabled = true
      CrystalClick::CompactArrayNullableUInt64CensusProbe.materialize(
        type,
        streams,
        [3_u64],
        CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS),
        ->(elements : UInt64, present : UInt64) { owner_charge = {elements, present}; nil },
        ->(_bytes : UInt64) { nil },
      )
    ensure
      CrystalClick::CompactArrayNullableUInt64Mark.array_nullable_uint64_w286_size_decode_probe_enabled = false
    end

    CrystalClick::CompactArrayNullableUInt64Mark.array_nullable_uint64_w286_size_decode_probe_calls.should eq(6)
    owner_charge.should eq({4_u64, 3_u64})
    view = mark.view(0, 3)
    actual = [] of Array(UInt64?)
    view.each { |row| actual << row.to_a }
    actual.should eq([
      [] of UInt64?,
      [nil, 0_u64, UInt64::MAX],
      [UInt64::MAX],
    ])
    row = view[1]
    row[1].should eq(0_u64)
    expect_raises(IndexError) { row[-1] }
    expect_raises(IndexError) { row[3] }

    output = IO::Memory.new
    row.write_row_binary(output)
    output.size.should eq(20)
    output.to_slice[0, 3].should eq(Bytes[3_u8, 1_u8, 0_u8])
    output.to_slice[3, 8].should eq(data[8, 8])
    output.to_slice[11].should eq(0_u8)
    output.to_slice[12, 8].should eq(data[16, 8])

    partial = [] of UInt64?
    malformed = CrystalClick::CompactArrayNullableUInt64View::Row.new(mark, 3_u32, 2_u32)
    expect_raises(IndexError, /outside its mark/) do
      malformed.each { |value| partial << value }
    end
    partial.should eq([UInt64::MAX])
    output.clear
    expect_raises(IndexError, /outside its mark/) { malformed.write_row_binary(output) }
    output.size.should eq(10)
    output.to_slice[0, 2].should eq(Bytes[2_u8, 0_u8])
    output.to_slice[2, 8].should eq(data[24, 8])

    empty_invalid = CrystalClick::CompactArrayNullableUInt64View::Row.new(mark, UInt32::MAX, 0_u32)
    yielded = false
    empty_invalid.each { |_value| yielded = true }
    yielded.should be_false
    output.clear
    empty_invalid.write_row_binary(output)
    output.to_slice.should eq(Bytes[0_u8])

    oversized = CrystalClick::CompactArrayNullableUInt64View::Row.new(mark, 0_u32, UInt32::MAX)
    expect_raises(OverflowError) { oversized.each { |_value| } }
    output.clear
    expect_raises(OverflowError) { oversized.write_row_binary(output) }
    output.size.should eq(0)
    view.array_nullable_uint64_w286_legacy_rows_materialized?.should be_false
  end

  it "writes exact RowBinary across nullable chunk and VarUInt length boundaries" do
    nullable = CrystalClick::BinaryDataType.nullable(CrystalClick::BinaryDataType.primitive("UInt64"))
    type = CrystalClick::BinaryDataType.array(nullable)
    word = 0x0123_4567_89ab_cdef_u64
    rows = [
      Array(UInt64?).new(31, word),
      Array(UInt64?).new(32, word),
      Array(UInt64?).new(32, nil),
      Array(UInt64?).new(33, word),
      Array(UInt64?).new(130) { |index| word + index.to_u64 if index.odd? },
    ]
    lengths = [Bytes[31_u8], Bytes[32_u8], Bytes[32_u8], Bytes[33_u8], Bytes[0x82_u8, 1_u8]]
    values = rows.map do |row|
      children = row.map do |value|
        CrystalClick::BinaryValue.nullable(nullable, value.try { |scalar| CrystalClick::BinaryValue.uint64(scalar) })
      end
      CrystalClick::BinaryValue.array(type, children)
    end
    mark = CrystalClick::CompactArrayNullableUInt64Mark.materialize_typed(
      type,
      CrystalClick::BinaryBulkCodec.encode(type, [values]),
      [rows.size.to_u64],
      CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS),
      ->(_elements : UInt64, _present : UInt64) { nil },
      ->(_bytes : UInt64) { nil },
    )

    expected = IO::Memory.new
    rows.each_with_index do |row, index|
      expected.write(lengths[index])
      row.each do |value|
        if value.nil?
          expected.write_byte(1_u8)
        else
          expected.write_byte(0_u8)
          expected.write_bytes(value, IO::ByteFormat::LittleEndian)
        end
      end
    end
    output = IO::Memory.new
    view = mark.view(0, rows.size)
    view.each { |row| row.write_row_binary(output) }
    output.to_slice.should eq(expected.to_slice)
    view.array_nullable_uint64_w286_legacy_rows_materialized?.should be_false
  end

  it "uses the authenticated normalized census for an all-empty size map" do
    type = CrystalClick::StaticBinaryBulkColumnDeclaration.parse("Array(Nullable(UInt64))").not_nil!
    owner = CrystalClick::CompactPartPhysicalWindow.new(
      CrystalClick::CompactMarkFormat::Mrk4,
      "payload",
      0,
      0_u64,
      [] of CrystalClick::CompactPartPhysicalGranule,
    )
    sizes = Bytes.new(16, 0_u8)
    size_lane = Bytes.new(sizes.to_unsafe, sizes.size, read_only: true)
    empty_storage = Bytes.new(0)
    empty = Bytes.new(empty_storage.to_unsafe, empty_storage.size, read_only: true)
    streams = CrystalClick::BinaryBulkStreams.new(1, {
      "root.elements.nested.data" => CrystalClick::BinaryBulkStream.row_each_borrow(empty, owner),
      "root.elements.nulls"       => CrystalClick::BinaryBulkStream.row_each_borrow(empty, owner),
      "root.sizes"                => CrystalClick::BinaryBulkStream.row_each_borrow(size_lane, owner),
    })
    CrystalClick::CompactArrayNullableUInt64Mark.array_nullable_uint64_w286_size_decode_probe_calls = 0
    CrystalClick::CompactArrayNullableUInt64Mark.array_nullable_uint64_w286_size_decode_probe_enabled = true
    mark = begin
      CrystalClick::CompactArrayNullableUInt64CensusProbe.materialize(
        type,
        streams,
        [2_u64],
        CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS),
        ->(_elements : UInt64, _present : UInt64) { nil },
        ->(_bytes : UInt64) { nil },
      )
    ensure
      CrystalClick::CompactArrayNullableUInt64Mark.array_nullable_uint64_w286_size_decode_probe_enabled = false
    end

    mark.element_count.should eq(0_u64)
    mark.present_count.should eq(0_u64)
    mark.row_offsets.to_a.should eq([0_u32, 0_u32, 0_u32])
    CrystalClick::CompactArrayNullableUInt64Mark.array_nullable_uint64_w286_size_decode_probe_calls.should eq(2)
    rows = [] of Array(UInt64?)
    mark.view(0, 2).each { |row| rows << row.to_a }
    rows.should eq([[] of UInt64?, [] of UInt64?])
  end

  it "keeps MRK3 Array(Nullable(UInt64)) scans on the recursive reader" do
    root = File.tempname("crystal-click-array-nullable-uint64-mrk3-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      CompactPartWriterW265Fixture.write(part_path, mark_format: CrystalClick::CompactMarkFormat::Mrk3)
      CrystalClick::CompactPartPhysicalContext.array_nullable_uint64_pair_context_opens = 0
      CrystalClick::CompactPartPhysicalContext.array_nullable_uint64_pair_probe_enabled = true
      CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_mapping_opens = 0
      CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_probe_enabled = true
      table = CrystalClick::CompactPartTable.open_selected_typed([part_path], ["arr", "u"])

      actual = [] of Array(UInt64?)
      actual_uint64 = [] of UInt64
      CrystalClick::CompactBinaryBulkColumnReader.array_nullable_uint64_w281_binary_value_probe_calls = 0
      CrystalClick::CompactBinaryBulkColumnReader.array_nullable_uint64_w281_binary_value_probe_enabled = true
      begin
        table.scan_typed(batch_rows: 1) do |batch|
          actual << batch.array_nullable_uint64s_for("arr")[0].to_a
          actual_uint64.concat(batch.values_for("u").to_a)
        end
      ensure
        CrystalClick::CompactBinaryBulkColumnReader.array_nullable_uint64_w281_binary_value_probe_enabled = false
        CrystalClick::CompactPartPhysicalContext.array_nullable_uint64_pair_probe_enabled = false
        CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_probe_enabled = false
      end

      CrystalClick::CompactPartPhysicalContext.array_nullable_uint64_pair_context_opens.should eq(2)
      CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_mapping_opens.should eq(0)
      CrystalClick::CompactBinaryBulkColumnReader.array_nullable_uint64_w281_binary_value_probe_calls.should be > 0
      actual_uint64.should eq(CompactPartWriterW264Fixture.values_for("u").map(&.as_uint64))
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
      CrystalClick::CompactPartPhysicalContext.array_nullable_uint64_pair_probe_enabled = false
      CrystalClick::CompactRetainedDataMapping.array_nullable_uint64_pair_probe_enabled = false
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

  it "uses bounded null-map words and preserves malformed-input precedence" do
    type = CrystalClick::StaticBinaryBulkColumnDeclaration.parse("Array(Nullable(UInt64))").not_nil!
    cases = [
      {
        sizes:     [8_u64],
        nulls:     Bytes[0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 2_u8, 0_u8, 0_u8],
        data_size: 64,
        error:     "null-map flag",
      },
      {
        sizes:     [9_u64],
        nulls:     Bytes[0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 2_u8],
        data_size: 72,
        error:     "null-map flag",
      },
      {
        sizes:     [2_u64],
        nulls:     Bytes[2_u8],
        data_size: 16,
        error:     "null-map flag",
      },
      {
        sizes:     [1_u64, Int32::MAX.to_u64 - 1_u64],
        nulls:     Bytes[2_u8],
        data_size: 8,
        error:     "null-map flag",
      },
      {
        sizes:     [1_u64],
        nulls:     Bytes[0_u8, 2_u8],
        data_size: 8,
        error:     "null lane differs",
      },
    ]

    cases.each do |test_case|
      size_bytes = Bytes.new(test_case[:sizes].size * 8, 0_u8)
      test_case[:sizes].each_with_index do |count, index|
        IO::ByteFormat::LittleEndian.encode(count, size_bytes[index * 8, 8])
      end
      data = Bytes.new(test_case[:data_size], 0_u8)
      streams = CrystalClick::BinaryBulkStreams.new(1, {
        "root.elements.nested.data" => CrystalClick::BinaryBulkStream.new(data, [0_u64, data.size.to_u64]),
        "root.elements.nulls"       => CrystalClick::BinaryBulkStream.new(test_case[:nulls], [0_u64, test_case[:nulls].size.to_u64]),
        "root.sizes"                => CrystalClick::BinaryBulkStream.new(size_bytes, [0_u64, size_bytes.size.to_u64]),
      })
      owner_delivered = false

      expect_raises(CrystalClick::CorruptPartError, test_case[:error]) do
        CrystalClick::CompactArrayNullableUInt64Mark.materialize_typed(
          type,
          streams,
          [test_case[:sizes].size.to_u64],
          CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS),
          ->(_elements : UInt64, _present : UInt64) { owner_delivered = true; nil },
          ->(_bytes : UInt64) { nil },
        )
      end
      owner_delivered.should be_false
    end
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
