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

private def collect_snapshot_nullable_pair_rows(snapshot, workers : Int, batch_rows : Int = 2)
  rows = [] of {UInt64, Array(UInt64?)}
  snapshot.scan(workers, batch_rows: batch_rows) do |batch|
    batch.each do |key, row|
      rows << {key, row.to_a}
    end
  end
  rows
end

private def corrupt_late_snapshot_array_frame_and_reseal!(part : String, mark_index : Int32 = 3) : Nil
  physical = CrystalClick::CompactPartPhysicalContext.open(part)
  granule = physical.read_window("arr", mark_index, 1).granules.first
  shard = granule.shards.reverse_each.find do |lane|
    lane.logical_end > lane.logical_start
  end || raise "fixture has no nonempty array lane in its final mark"
  frame_bounds = physical.frame_index.touched_frame_bounds(shard.logical_start, shard.logical_end)
  frame = physical.frame_index.frames[frame_bounds[1] - 1]

  path = File.join(part, "data.bin")
  bytes = writable_file_bytes(path)
  bytes[frame.compressed_offset.to_i] ^= 1_u8
  File.open(path, "wb") { |file| file.write(bytes) }
  reseal_snapshot_data_manifest!(part)
  nil
end

private def reseal_snapshot_data_manifest!(part : String) : Nil
  checksums = CrystalClick::PartChecksums.open(part)
  records = checksums.entries.map do |name, entry|
    bytes = writable_file_bytes(File.join(part, name))
    CrystalClick::PartWriterInfrastructure::ChecksumRecord.new(
      name,
      bytes.size.to_u64,
      CrystalClick::CityHashV1.file_hash(bytes),
      entry.compressed,
      entry.uncompressed_size,
      entry.uncompressed_hash,
    )
  end
  CrystalClick::PartWriterInfrastructure::PartChecksumsWriter.write(part, records)
end

describe "Compact nullable-pair private snapshots" do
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
end
