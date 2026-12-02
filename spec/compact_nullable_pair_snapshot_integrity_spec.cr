require "./spec_helper"
require "./support/compact_part_writer_w264_fixture"
require "./support/compact_part_writer_w265_fixture"

class CrystalClick::CompressedFrameIndex
  @@compact_snapshot_geometry_passes = Atomic(Int32).new(0)

  def self.compact_snapshot_geometry_passes : Int32
    @@compact_snapshot_geometry_passes.get
  end

  def self.reset_compact_snapshot_geometry_passes! : Nil
    @@compact_snapshot_geometry_passes.set(0)
  end

  def validate_data_geometry!(
    data : Bytes,
    limits : CrystalClick::CompressedStreamLimits,
    budget : CrystalClick::CompressedStreamBudget,
  ) : Nil
    @@compact_snapshot_geometry_passes.add(1)
    previous_def(data, limits, budget)
  end
end

class CrystalClick::CompactNullablePairSnapshotImage
  def self.snapshot_spec_worker_local_budget_safe?(
    context : CrystalClick::CompactPartPhysicalContext,
    limits : CrystalClick::CompressedStreamLimits,
    prepared : CrystalClick::CompressedStreamBudget::ChargeSnapshot,
  ) : Bool
    worker_local_budget_safe?(context, limits, prepared)
  end
end

private SNAPSHOT_EXPECTED_ROWS = [
  {0_u64, [] of UInt64?},
  {1_u64, [nil] of UInt64?},
  {UInt64::MAX, [0_u64, nil, 5_u64] of UInt64?},
  {42_u64, [] of UInt64?},
  {9007199254740993_u64, [50_u64] of UInt64?},
  {7_u64, [nil, 0_u64] of UInt64?},
  {123456789_u64, [42_u64, 42_u64, 42_u64] of UInt64?},
  {108_u64, [1_u64] of UInt64?},
]

private SNAPSHOT_WORKER_COUNTS = {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}[1]{% else %}[1, 4]{% end %}

private SNAPSHOT_GROUP_MARK_COUNT       =            48
private SNAPSHOT_GROUP_ROWS_PER_MARK    =             2
private SNAPSHOT_GROUP_U_BASE           = 8_100_000_u64
private SNAPSHOT_GROUP_KEY_BASE         = 9_100_000_u64
private SNAPSHOT_GROUP_PARALLEL_WORKERS = {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}1{% else %}4{% end %}

private def with_snapshot_nullable_pair_parts(&)
  root = File.tempname("crystal-click-compact-nullable-pair-snapshot-")
  Dir.mkdir(root)
  begin
    snapshot_part = CompactPartWriterW265Fixture.write(File.join(root, "snapshot_1_1_0"))
    live_part = CompactPartWriterW265Fixture.write(File.join(root, "live_1_1_0"))
    yield snapshot_part, live_part
  ensure
    FileUtils.rm_rf(root)
  end
end

private def with_large_snapshot_nullable_pair_part(&)
  root = File.tempname("crystal-click-compact-nullable-pair-snapshot-groups-")
  Dir.mkdir(root)
  begin
    yield write_large_snapshot_nullable_pair_part(File.join(root, "snapshot_1_1_0"))
  ensure
    FileUtils.rm_rf(root)
  end
end

private def write_large_snapshot_nullable_pair_part(destination : String) : String
  row_count = SNAPSHOT_GROUP_MARK_COUNT * SNAPSHOT_GROUP_ROWS_PER_MARK
  keys = Slice(UInt64).new(row_count) { |index| SNAPSHOT_GROUP_KEY_BASE + index.to_u64 }
  uint64_type = CrystalClick::BinaryDataType.primitive("UInt64")
  nullable_type = CrystalClick::BinaryDataType.nullable(uint64_type)
  array_type = CrystalClick::BinaryDataType.array(nullable_type)

  uint64_values = Array(CrystalClick::BinaryValue).new(row_count) do |row_index|
    CrystalClick::BinaryValue.uint64(SNAPSHOT_GROUP_U_BASE + row_index.to_u64)
  end
  array_values = Array(CrystalClick::BinaryValue).new(row_count) do |row_index|
    children = snapshot_group_payload(row_index).map do |value|
      if scalar = value
        CrystalClick::BinaryValue.nullable(nullable_type, CrystalClick::BinaryValue.uint64(scalar))
      else
        CrystalClick::BinaryValue.nullable(nullable_type)
      end
    end
    CrystalClick::BinaryValue.array(array_type, children)
  end

  columns = [
    CrystalClick::CompactPartColumn.binary_bulk("u", uint64_type, uint64_values.each_slice(2).map(&.to_a).to_a),
    CrystalClick::CompactPartColumn.binary_bulk("arr", array_type, array_values.each_slice(2).map(&.to_a).to_a),
  ]
  CrystalClick::CompactPartWriter.write_uint64_columns(
    destination,
    "pk",
    keys,
    columns,
    rows_per_mark: SNAPSHOT_GROUP_ROWS_PER_MARK,
    frame_bytes: 32,
    mark_format: CrystalClick::CompactMarkFormat::Mrk4,
  )
end

private def snapshot_group_payload(row_index : Int) : Array(UInt64?)
  value = SNAPSHOT_GROUP_U_BASE + row_index.to_u64 * 100_u64
  if row_index.even?
    [nil, value, value + 1_u64, value + 2_u64] of UInt64?
  else
    [value, nil, value + 1_u64, value + 2_u64] of UInt64?
  end
end

private def snapshot_group_expected_rows : Array({UInt64, Array(UInt64?)})
  row_count = SNAPSHOT_GROUP_MARK_COUNT * SNAPSHOT_GROUP_ROWS_PER_MARK
  Array({UInt64, Array(UInt64?)}).new(row_count) do |row_index|
    {SNAPSHOT_GROUP_U_BASE + row_index.to_u64, snapshot_group_payload(row_index)}
  end
end

private def snapshot_group_expected_batches : Array({Int32, UInt64, UInt64, Int32})
  Array({Int32, UInt64, UInt64, Int32}).new(36) do |index|
    group_index, within_group = index.divmod(3)
    offset = (group_index * 8 + within_group * 3).to_u64
    row_count = within_group == 2 ? 2_i32 : 3_i32
    {0_i32, offset, offset, row_count}
  end
end

private def assert_large_snapshot_scan!(snapshot, workers : Int, expected : Array({UInt64, Array(UInt64?)})) : Nil
  rows = [] of {UInt64, Array(UInt64?)}
  batches = [] of {Int32, UInt64, UInt64, Int32}
  retained_row = nil.as(CrystalClick::CompactArrayNullableUInt64View::Row?)

  snapshot.scan(workers, batch_rows: 3) do |batch|
    batch.part_index.should eq(0)
    batches << {batch.part_index, batch.part_row_offset, batch.source_row_offset, batch.row_count}
    batch.each do |key, payload_row|
      retained_row ||= payload_row if payload_row.size > 1
      rows << {key, payload_row.to_a}
    end
  end

  rows.should eq(expected)
  batches.should eq(snapshot_group_expected_batches)
  GC.collect
  retained_row.not_nil!.to_a.should eq(expected.first[1])
  nil
end

private def collect_snapshot_nullable_pair_rows(snapshot, workers : Int, batch_rows : Int = 2)
  rows = [] of {UInt64, Array(UInt64?)}
  snapshot.scan(workers, batch_rows: batch_rows) do |batch|
    batch.each do |key, row|
      rows << {key, row.to_a}
    end
  end
  rows
end

private def corrupt_late_snapshot_array_frame_and_reseal!(
  part : String,
  mark_index : Int32 = 3,
  verify_prefix_boundary : Bool = false,
) : Nil
  physical = CrystalClick::CompactPartPhysicalContext.open(part)
  granule = physical.read_window("arr", mark_index, 1).granules.first
  shard = granule.shards.reverse_each.find { |lane| lane.logical_end > lane.logical_start } ||
          raise "fixture has no nonempty array lane in its final mark"
  frame_bounds = physical.frame_index.touched_frame_bounds(shard.logical_start, shard.logical_end)
  frame_offset = physical.frame_index.frames[frame_bounds[1] - 1].compressed_offset

  if verify_prefix_boundary
    (0...mark_index).each do |prior_mark|
      ["u", "arr"].each do |column|
        prior = physical.read_window(column, prior_mark, 1).granules.first
        prior.shards.each do |prior_shard|
          next if prior_shard.logical_end <= prior_shard.logical_start
          bounds = physical.frame_index.touched_frame_bounds(prior_shard.logical_start, prior_shard.logical_end)
          (bounds[0]...bounds[1]).each do |frame_index|
            if physical.frame_index.frames[frame_index].compressed_offset == frame_offset
              raise "corrupt frame is also touched by a selected prefix mark"
            end
          end
        end
      end
    end
  end

  path = File.join(part, "data.bin")
  bytes = writable_file_bytes(path)
  bytes[frame_offset.to_i] ^= 1_u8
  File.open(path, "wb") { |file| file.write(bytes) }
  reseal_snapshot_data_manifest!(part)
  nil
end

private def reseal_snapshot_data_manifest!(part : String) : Nil
  checksums = CrystalClick::PartChecksums.open(part)
  records = checksums.entries.map do |name, entry|
    if name == "data.bin"
      bytes = writable_file_bytes(File.join(part, name))
      CrystalClick::PartWriterInfrastructure::ChecksumRecord.new(
        name,
        bytes.size.to_u64,
        CrystalClick::CityHashV1.file_hash(bytes),
        entry.compressed,
        entry.uncompressed_size,
        entry.uncompressed_hash,
      )
    else
      CrystalClick::PartWriterInfrastructure::ChecksumRecord.new(
        name,
        entry.physical_size,
        entry.file_hash,
        entry.compressed,
        entry.uncompressed_size,
        entry.uncompressed_hash,
      )
    end
  end
  CrystalClick::PartWriterInfrastructure::PartChecksumsWriter.write(part, records)
end

describe "Compact nullable-pair private snapshots" do
  it "requires the remaining record headroom for a worker-local budget" do
    with_large_snapshot_nullable_pair_part do |snapshot_part|
      context = CrystalClick::CompactPartPhysicalContext.open(snapshot_part)
      prepared = CrystalClick::CompressedStreamBudget::ChargeSnapshot.new(17_i64, 7_i64, 13_i64, 11_i64)
      marks = context.granule_count.to_i128
      record_work = marks * 12
      decoded_work = context.frame_index.logical_size.to_i128 +
                     marks * 8 * context.frame_index.frames.max_of(&.decompressed_size).to_i128

      exact_record_limit = CrystalClick::CompressedStreamLimits.new(
        max_records: (prepared.records.to_i128 + record_work).to_i,
      )
      short_record_limit = CrystalClick::CompressedStreamLimits.new(
        max_records: (prepared.records.to_i128 + record_work - 1).to_i,
      )
      exact_result_limit = CrystalClick::CompressedStreamLimits.new(
        max_result_bytes: (prepared.result_bytes + context.frame_index.logical_size).to_i,
      )
      short_result_limit = CrystalClick::CompressedStreamLimits.new(
        max_result_bytes: (prepared.result_bytes + context.frame_index.logical_size - 1).to_i,
      )
      exact_decoded_limit = CrystalClick::CompressedStreamLimits.new(
        max_decoded_bytes: (prepared.decoded_bytes.to_i128 + decoded_work).to_i,
      )
      short_decoded_limit = CrystalClick::CompressedStreamLimits.new(
        max_decoded_bytes: (prepared.decoded_bytes.to_i128 + decoded_work - 1).to_i,
      )

      CrystalClick::CompactNullablePairSnapshotImage.snapshot_spec_worker_local_budget_safe?(
        context,
        exact_record_limit,
        prepared,
      ).should be_true
      CrystalClick::CompactNullablePairSnapshotImage.snapshot_spec_worker_local_budget_safe?(
        context,
        short_record_limit,
        prepared,
      ).should be_false
      CrystalClick::CompactNullablePairSnapshotImage.snapshot_spec_worker_local_budget_safe?(
        context,
        exact_result_limit,
        prepared,
      ).should be_true
      CrystalClick::CompactNullablePairSnapshotImage.snapshot_spec_worker_local_budget_safe?(
        context,
        short_result_limit,
        prepared,
      ).should be_false
      CrystalClick::CompactNullablePairSnapshotImage.snapshot_spec_worker_local_budget_safe?(
        context,
        exact_decoded_limit,
        prepared,
      ).should be_true
      CrystalClick::CompactNullablePairSnapshotImage.snapshot_spec_worker_local_budget_safe?(
        context,
        short_decoded_limit,
        prepared,
      ).should be_false
    end
  end

  it "reuses one captured image across worker counts after the live file is truncated" do
    with_snapshot_nullable_pair_parts do |snapshot_part, live_part|
      table = CrystalClick::TypedPartTable.open_selected_typed([snapshot_part], ["u", "arr"])
      live_table = CrystalClick::TypedPartTable.open_selected_typed([live_part], ["u", "arr"])

      CrystalClick::CompressedFrameIndex.reset_compact_snapshot_geometry_passes!
      live_callbacks = 0
      retained_snapshot = nil.as(CrystalClick::CompactNullablePairSnapshotSession?)
      table.with_compact_nullable_pair_snapshot do |snapshot|
        retained_snapshot = snapshot
        CrystalClick::CompressedFrameIndex.compact_snapshot_geometry_passes.should eq(1)

        # The snapshot has already copied and authenticated data.bin. The
        # ordinary scan below uses a separate live part and must notice its
        # truncation through the existing source-change guard.
        File.open(File.join(snapshot_part, "data.bin"), "wb") { |file| }
        File.open(File.join(live_part, "data.bin"), "wb") { |file| }

        SNAPSHOT_WORKER_COUNTS.each do |workers|
          collect_snapshot_nullable_pair_rows(snapshot, workers, batch_rows: 4).should eq(SNAPSHOT_EXPECTED_ROWS)
        end
        CrystalClick::CompressedFrameIndex.compact_snapshot_geometry_passes.should eq(1)
      end

      expect_raises(ArgumentError, /closed/) do
        retained_snapshot.not_nil!.scan(1) { |_batch| }
      end

      expect_raises(CrystalClick::CorruptPartError) do
        live_table.scan_typed_parallel(workers: 1, batch_rows: 1) do |_batch|
          live_callbacks += 1
        end
      end
      live_callbacks.should eq(0)
    end
  end

  it "rejects a same-size replacement that no longer matches the admitted manifest before yielding" do
    with_snapshot_nullable_pair_parts do |snapshot_part, _live_part|
      table = CrystalClick::TypedPartTable.open_selected_typed([snapshot_part], ["u", "arr"])
      data_path = File.join(snapshot_part, "data.bin")
      original_info = File.info(data_path)
      bytes = writable_file_bytes(data_path)
      original_size = bytes.size
      checksums = CrystalClick::PartChecksums.open(snapshot_part)
      manifest_hash = checksums.entry("data.bin").not_nil!.file_hash
      manifest_hash.should eq(CrystalClick::CityHashV1.file_hash(bytes))
      bytes[0] ^= 1_u8
      replacement_path = File.join(snapshot_part, "data.bin.replacement")
      File.open(replacement_path, "wb") { |file| file.write(bytes) }
      File.size(replacement_path).should eq(original_size)
      File.rename(replacement_path, data_path)
      File.info(data_path).same_file?(original_info).should be_false
      File.size(data_path).should eq(original_size)
      CrystalClick::CityHashV1.file_hash(writable_file_bytes(data_path)).should_not eq(manifest_hash)

      entered = false
      expect_raises(CrystalClick::CorruptPartError, /hash differs/) do
        table.with_compact_nullable_pair_snapshot do |_snapshot|
          entered = true
        end
      end
      entered.should be_false
    end
  end

  it "checks each touched frame after manifest validation and keeps the ordered healthy prefix" do
    SNAPSHOT_WORKER_COUNTS.each do |workers|
      with_snapshot_nullable_pair_parts do |snapshot_part, _live_part|
        corrupt_late_snapshot_array_frame_and_reseal!(snapshot_part)
        table = CrystalClick::TypedPartTable.open_selected_typed([snapshot_part], ["u", "arr"])

        table.with_compact_nullable_pair_snapshot do |snapshot|
          rows = [] of {UInt64, Array(UInt64?)}
          expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
            snapshot.scan(workers, batch_rows: 1) do |batch|
              batch.each { |key, row| rows << {key, row.to_a} }
            end
          end
          rows.should eq(SNAPSHOT_EXPECTED_ROWS.first(6))
        end
      end
    end
  end

  it "preserves exact callbacks, escaped rows, and same-session recovery across reused groups" do
    with_large_snapshot_nullable_pair_part do |snapshot_part|
      table = CrystalClick::TypedPartTable.open_selected_typed([snapshot_part], ["u", "arr"])
      expected = snapshot_group_expected_rows
      CrystalClick::CompressedFrameIndex.reset_compact_snapshot_geometry_passes!
      table.with_compact_nullable_pair_snapshot do |snapshot|
        CrystalClick::CompressedFrameIndex.compact_snapshot_geometry_passes.should eq(1)

        SNAPSHOT_WORKER_COUNTS.each do |workers|
          next if workers == SNAPSHOT_GROUP_PARALLEL_WORKERS
          assert_large_snapshot_scan!(snapshot, workers, expected)
        end

        abort = ArgumentError.new("first group callback abort")
        callbacks = 0
        observed = expect_raises(ArgumentError) do
          snapshot.scan(SNAPSHOT_GROUP_PARALLEL_WORKERS, batch_rows: 3) do |batch|
            batch.part_index.should eq(0)
            batch.source_row_offset.should eq(0_u64)
            callbacks += 1
            raise abort
          end
        end
        observed.should be(abort)
        callbacks.should eq(1)
        assert_large_snapshot_scan!(snapshot, SNAPSHOT_GROUP_PARALLEL_WORKERS, expected)
        CrystalClick::CompressedFrameIndex.compact_snapshot_geometry_passes.should eq(1)
      end
    end
  end

  it "retains a healthy prefix when a later worker-local group contains a bad mark" do
    SNAPSHOT_WORKER_COUNTS.each do |workers|
      with_large_snapshot_nullable_pair_part do |snapshot_part|
        corrupt_late_snapshot_array_frame_and_reseal!(snapshot_part, 17, verify_prefix_boundary: true)
        table = CrystalClick::TypedPartTable.open_selected_typed([snapshot_part], ["u", "arr"])
        expected_prefix = snapshot_group_expected_rows.first(34)
        rows = [] of {UInt64, Array(UInt64?)}

        table.with_compact_nullable_pair_snapshot do |snapshot|
          expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
            snapshot.scan(workers, batch_rows: 1) do |batch|
              batch.each { |key, row| rows << {key, row.to_a} }
            end
          end
        end

        rows.should eq(expected_prefix)
      end
    end
  end
end
