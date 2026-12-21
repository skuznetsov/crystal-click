require "./spec_helper"
require "./support/compact_part_writer_w264_fixture"
require "./support/compact_part_writer_w265_fixture"

{% if flag?(:unix) && !flag?(:without_mt) && (!flag?(:preview_mt) || flag?(:execution_context)) %}
  struct CrystalClick::WidePartTableBatch
    def nullable_pair_sidecar_present? : Bool
      !@batch_sidecar.nil?
    end
  end

  class CrystalClick::CompressedFrameIndex
    @@nullable_pair_geometry_passes = Atomic(Int32).new(0)

    def self.nullable_pair_geometry_passes : Int32
      @@nullable_pair_geometry_passes.get
    end

    def self.reset_nullable_pair_geometry_passes! : Nil
      @@nullable_pair_geometry_passes.set(0)
    end

    def validate_data_geometry!(
      data : Bytes,
      limits : CrystalClick::CompressedStreamLimits,
      budget : CrystalClick::CompressedStreamBudget,
    ) : Nil
      @@nullable_pair_geometry_passes.add(1)
      previous_def
    end
  end

  module CrystalClick::MMapDataSource
    @@nullable_pair_data_maps = Atomic(Int32).new(0)

    def self.nullable_pair_data_maps : Int32
      @@nullable_pair_data_maps.get
    end

    def self.reset_nullable_pair_data_maps! : Nil
      @@nullable_pair_data_maps.set(0)
    end

    private def self.open_regular_file(path : String, expected_size : Int64, max_size : Int64) : {File, File::Info}
      @@nullable_pair_data_maps.add(1) if File.basename(path) == "data.bin"
      previous_def
    end
  end

  class CrystalClick::CompactUInt64ScanImage
    class_property nullable_pair_open_count = 0
    class_property nullable_pair_close_count = 0

    @nullable_pair_guard_probe = false

    def initialize(
      context : CrystalClick::CompactPartPhysicalContext,
      budget : CrystalClick::CompressedStreamBudget,
      expected_source_info : File::Info? = nil,
      retained_mapping : CrystalClick::CompactRetainedDataMapping? = nil,
      guard_source_changes : Bool = false,
      detach_index : Bool = false,
    )
      previous_def(context, budget, expected_source_info, retained_mapping, guard_source_changes, detach_index)
      @nullable_pair_guard_probe = guard_source_changes
      CompactUInt64ScanImage.nullable_pair_open_count += 1 if @nullable_pair_guard_probe
    end

    def close : Nil
      if @nullable_pair_guard_probe && !@closed
        CompactUInt64ScanImage.nullable_pair_close_count += 1
      end
      previous_def
    end
  end

  class CrystalClick::CompactPartTable
    class_property nullable_pair_probe_peak : UInt64? = nil
    class_property nullable_pair_probe_threads = Set(UInt64).new
    @@nullable_pair_probe_batches = Atomic(Int32).new(0)
    @@nullable_pair_probe_lock = Thread::Mutex.new

    def self.nullable_pair_probe_batches : Int32
      @@nullable_pair_probe_batches.get
    end

    def self.reset_nullable_pair_probe_batches! : Nil
      @@nullable_pair_probe_batches.set(0)
    end

    def parallel_nullable_pair_group_worker_peak_bytes(
      group_width : Int,
      bounds : CrystalClick::CompactNullablePairGroupWorkspaceBounds,
    ) : UInt64
      CompactPartTable.nullable_pair_probe_peak || previous_def(group_width, bounds)
    end

    def scan_parallel_nullable_pair_mark_indices(
      marks : Array(CrystalClick::CompactNullablePairMarkSelection),
      batch_rows : Int,
      workspace : CrystalClick::CompactUInt64ScanWorkspace,
      scan_image : CrystalClick::CompactUInt64ScanImage,
      shared_bytes : UInt64,
      semantic_mark_limit : UInt64,
      max_decode_bytes : UInt64,
      & : CrystalClick::CompactNullablePairScanMark -> Nil
    ) : Nil
      @@nullable_pair_probe_lock.synchronize do
        CompactPartTable.nullable_pair_probe_threads.add(Thread.current.object_id)
      end
      previous_def(marks, batch_rows, workspace, scan_image, shared_bytes, semantic_mark_limit, max_decode_bytes) do |mark|
        @@nullable_pair_probe_batches.add(1)
        yield mark
      end
    end
  end

  class CrystalClick::TypedPartTable
    @@nullable_pair_probe_batch_handoffs = Atomic(Int32).new(0)
    @@nullable_pair_probe_failed_group_prefix_size = Atomic(Int32).new(0)

    def self.nullable_pair_probe_batch_handoffs : Int32
      @@nullable_pair_probe_batch_handoffs.get
    end

    def self.reset_nullable_pair_probe_batch_handoffs! : Nil
      @@nullable_pair_probe_batch_handoffs.set(0)
      @@nullable_pair_probe_failed_group_prefix_size.set(0)
    end

    def self.nullable_pair_probe_failed_group_prefix_size : Int32
      @@nullable_pair_probe_failed_group_prefix_size.get
    end

    private def send_parallel_nullable_pair_group!(
      result : CrystalClick::CompactNullablePairGroupResult,
      output : Channel(CrystalClick::CompactNullablePairGroupResult),
      acknowledgement : Channel(Nil),
    ) : Nil
      @@nullable_pair_probe_batch_handoffs.add(1)
      if result.error && !result.marks.empty?
        @@nullable_pair_probe_failed_group_prefix_size.set(result.marks.size)
      end
      previous_def
    end
  end

  private def scan_nullable_pair(
    table : CrystalClick::TypedPartTable,
    workers : Int = 4,
    batch_rows : Int = CrystalClick::WidePartTable::DEFAULT_BATCH_ROWS,
    &callback : CrystalClick::WidePartTableBatch -> Nil
  ) : Nil
    table.scan_typed_parallel(workers: workers, batch_rows: batch_rows, &callback)
  end

  private def with_nullable_pair_parts(count = 1, &)
    root = File.tempname("crystal-click-compact-nullable-pair-parallel-")
    Dir.mkdir(root)
    begin
      parts = Array(String).new(count) do |index|
        block = index + 1
        CompactPartWriterW265Fixture.write(File.join(root, "all_#{block}_#{block}_0"))
      end
      CrystalClick::CompactUInt64ScanImage.nullable_pair_open_count = 0
      CrystalClick::CompactUInt64ScanImage.nullable_pair_close_count = 0
      CrystalClick::CompactPartTable.reset_nullable_pair_probe_batches!
      CrystalClick::TypedPartTable.reset_nullable_pair_probe_batch_handoffs!
      CrystalClick::CompactPartTable.nullable_pair_probe_threads.clear
      yield parts
    ensure
      CrystalClick::CompactPartTable.nullable_pair_probe_peak = nil
      FileUtils.rm_rf(root)
    end
  end

  private def write_m4_scale_nullable_pair_part(destination : String) : String
    row_count = 8192
    rows_per_mark = 2048
    keys = Slice(UInt64).new(row_count) { |index| index.to_u64 }
    uint64_type = CrystalClick::BinaryDataType.primitive("UInt64")
    nullable_type = CrystalClick::BinaryDataType.nullable(uint64_type)
    array_type = CrystalClick::BinaryDataType.array(nullable_type)
    granules = [] of Array(CrystalClick::BinaryValue)

    4.times do |mark_index|
      mark_rows = [] of CrystalClick::BinaryValue
      rows_per_mark.times do |row_index|
        key = (mark_index * rows_per_mark + row_index).to_u64
        items = [nil, key, key + 1_u64, key + 2_u64] of UInt64?
        children = items.map do |value|
          if present = value
            CrystalClick::BinaryValue.nullable(nullable_type, CrystalClick::BinaryValue.uint64(present))
          else
            CrystalClick::BinaryValue.nullable(nullable_type)
          end
        end
        mark_rows << CrystalClick::BinaryValue.array(array_type, children)
      end
      granules << mark_rows
    end

    columns = [CrystalClick::CompactPartColumn.binary_bulk("arr", array_type, granules)]
    CrystalClick::CompactPartWriter.write_uint64_columns(
      destination,
      "u",
      keys,
      columns,
      rows_per_mark: rows_per_mark,
      frame_bytes: 4096,
      mark_format: CrystalClick::CompactMarkFormat::Mrk4,
    )
  end

  private def nullable_pair_last_array_frame(part : String) : Int64
    physical = CrystalClick::CompactPartPhysicalContext.open(part)
    last_window = physical.read_window("arr", physical.granule_count - 1, 1)
    shard = last_window.granules.last.shards.reverse_each.find do |lane|
      lane.logical_end > lane.logical_start
    end || raise "fixture has no array elements in its last mark"
    bounds = physical.frame_index.touched_frame_bounds(shard.logical_start, shard.logical_end)
    physical.frame_index.frames[bounds[1] - 1].compressed_offset
  end

  private def rewrite_nullable_pair_lane_byte(part : String, mark : Int32, stream : String, value : UInt8) : Nil
    physical = CrystalClick::CompactPartPhysicalContext.open(part)
    lane = physical.read_window("arr", mark, 1).granules.first.shards.find! { |shard| shard.stream_name == stream }
    start = lane.logical_start
    frame_index, _ = physical.frame_index.touched_frame_bounds(start, start + 1)
    frame = physical.frame_index.frames[frame_index]
    path = File.join(part, "data.bin")
    bytes = File.read(path).to_slice.dup
    decoded = CrystalClick::CompressedBlock.decode_frame(bytes, frame.compressed_offset).output
    literal_start = frame.end_offset.to_i - decoded.size
    bytes[literal_start, decoded.size].should eq(decoded)
    bytes[literal_start + (start - frame.logical_start).to_i] = value

    offset = frame.compressed_offset.to_i
    checksum_size = CrystalClick::CompressedBlock::CHECKSUM_SIZE
    checksum = CrystalClick::CityHashV1.hash128(bytes[offset + checksum_size, frame.compressed_size.to_i])
    IO::ByteFormat::LittleEndian.encode(checksum[0], bytes[offset, 8])
    IO::ByteFormat::LittleEndian.encode(checksum[1], bytes[offset + 8, 8])
    File.write(path, bytes)
    authenticated = physical.read_window("arr", mark, 1).granules.first.shards.find! { |shard| shard.stream_name == stream }
    authenticated.byte_at(0).should eq(value)
  end

  describe "Compact MRK4 UInt64 and nullable-array parallel scans" do
    it "emits exact pair batches without a sidecar in either column order" do
      with_nullable_pair_parts(2) do |parts|
        observations_by_order = [] of Array({UInt64, Array(UInt64?)})
        retained_view = nil.as(CrystalClick::CompactArrayNullableUInt64View?)
        retained_legacy_rows = nil.as(Slice(Array(UInt64?))?)

        [["u", "arr"], ["arr", "u"]].each do |columns|
          table = CrystalClick::TypedPartTable.open_selected_typed(parts, columns)
          observations = [] of {UInt64, Array(UInt64?)}
          callbacks = 0_u64
          scan_nullable_pair(table, batch_rows: 1) do |batch|
            batch.nullable_pair_sidecar_present?.should be_false
            batch.column_names.should eq(columns)
            batch.row_count.should eq(1_u64)

            source_row = callbacks
            part_index, part_row = source_row.divmod(CompactPartWriterW264Fixture::ROW_COUNT)
            batch.part_index.should eq(part_index.to_i32)
            batch.source_row_offset.should eq(source_row)
            batch.part_row_offset.should eq(part_row)
            batch.mark_index.should eq((part_row // 2).to_i32)
            batch.mark_row_offset.should eq(part_row % 2)

            view = batch.array_nullable_uint64_view_for("arr")
            legacy_rows = batch.array_nullable_uint64s_for("arr")
            generic_rows = batch.array_nullable_numeric_values("arr", UInt64)
            legacy_rows.to_unsafe.address.should eq(generic_rows.to_unsafe.address)
            nested = view[0].to_a
            legacy_rows[0].should eq(nested)
            observations << {batch.values_for("u", UInt64)[0], nested}
            retained_view = view if source_row == 1_u64
            retained_legacy_rows = legacy_rows if source_row == 1_u64
            batch.nullable_pair_sidecar_present?.should be_false
            callbacks += 1_u64
          end

          callbacks.should eq(CompactPartWriterW264Fixture::ROW_COUNT.to_u64 * parts.size)
          observations_by_order << observations
        end

        observations_by_order[0].should eq(observations_by_order[1])
        retained_view.not_nil![0].to_a.should eq([nil] of UInt64?)
        retained_legacy_rows.not_nil![0].should eq([nil] of UInt64?)
      end
    end

    it "dispatches four workers for the m4 scale four-mark part" do
      root = File.tempname("crystal-click-compact-nullable-pair-m4-")
      Dir.mkdir(root)
      begin
        part = write_m4_scale_nullable_pair_part(File.join(root, "all_1_1_0"))
        table = CrystalClick::TypedPartTable.open_selected_typed([part], ["u", "arr"])
        CrystalClick::CompactPartTable.reset_nullable_pair_probe_batches!
        CrystalClick::TypedPartTable.reset_nullable_pair_probe_batch_handoffs!
        CrystalClick::CompactPartTable.nullable_pair_probe_threads.clear

        callbacks = 0
        rows_seen = 0_u64
        scan_nullable_pair(table, workers: 4, batch_rows: 4096) do |batch|
          callbacks += 1
          rows_seen += batch.row_count.not_nil!
        end

        rows_seen.should eq(8192_u64)
        callbacks.should eq(4)
        CrystalClick::CompactPartTable.nullable_pair_probe_threads.size.should eq(4)
        CrystalClick::CompactPartTable.nullable_pair_probe_batches.should eq(4)
        CrystalClick::TypedPartTable.nullable_pair_probe_batch_handoffs.should eq(4)
      ensure
        FileUtils.rm_rf(root)
      end
    end

    it "shares one lazy nested carrier across threads reading a retained mark" do
      with_nullable_pair_parts do |parts|
        table = CrystalClick::TypedPartTable.open_selected_typed(parts, ["u", "arr"])
        retained = nil.as(CrystalClick::WidePartTableBatch?)
        scan_nullable_pair(table) do |batch|
          retained ||= batch
        end
        batch = retained.not_nil!
        view = batch.array_nullable_uint64_view_for("arr")
        expected = Array.new(view.size) { |index| view[index].to_a }

        results = Array(Slice(Array(UInt64?))?).new(4, nil)
        gate = Thread::Mutex.new
        threads = gate.synchronize do
          Array(Thread).new(results.size) do |index|
            Thread.new do
              gate.synchronize { nil }
              results[index] = batch.array_nullable_uint64s_for("arr")
            end
          end
        end
        threads.each(&.join)

        first = results.first.not_nil!
        first.to_a.should eq(expected)
        results.each { |result| result.not_nil!.to_unsafe.should eq(first.to_unsafe) }
      end
    end

    it "reduces worker handoffs below public batches" do
      with_nullable_pair_parts do |parts|
        table = CrystalClick::TypedPartTable.open_selected_typed(parts, ["u", "arr"])
        callbacks = 0
        scan_nullable_pair(table, batch_rows: 1) { |_batch| callbacks += 1 }
        callbacks.should eq(8)
        CrystalClick::TypedPartTable.nullable_pair_probe_batch_handoffs.should be < callbacks
      end
    end

    it "delivers a healthy prefix from the same group before a later mark checksum error" do
      with_nullable_pair_parts do |parts|
        part = parts.first
        offset = nullable_pair_last_array_frame(part)
        table = CrystalClick::TypedPartTable.open_selected_typed(parts, ["u", "arr"])
        File.open(File.join(part, "data.bin"), "r+") do |file|
          file.seek(offset)
          old_byte = file.read_byte.not_nil!
          file.seek(offset)
          file.write_byte(old_byte ^ 1_u8)
        end

        offsets = [] of UInt64
        expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
          scan_nullable_pair(table, workers: 2, batch_rows: 1) do |batch|
            offsets << batch.source_row_offset
          end
        end
        offsets.should eq((0_u64...6_u64).to_a)
        CrystalClick::TypedPartTable.nullable_pair_probe_batch_handoffs.should eq(2)
        CrystalClick::TypedPartTable.nullable_pair_probe_failed_group_prefix_size.should eq(1)
      end
    end

    it "shares one checked image per part, isolates worker slabs and preserves ordered split batches" do
      with_nullable_pair_parts(2) do |parts|
        table = CrystalClick::TypedPartTable.open_selected_typed(parts, ["arr", "u"])
        expected_values = [] of {UInt64, Array(UInt64?)}
        scan_nullable_pair(table, workers: 1, batch_rows: 1) do |batch|
          expected_values << {batch.values_for("u", UInt64)[0], batch.array_nullable_uint64_view_for("arr")[0].to_a}
        end

        actual_values = [] of {UInt64, Array(UInt64?)}
        slab_bases = Hash(Int32, UInt64).new
        retained = nil.as(CrystalClick::CompactArrayNullableUInt64View?)
        caller = Thread.current
        CrystalClick::MMapDataSource.reset_nullable_pair_data_maps!
        CrystalClick::CompressedFrameIndex.reset_nullable_pair_geometry_passes!
        scan_nullable_pair(table, batch_rows: 1) do |batch|
          Thread.current.should be(caller)
          CrystalClick::CompactUInt64ScanImage.nullable_pair_close_count.should eq(0)
          batch.column_names.should eq(["arr", "u"])
          source_row = actual_values.size
          part_index, part_row = source_row.divmod(CompactPartWriterW264Fixture::ROW_COUNT)
          batch.part_path.should eq(parts[part_index])
          batch.source_row_offset.should eq(source_row.to_u64)
          batch.part_row_offset.should eq(part_row.to_u64)
          batch.mark_index.should eq(part_row // 2)
          batch.mark_row_offset.should eq((part_row % 2).to_u64)

          view = batch.array_nullable_uint64_view_for("arr")
          retained = view if source_row == 1
          lane = batch.values_for("u", UInt64)
          base = lane.to_unsafe.address.to_u64 - batch.mark_row_offset * sizeof(UInt64).to_u64
          if part_index == 0
            slab_bases.fetch(batch.mark_index) { slab_bases[batch.mark_index] = base }.should eq(base)
          end
          actual_values << {lane[0], view[0].to_a}
        end

        actual_values.should eq(expected_values)
        retained.not_nil![0].to_a.should eq([nil] of UInt64?)
        slab_bases.values.uniq.size.should eq(4)
        CrystalClick::CompactPartTable.nullable_pair_probe_threads.size.should eq(4)
        CrystalClick::MMapDataSource.nullable_pair_data_maps.should eq(2)
        CrystalClick::CompressedFrameIndex.nullable_pair_geometry_passes.should eq(2)
        CrystalClick::CompactUInt64ScanImage.nullable_pair_open_count.should eq(2)
        CrystalClick::CompactUInt64ScanImage.nullable_pair_close_count.should eq(2)
      end
    end

    it "checks the checksum of a selected frame before delivering the affected mark" do
      with_nullable_pair_parts do |parts|
        part = parts.first
        offset = nullable_pair_last_array_frame(part)
        table = CrystalClick::TypedPartTable.open_selected_typed(parts, ["u", "arr"])
        File.open(File.join(part, "data.bin"), "r+") do |file|
          file.seek(offset)
          old_byte = file.read_byte.not_nil!
          file.seek(offset)
          file.write_byte(old_byte ^ 1_u8)
        end
        offsets = [] of UInt64
        expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
          scan_nullable_pair(table, batch_rows: 1) do |batch|
            offsets << batch.source_row_offset
          end
        end
        offsets.should eq((0_u64...6_u64).to_a)
        CrystalClick::CompactUInt64ScanImage.nullable_pair_close_count.should eq(1)
      end
    end

    it "reads a mark with empty nullable value and null-map lanes" do
      with_nullable_pair_parts do |parts|
        table = CrystalClick::TypedPartTable.open_selected_typed(parts, ["u", "gap"])
        actual = [] of Array(UInt64?)
        scan_nullable_pair(table) do |batch|
          view = batch.array_nullable_uint64_view_for("gap")
          view.size.times { |row| actual << view[row].to_a }
        end
        actual.should eq([
          [] of UInt64?, [] of UInt64?, [0_u64, 7_u64] of UInt64?, [] of UInt64?,
          [nil, 9_u64] of UInt64?, [] of UInt64?, [42_u64] of UInt64?, [] of UInt64?,
        ])
        CrystalClick::CompactPartTable.nullable_pair_probe_threads.size.should eq(4)
      end
    end

    it "rejects checksum-valid invalid array sizes and null flags after the valid prefix" do
      mutations = [
        {"arr.size0", 127_u8, "Compact callback tape is truncated"},
        {"arr.null", 2_u8, "Compact Nullable null-map value is not zero or one"},
      ]
      mutations.each do |stream, value, error|
        with_nullable_pair_parts do |parts|
          table = CrystalClick::TypedPartTable.open_selected_typed(parts, ["u", "arr"])
          rewrite_nullable_pair_lane_byte(parts.first, 3, stream, value)

          [1, 4].each do |workers|
            offsets = [] of UInt64
            expect_raises(CrystalClick::CorruptPartError, error) do
              scan_nullable_pair(table, workers: workers, batch_rows: 1) do |batch|
                offsets << batch.source_row_offset
              end
            end
            offsets.should eq((0_u64...6_u64).to_a)
          end
        end
      end
    end

    it "refuses a prefetched batch after a same-inode write that restores mtime" do
      with_nullable_pair_parts do |parts|
        part = parts.first
        offset = nullable_pair_last_array_frame(part)
        data_path = File.join(part, "data.bin")
        mtime = Time.unix(1_700_000_000)
        File.utime(mtime, mtime, data_path)
        original_info = File.info(data_path)
        table = CrystalClick::TypedPartTable.open_selected_typed(parts, ["u", "arr"])
        callbacks = 0
        expect_raises(CrystalClick::CorruptPartError, /data source changed/) do
          scan_nullable_pair(table, batch_rows: 2) do |_batch|
            callbacks += 1
            # Wait for all four marks to be decoded before modifying the file.
            deadline = Time.instant + 2.seconds
            until CrystalClick::CompactPartTable.nullable_pair_probe_batches == 4
              raise "workers did not prefetch their marks" if Time.instant > deadline
              sleep 1.millisecond
            end
            File.open(data_path, "r+") do |file|
              file.seek(offset)
              old_byte = file.read_byte.not_nil!
              file.seek(offset)
              file.write_byte(old_byte ^ 1_u8)
            end
            File.utime(mtime, mtime, data_path)
            changed = File.info(data_path)
            changed.same_file?(original_info).should be_true
            changed.size.should eq(original_info.size)
            changed.modification_time.should eq(original_info.modification_time)
          end
        end
        callbacks.should eq(1)
        CrystalClick::CompactUInt64ScanImage.nullable_pair_close_count.should eq(1)
      end
    end

    it "joins all workers and releases the image after early exit or a callback exception" do
      with_nullable_pair_parts do |parts|
        table = CrystalClick::TypedPartTable.open_selected_typed(parts, ["u", "arr"])
        table.scan_typed_parallel(workers: 2, batch_rows: 1) { |_batch| break }
        CrystalClick::CompactUInt64ScanImage.nullable_pair_close_count.should eq(1)
        expect_raises(ArgumentError, "observer failed") do
          scan_nullable_pair(table, workers: 2, batch_rows: 1) do |_batch|
            raise ArgumentError.new("observer failed")
          end
        end
        CrystalClick::CompactUInt64ScanImage.nullable_pair_close_count.should eq(2)
        rows = 0_u64
        scan_nullable_pair(table) do |batch|
          if rows == 0_u64
            values = batch.values_for("u", UInt64)
            first = values[0]
            nested_rows = 0_u64
            scan_nullable_pair(table) { |nested| nested_rows += nested.row_count.not_nil! }
            nested_rows.should eq(8_u64)
            values[0].should eq(first)
            CrystalClick::CompactUInt64ScanImage.nullable_pair_close_count.should eq(3)
          end
          rows += batch.row_count.not_nil!
        end
        rows.should eq(8_u64)
        CrystalClick::CompactUInt64ScanImage.nullable_pair_close_count.should eq(4)
      end
    end

    it "releases an earlier image if a later part fails frame-index admission" do
      with_nullable_pair_parts(2) do |parts|
        table = CrystalClick::TypedPartTable.open_selected_typed(parts, ["u", "arr"])
        data_path = File.join(parts.last, "data.bin")
        File.open(data_path, "r+") do |file|
          offset = CrystalClick::CompressedBlock::CHECKSUM_SIZE + 5
          file.seek(offset)
          expected_size = file.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
          file.seek(offset)
          file.write_bytes(expected_size + 1_u32, IO::ByteFormat::LittleEndian)
        end
        callbacks = 0
        expect_raises(CrystalClick::CorruptPartError, /frame geometry changed/) do
          scan_nullable_pair(table) { |_batch| callbacks += 1 }
        end
        callbacks.should eq(0)
        CrystalClick::CompactUInt64ScanImage.nullable_pair_open_count.should eq(1)
        CrystalClick::CompactUInt64ScanImage.nullable_pair_close_count.should eq(1)
      end
    end

    it "preserves the serial path when concurrent workspace exceeds the allowance" do
      with_nullable_pair_parts do |parts|
        table = CrystalClick::TypedPartTable.open_selected_typed(parts, ["u", "arr"])
        CrystalClick::CompactPartTable.nullable_pair_probe_peak = 48_u64 * 1024 * 1024
        observed = 0_u64
        scan_nullable_pair(table) { |batch| observed += batch.row_count.not_nil! }
        observed.should eq(8_u64)
        CrystalClick::CompactUInt64ScanImage.nullable_pair_open_count.should eq(0)
        CrystalClick::CompactPartTable.nullable_pair_probe_threads.should be_empty
      end
    end
  end
{% end %}
