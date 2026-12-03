require "./spec_helper"
require "./support/compact_part_writer_w264_fixture"
require "./support/compact_part_writer_w265_fixture"

private CACHE_SPEC_WORKERS = {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}[1]{% else %}[4, 1, 4]{% end %}

# Test-only accessors expose the snapshot-owned slots and captured bytes without
# adding counters or locks to ordinary scan methods.
class CrystalClick::CompactNullablePairSnapshotImage
  def cache_entry_for_spec(mark_index : Int) : CompactArrayNullableUInt64LaneCache::Entry?
    @nullable_lane_cache.try(&.lookup(mark_index))
  end

  def cache_enabled_for_spec? : Bool
    nullable_lane_cache_enabled?
  end

  def captured_data_for_spec : Bytes
    @snapshot.data
  end
end

class CrystalClick::CompactNullablePairSnapshotSession
  def cache_entry_for_spec(part_index : Int, mark_index : Int) : CompactArrayNullableUInt64LaneCache::Entry?
    return nil if part_index < 0 || part_index >= @images.size
    @images[part_index].cache_entry_for_spec(mark_index)
  end

  def cache_enabled_for_spec?(part_index : Int) : Bool
    part_index >= 0 && part_index < @images.size && @images[part_index].cache_enabled_for_spec?
  end

  def captured_data_for_spec(part_index : Int) : Bytes
    @images[part_index].captured_data_for_spec
  end
end

private def with_exact_nullable_lane_cache_part(&)
  root = File.tempname("crystal-click-nullable-lane-cache-exact-")
  Dir.mkdir(root)
  begin
    row_count = 8
    uint64_type = CrystalClick::BinaryDataType.primitive("UInt64")
    nullable_type = CrystalClick::BinaryDataType.nullable(uint64_type)
    array_type = CrystalClick::BinaryDataType.array(nullable_type)
    keys = Slice(UInt64).new(row_count) { |index| index.to_u64 }
    scalar_values = Array(CrystalClick::BinaryValue).new(row_count) do |index|
      CrystalClick::BinaryValue.uint64(index.to_u64 + 100_u64)
    end
    empty_array = CrystalClick::BinaryValue.array(array_type, [] of CrystalClick::BinaryValue)
    array_values = Array(CrystalClick::BinaryValue).new(row_count, empty_array)
    columns = [
      CrystalClick::CompactPartColumn.binary_bulk("u", uint64_type, scalar_values.each_slice(2).map(&.to_a).to_a),
      CrystalClick::CompactPartColumn.binary_bulk("arr", array_type, array_values.each_slice(2).map(&.to_a).to_a),
    ]
    part = CrystalClick::CompactPartWriter.write_uint64_columns(
      File.join(root, "all_1_1_0"),
      "pk",
      keys,
      columns,
      rows_per_mark: 2,
      frame_bytes: 16,
      mark_format: CrystalClick::CompactMarkFormat::Mrk4,
    )
    yield part
  ensure
    FileUtils.rm_rf(root)
  end
end

private def collect_nullable_lane_cache_rows(
  snapshot : CrystalClick::CompactNullablePairSnapshotSession,
  workers : Int,
)
  rows = [] of {UInt64, Array(UInt64?)}
  snapshot.scan(workers, batch_rows: 1) do |batch|
    batch.each do |key, row|
      rows << {key, row.to_a}
    end
  end
  rows
end

private def nullable_lane_cache_expected_rows : Array({UInt64, Array(UInt64?)})
  Array({UInt64, Array(UInt64?)}).new(8) do |index|
    {index.to_u64 + 100_u64, [] of UInt64?}
  end
end

describe "Compact nullable lane cache" do
  it "retains exact whole-frame slots across worker counts and retries after checksum failure" do
    with_exact_nullable_lane_cache_part do |part|
      physical = CrystalClick::CompactPartPhysicalContext.open(part)
      ranges = Array({Int64, Int64}).new(4)
      4.times do |mark|
        shards = physical.read_window("arr", mark, 1).granules.first.shards
        shards.size.should eq(3)
        range = {shards.first.logical_start, shards.last.logical_end}
        CrystalClick::CompressedMarkReader.cacheable_single_frame_range?(
          physical.frame_index,
          range[0],
          range[1],
        ).should be_true
        ranges << range
      end

      table = CrystalClick::TypedPartTable.open_selected_typed([part], ["u", "arr"])
      expected = nullable_lane_cache_expected_rows
      table.with_compact_nullable_pair_snapshot do |snapshot|
        retained_entries = nil.as(Array(CrystalClick::CompactArrayNullableUInt64LaneCache::Entry)?)
        CACHE_SPEC_WORKERS.each_with_index do |workers, pass|
          collect_nullable_lane_cache_rows(snapshot, workers).should eq(expected)
          snapshot.cache_enabled_for_spec?(0).should be_true
          entries = Array(CrystalClick::CompactArrayNullableUInt64LaneCache::Entry).new(4) do |mark|
            snapshot.cache_entry_for_spec(0, mark) || raise "eligible nullable lane cache slot was not published"
          end
          entries.map { |entry| {entry.start, entry.finish} }.should eq(ranges)
          if pass == 0
            retained_entries = entries
          else
            entries.each_with_index do |entry, index|
              entry.same?(retained_entries.not_nil![index]).should be_true
            end
          end
        end

        # The cache must checksum the captured frame on every hit. Corrupting
        # its checksum byte fails the last mark without dropping the healthy
        # prefix; restoring the captured byte makes the same entry usable.
        data = snapshot.captured_data_for_spec(0)
        target_start, target_finish = ranges.last
        bounds = physical.frame_index.touched_frame_bounds(target_start, target_finish)
        frame = physical.frame_index.frames[bounds[0]]
        checksum_offset = frame.compressed_offset.to_i
        old_checksum_byte = data.to_unsafe[checksum_offset]
        prefix = [] of {UInt64, Array(UInt64?)}
        begin
          data.to_unsafe[checksum_offset] = old_checksum_byte ^ 1_u8
          expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
            snapshot.scan(1, batch_rows: 1) do |batch|
              batch.each { |key, row| prefix << {key, row.to_a} }
            end
          end
        ensure
          data.to_unsafe[checksum_offset] = old_checksum_byte
        end
        prefix.should eq(expected[0, 6])
        snapshot.cache_entry_for_spec(0, 3).not_nil!.same?(retained_entries.not_nil![3]).should be_true
        collect_nullable_lane_cache_rows(snapshot, 1).should eq(expected)
      end
    end
  end

  it "leaves partial/shared W265 nullable ranges uncached" do
    root = File.tempname("crystal-click-nullable-lane-cache-w265-")
    Dir.mkdir(root)
    begin
      part = CompactPartWriterW265Fixture.write(File.join(root, "all_1_1_0"))
      physical = CrystalClick::CompactPartPhysicalContext.open(part)
      partial = (0...physical.granule_count).find do |mark|
        shards = physical.read_window("arr", mark, 1).granules.first.shards
        !CrystalClick::CompressedMarkReader.cacheable_single_frame_range?(
          physical.frame_index,
          shards.first.logical_start,
          shards.last.logical_end,
        )
      end || raise "W265 fixture no longer has a partial/shared nullable range"
      shards = physical.read_window("arr", partial, 1).granules.first.shards
      target_start = shards.first.logical_start
      target_finish = shards.last.logical_end
      CrystalClick::CompressedMarkReader.cacheable_single_frame_range?(
        physical.frame_index,
        target_start,
        target_finish,
      ).should be_false

      table = CrystalClick::TypedPartTable.open_selected_typed([part], ["u", "arr"])
      table.with_compact_nullable_pair_snapshot do |snapshot|
        2.times do
          rows = collect_nullable_lane_cache_rows(snapshot, CACHE_SPEC_WORKERS.last)
          rows.size.should eq(CompactPartWriterW264Fixture::ROW_COUNT)
          snapshot.cache_enabled_for_spec?(0).should be_true
          snapshot.cache_entry_for_spec(0, partial).should be_nil
        end
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
