require "./spec_helper"
require "atomic"

private alias CompactLCParallelRow = {Int32, String, String, Int32, UInt64, UInt64, UInt64, UInt64, String}

module CrystalClick::CompactLowCardinalityParallelScanProbe
  alias Event = {UInt64, Int32}
  alias WindowEvent = {String, Int32, Int32}

  class_property enabled = false
  class_property events = [] of Event
  class_property operation_windows = [] of WindowEvent
  class_property plan_preparations = 0
  class_property frame_index_builds = 0
  class_property lock = Thread::Mutex.new

  def self.begin_observing : Nil
    lock.synchronize do
      self.events = [] of Event
      self.operation_windows = [] of WindowEvent
      self.plan_preparations = 0
      self.frame_index_builds = 0
      self.enabled = true
    end
    nil
  end

  def self.stop_observing : Nil
    lock.synchronize { self.enabled = false }
    nil
  end

  def self.record(thread_id : UInt64, mark_index : Int32) : Nil
    lock.synchronize { events << {thread_id, mark_index} if enabled }
    nil
  end

  def self.snapshot : Array(Event)
    lock.synchronize { events.dup }
  end

  def self.record_plan_preparation : Nil
    lock.synchronize { self.plan_preparations += 1 if enabled }
    nil
  end

  def self.plan_preparation_count : Int32
    lock.synchronize { plan_preparations }
  end

  def self.record_frame_index_build : Nil
    lock.synchronize { self.frame_index_builds += 1 if enabled }
    nil
  end

  def self.frame_index_build_count : Int32
    lock.synchronize { frame_index_builds }
  end

  def self.record_operation_window(column_name : String, first_mark : Int, mark_count : Int) : Nil
    lock.synchronize do
      if enabled
        operation_windows << {column_name, first_mark.to_i32, mark_count.to_i32}
      end
    end
    nil
  end

  def self.operation_window_events : Array(WindowEvent)
    lock.synchronize { operation_windows.dup }
  end
end

class CrystalClick::BinaryLowCardinalityStringScanPlan
  def gather_mark(mark_index : Int32) : Array(String)
    CompactLowCardinalityParallelScanProbe.record(Thread.current.object_id.to_u64, mark_index)
    previous_def(mark_index)
  end
end

class CrystalClick::CompactBinaryBulkColumnReader
  def prepare_low_cardinality_string_scan_plan(
    workspace_observer : Proc(UInt64, Nil),
    transport_budget : CrystalClick::CompressedStreamBudget? = nil,
  ) : {CrystalClick::BinaryLowCardinalityStringScanPlan, File::Info}
    CompactLowCardinalityParallelScanProbe.record_plan_preparation
    previous_def(workspace_observer, transport_budget)
  end
end

class CrystalClick::CompressedFrameIndex
  def initialize(data : Bytes, limits : CrystalClick::CompressedStreamLimits, budget : CrystalClick::CompressedStreamBudget)
    previous_def(data, limits, budget)
    CompactLowCardinalityParallelScanProbe.record_frame_index_build
  end
end

class CrystalClick::CompactPartPhysicalContext
  def read_low_cardinality_scan_window(
    column_name : String,
    first_mark : Int,
    mark_count : Int,
    operation_budget : CrystalClick::CompressedStreamBudget,
  ) : CrystalClick::CompactPartPhysicalWindow
    CompactLowCardinalityParallelScanProbe.record_operation_window(column_name, first_mark, mark_count)
    previous_def(column_name, first_mark, mark_count, operation_budget)
  end
end

private def compact_lc_parallel_type(declaration : String) : CrystalClick::BinaryDataType
  CrystalClick::StaticBinaryBulkColumnDeclaration.parse(declaration).not_nil!
end

private def compact_lc_parallel_lc_value(type : CrystalClick::BinaryDataType, value : String) : CrystalClick::BinaryValue
  CrystalClick::BinaryValue.low_cardinality(
    type,
    CrystalClick::BinaryValue.string(type.child_at(0), value.to_slice),
  )
end

private def compact_lc_parallel_write_part(
  part_path : String,
  first_id : UInt64,
  mark_format : CrystalClick::CompactMarkFormat,
  rows_per_mark : Int32 = 2,
  include_id : Bool = true,
  frame_bytes : Int = 13,
) : {String, Array(UInt64), Array(String)}
  strings = ["alpha", "same", "same", "beta\u0000x", "gamma\u00ff", "alpha", "", "omega"]
  ids = Array(UInt64).new(strings.size) { |index| first_id + index.to_u64 }
  lc_type = compact_lc_parallel_type("LowCardinality(String)")
  lc_granules = strings.each_slice(rows_per_mark).map do |rows|
    rows.map { |value| compact_lc_parallel_lc_value(lc_type, value) }
  end.to_a

  columns = [] of CrystalClick::CompactPartColumn
  if include_id
    id_type = compact_lc_parallel_type("UInt64")
    id_granules = ids.each_slice(rows_per_mark).map do |rows|
      rows.map { |value| CrystalClick::BinaryValue.uint64(value) }
    end.to_a
    columns << CrystalClick::CompactPartColumn.binary_bulk("id", id_type, id_granules)
  end
  columns << CrystalClick::CompactPartColumn.binary_bulk("lc", lc_type, lc_granules)

  keys = Slice(UInt64).new(strings.size) { |index| index.to_u64 + 1_u64 }
  path = CrystalClick::CompactPartWriter.write_uint64_columns(
    part_path,
    "pk",
    keys,
    columns,
    rows_per_mark: rows_per_mark,
    frame_bytes: frame_bytes,
    mark_format: mark_format,
  )
  {path, ids, strings}
end

private def compact_lc_parallel_collect(
  table : CrystalClick::TypedPartTable,
  workers : Int32? = nil,
  batch_rows : Int32 = 1,
) : Array(CompactLCParallelRow)
  rows = [] of CompactLCParallelRow
  caller_thread_id = Thread.current.object_id
  callback = ->(batch : CrystalClick::WidePartTableBatch) do
    batch.column_names.should eq(table.columns)
    Thread.current.object_id.should eq(caller_thread_id) if workers
    ids = batch.values_for("id", UInt64) if batch.column_names.includes?("id")
    strings = batch.low_cardinality_strings_for("lc")
    batch.row_count.should eq(strings.size.to_u64)
    if id_values = ids
      id_values.size.should eq(strings.size)
    end
    strings.each_with_index do |value, index|
      rows << {
        batch.part_index,
        String.new(batch.part_name.to_slice),
        String.new(batch.part_path.to_slice),
        batch.mark_index,
        batch.mark_row_offset + index.to_u64,
        batch.part_row_offset + index.to_u64,
        batch.source_row_offset + index.to_u64,
        ids.try(&.[index]) || 0_u64,
        String.new(value.to_slice),
      }
    end
  end
  if worker_count = workers
    table.scan_typed_parallel(workers: worker_count, batch_rows: batch_rows, &callback)
  else
    table.scan_typed(batch_rows: batch_rows, &callback)
  end
  rows
end

private def compact_lc_parallel_expected_rows(
  parts : Array({String, Array(UInt64), Array(String)}),
  include_id : Bool = true,
) : Array(CompactLCParallelRow)
  rows = [] of CompactLCParallelRow
  source_offset = 0_u64
  parts.each_with_index do |part, part_index|
    path, ids, strings = part
    strings.each_with_index do |value, row_index|
      local_offset = row_index.to_u64
      rows << {
        part_index.to_i32,
        File.basename(path),
        File.expand_path(path),
        (row_index // 2).to_i32,
        (row_index % 2).to_u64,
        local_offset,
        source_offset + local_offset,
        include_id ? ids[row_index] : 0_u64,
        value,
      }
    end
    source_offset += strings.size.to_u64
  end
  rows
end

private def compact_lc_parallel_corrupt_window_frame!(
  data_path : String,
  context : CrystalClick::CompactPartPhysicalContext,
  column : String,
  mark_index : Int32,
  require_whole_frame : Bool = false,
) : {Bytes, Int32}
  window = context.read_window(column, mark_index, 1)
  shard = window.granules.last.shards.reverse.find { |candidate| candidate.logical_byte_size > 0_u64 } ||
          raise("selected fixture mark has no nonempty stream shard")
  target = nil.as({Int32, CrystalClick::CompressedFrameDescriptor}?)
  context.frame_index.frames.each_with_index do |candidate, frame_index|
    overlaps = candidate.logical_start < shard.logical_end && candidate.logical_end > shard.logical_start
    contained = candidate.logical_start >= shard.logical_start && candidate.logical_end <= shard.logical_end
    next unless require_whole_frame ? contained : overlaps
    target = {frame_index.to_i32, candidate}
    break
  end
  _frame_index, frame = target || raise("selected fixture has no qualifying checksum frame in the selected mark")
  original = writable_file_bytes(data_path)
  damaged = original.dup
  target_offset = frame.compressed_offset.to_i + CrystalClick::CompressedBlock::CHECKSUM_SIZE + frame.compressed_size.to_i - 1
  damaged[target_offset] ^= 0xff_u8
  File.write(data_path, damaged)
  {original, mark_index}
end

private def compact_lc_parallel_read_u32(bytes : Bytes, offset : Int) : UInt32
  value = 0_u32
  4.times do |index|
    value |= bytes[offset + index].to_u32 << (index * 8)
  end
  value
end

private def compact_lc_parallel_write_u32(bytes : Bytes, offset : Int, value : UInt32) : Nil
  4.times do |index|
    bytes[offset + index] = ((value >> (index * 8)) & 0xff_u32).to_u8
  end
  nil
end

private def compact_lc_parallel_atomic_replace(path : String, bytes : Bytes, modification_time : Time? = nil) : Nil
  replacement_path = "#{path}.replacement"
  File.write(replacement_path, bytes)
  if time = modification_time
    File.utime(time, time, replacement_path)
  end
  File.rename(replacement_path, path)
  nil
end

private def compact_lc_parallel_running_workers : Int32
  count = 0
  Fiber::ExecutionContext.each do |context|
    if isolated = context.as?(Fiber::ExecutionContext::Isolated)
      if isolated.running? && isolated.name.starts_with?("crystal-click typed scan worker ")
        count += 1
      end
    end
  end
  count
end

describe "Compact root LowCardinality parallel typed scan" do
  it "reuses the admitted frame index across repeated public scans for MRK3 and MRK4" do
    root = File.tempname("crystal-click-compact-lc-parallel-frame-index-reuse-")
    Dir.mkdir(root)
    begin
      [CrystalClick::CompactMarkFormat::Mrk3, CrystalClick::CompactMarkFormat::Mrk4].each do |format|
        suffix = format.mrk3? ? "mrk3" : "mrk4"
        part_path = File.join(root, suffix, "all_1_1_0")
        Dir.mkdir(File.dirname(part_path))
        part = compact_lc_parallel_write_part(part_path, 101_u64, format)
        expected = compact_lc_parallel_expected_rows([part])
        table = CrystalClick::TypedPartTable.open_selected_typed([part_path], ["id", "lc"])

        # Admission may build the saved mark/frame index. This probe starts
        # afterward and counts only re-indexing caused by public scan calls.
        CrystalClick::CompactLowCardinalityParallelScanProbe.begin_observing
        compact_lc_parallel_collect(table, 1, 1).should eq(expected)
        CrystalClick::CompactLowCardinalityParallelScanProbe.plan_preparation_count.should eq(1)
        CrystalClick::CompactLowCardinalityParallelScanProbe.frame_index_build_count.should eq(0)
        CrystalClick::CompactLowCardinalityParallelScanProbe.operation_window_events.should eq([{"lc", 0, 4}])

        {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
          expect_raises(CrystalClick::UnsupportedFormatError, /execution context/) do
            compact_lc_parallel_collect(table, 4, 1)
          end
        {% else %}
          compact_lc_parallel_collect(table, 4, 1).should eq(expected)
          CrystalClick::CompactLowCardinalityParallelScanProbe.plan_preparation_count.should eq(2)
          CrystalClick::CompactLowCardinalityParallelScanProbe.frame_index_build_count.should eq(0)
          CrystalClick::CompactLowCardinalityParallelScanProbe.operation_window_events.should eq(
            [{"lc", 0, 4}, {"lc", 0, 4}],
          )
        {% end %}

        compact_lc_parallel_collect(table, 1, 1).should eq(expected)
        {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
          CrystalClick::CompactLowCardinalityParallelScanProbe.plan_preparation_count.should eq(2)
        {% else %}
          CrystalClick::CompactLowCardinalityParallelScanProbe.plan_preparation_count.should eq(3)
        {% end %}
        CrystalClick::CompactLowCardinalityParallelScanProbe.frame_index_build_count.should eq(0)
        {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
          CrystalClick::CompactLowCardinalityParallelScanProbe.operation_window_events.should eq(
            [{"lc", 0, 4}, {"lc", 0, 4}],
          )
        {% else %}
          CrystalClick::CompactLowCardinalityParallelScanProbe.operation_window_events.should eq(
            [{"lc", 0, 4}, {"lc", 0, 4}, {"lc", 0, 4}],
          )
        {% end %}
        CrystalClick::CompactLowCardinalityParallelScanProbe.stop_observing
      end
    ensure
      CrystalClick::CompactLowCardinalityParallelScanProbe.stop_observing
      FileUtils.rm_rf(root)
    end
  end

  it "revalidates retained header geometry and selected checksums between completed scans" do
    root = File.tempname("crystal-click-compact-lc-parallel-revalidate-between-scans-")
    Dir.mkdir(root)
    begin
      stable_mtime = Time.unix(1_700_000_000)

      geometry_part_path = File.join(root, "geometry", "all_1_1_0")
      Dir.mkdir(File.dirname(geometry_part_path))
      geometry_part = compact_lc_parallel_write_part(
        geometry_part_path,
        101_u64,
        CrystalClick::CompactMarkFormat::Mrk4,
        frame_bytes: 7,
      )
      geometry_data = File.join(geometry_part_path, "data.bin")
      File.utime(stable_mtime, stable_mtime, geometry_data)
      geometry_table = CrystalClick::TypedPartTable.open_selected_typed([geometry_part_path], ["lc"])
      geometry_expected = compact_lc_parallel_expected_rows([geometry_part], include_id: false)
      geometry_context = CrystalClick::CompactPartPhysicalContext.open(geometry_part_path)
      geometry_window = geometry_context.read_window("lc", 0, geometry_context.granule_count)
      selected_intervals = [] of {Int64, Int64}
      geometry_window.granules.each do |granule|
        granule.shards.each do |shard|
          if shard.logical_byte_size > 0_u64
            selected_intervals << {shard.logical_start, shard.logical_end}
          end
        end
      end
      unselected_frame = geometry_context.frame_index.frames.find do |frame|
        selected_intervals.none? do |start, finish|
          frame.logical_start < finish && frame.logical_end > start
        end
      end || raise("Compact fixture has no frame outside the selected LC ranges")
      original_geometry_data = writable_file_bytes(geometry_data)
      original_geometry_info = File.info(geometry_data)

      CrystalClick::CompactLowCardinalityParallelScanProbe.begin_observing
      compact_lc_parallel_collect(geometry_table, 1, 1).should eq(geometry_expected)
      geometry_mutated = original_geometry_data.dup
      decoded_size_offset = unselected_frame.compressed_offset.to_i + CrystalClick::CompressedBlock::CHECKSUM_SIZE + 5
      old_decoded_size = compact_lc_parallel_read_u32(geometry_mutated, decoded_size_offset)
      compact_lc_parallel_write_u32(geometry_mutated, decoded_size_offset, old_decoded_size + 1_u32)
      write_bytes(geometry_part_path, "data.bin", geometry_mutated)
      File.utime(stable_mtime, stable_mtime, geometry_data)
      mutated_geometry_info = File.info(geometry_data)
      mutated_geometry_info.same_file?(original_geometry_info).should be_true
      mutated_geometry_info.size.should eq(original_geometry_info.size)
      mutated_geometry_info.modification_time.should eq(original_geometry_info.modification_time)

      geometry_callbacks = 0_i32
      geometry_error = expect_raises(CrystalClick::CorruptPartError) do
        geometry_table.scan_typed_parallel(workers: 1, batch_rows: 1) do |_batch|
          geometry_callbacks += 1
        end
      end
      geometry_error.message.not_nil!.should contain("compressed data frame geometry changed")
      geometry_callbacks.should eq(0)
      write_bytes(geometry_part_path, "data.bin", original_geometry_data)
      File.utime(stable_mtime, stable_mtime, geometry_data)
      compact_lc_parallel_collect(geometry_table, 1, 1).should eq(geometry_expected)
      CrystalClick::CompactLowCardinalityParallelScanProbe.frame_index_build_count.should eq(0)
      CrystalClick::CompactLowCardinalityParallelScanProbe.stop_observing

      checksum_part_path = File.join(root, "checksum", "all_1_1_0")
      Dir.mkdir(File.dirname(checksum_part_path))
      checksum_part = compact_lc_parallel_write_part(
        checksum_part_path,
        1_001_u64,
        CrystalClick::CompactMarkFormat::Mrk3,
      )
      checksum_data = File.join(checksum_part_path, "data.bin")
      File.utime(stable_mtime, stable_mtime, checksum_data)
      checksum_table = CrystalClick::TypedPartTable.open_selected_typed([checksum_part_path], ["lc"])
      checksum_expected = compact_lc_parallel_expected_rows([checksum_part], include_id: false)
      compact_lc_parallel_collect(checksum_table, 1, 1).should eq(checksum_expected)
      checksum_context = CrystalClick::CompactPartPhysicalContext.open(checksum_part_path)
      original_checksum_info = File.info(checksum_data)
      original_checksum_data, _ = compact_lc_parallel_corrupt_window_frame!(
        checksum_data,
        checksum_context,
        "lc",
        3,
      )
      File.utime(stable_mtime, stable_mtime, checksum_data)
      mutated_checksum_info = File.info(checksum_data)
      mutated_checksum_info.same_file?(original_checksum_info).should be_true
      mutated_checksum_info.size.should eq(original_checksum_info.size)
      mutated_checksum_info.modification_time.should eq(original_checksum_info.modification_time)

      CrystalClick::CompactLowCardinalityParallelScanProbe.begin_observing
      checksum_callbacks = 0_i32
      checksum_error = expect_raises(CrystalClick::CorruptPartError) do
        checksum_table.scan_typed_parallel(workers: 1, batch_rows: 1) do |_batch|
          checksum_callbacks += 1
        end
      end
      checksum_error.message.not_nil!.should contain("compressed frame checksum mismatch")
      checksum_callbacks.should eq(0)
      write_bytes(checksum_part_path, "data.bin", original_checksum_data)
      File.utime(stable_mtime, stable_mtime, checksum_data)
      compact_lc_parallel_collect(checksum_table, 1, 1).should eq(checksum_expected)
      CrystalClick::CompactLowCardinalityParallelScanProbe.frame_index_build_count.should eq(0)
    ensure
      CrystalClick::CompactLowCardinalityParallelScanProbe.stop_observing
      FileUtils.rm_rf(root)
    end
  end

  it "matches serial rows and every coordinate for MRK3 and MRK4 in either selected-column order" do
    root = File.tempname("crystal-click-compact-lc-parallel-rows-")
    Dir.mkdir(root)
    begin
      [CrystalClick::CompactMarkFormat::Mrk3, CrystalClick::CompactMarkFormat::Mrk4].each do |format|
        suffix = format.mrk3? ? "mrk3" : "mrk4"
        Dir.mkdir(File.join(root, suffix))
        parts = [
          compact_lc_parallel_write_part(File.join(root, suffix, "all_1_1_0"), 101_u64, format),
          compact_lc_parallel_write_part(File.join(root, suffix, "all_2_2_0"), 1_001_u64, format),
        ]
        expected = compact_lc_parallel_expected_rows(parts)
        expected.size.should eq(16)

        [["lc", "id"], ["id", "lc"]].each do |columns|
          table = CrystalClick::TypedPartTable.open_selected_typed(parts.map(&.[0]), columns)
          table.part_count.should eq(2)
          table.total_row_count.should eq(16_u64)
          table.part_mark_row_counts.map(&.size).should eq([4, 4])
          serial = compact_lc_parallel_collect(table, batch_rows: 1)
          serial.should eq(expected)

          {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
            expect_raises(CrystalClick::UnsupportedFormatError, /execution context/) do
              compact_lc_parallel_collect(table, 4, 1)
            end
          {% else %}
            CrystalClick::CompactLowCardinalityParallelScanProbe.begin_observing
            parallel = compact_lc_parallel_collect(table, 4, 1)
            events = CrystalClick::CompactLowCardinalityParallelScanProbe.snapshot
            CrystalClick::CompactLowCardinalityParallelScanProbe.plan_preparation_count.should eq(2)
            CrystalClick::CompactLowCardinalityParallelScanProbe.stop_observing
            parallel.should eq(serial)
            events.map(&.[0]).uniq.size.should eq(4)
            events.map(&.[1]).uniq.sort.should eq([0, 1, 2, 3])
          {% end %}
        end
      end
    ensure
      CrystalClick::CompactLowCardinalityParallelScanProbe.stop_observing
      FileUtils.rm_rf(root)
    end
  end

  it "supports LC-only scans across ordinary parts, caps requests, and falls back for one mark" do
    root = File.tempname("crystal-click-compact-lc-parallel-lc-only-")
    Dir.mkdir(root)
    begin
      parts = [
        compact_lc_parallel_write_part(File.join(root, "all_1_1_0"), 101_u64, CrystalClick::CompactMarkFormat::Mrk4, include_id: false),
        compact_lc_parallel_write_part(File.join(root, "all_2_2_0"), 1_001_u64, CrystalClick::CompactMarkFormat::Mrk4, include_id: false),
      ]
      table = CrystalClick::TypedPartTable.open_selected_typed(parts.map(&.[0]), ["lc"])
      serial = compact_lc_parallel_collect(table, batch_rows: 1)
      serial.should eq(compact_lc_parallel_expected_rows(parts, include_id: false))

      {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
        expect_raises(CrystalClick::UnsupportedFormatError, /execution context/) do
          compact_lc_parallel_collect(table, 4, 1)
        end
      {% else %}
        CrystalClick::CompactLowCardinalityParallelScanProbe.begin_observing
        compact_lc_parallel_collect(table, 4, 1).should eq(serial)
        events = CrystalClick::CompactLowCardinalityParallelScanProbe.snapshot
        CrystalClick::CompactLowCardinalityParallelScanProbe.stop_observing
        events.map(&.[0]).uniq.size.should eq(4)
      {% end %}

      expect_raises(CrystalClick::BoundsError, /out of range/) do
        table.scan_typed_parallel(workers: CrystalClick::TypedPartTable::MAX_PARALLEL_SCAN_WORKERS + 1) { |_batch| }
      end

      one_mark_path = File.join(root, "one-mark", "all_3_3_0")
      Dir.mkdir(File.dirname(one_mark_path))
      compact_lc_parallel_write_part(
        one_mark_path,
        2_001_u64,
        CrystalClick::CompactMarkFormat::Mrk4,
        rows_per_mark: 8,
      )
      one_mark = CrystalClick::TypedPartTable.open_selected_typed([one_mark_path], ["lc"])
      one_mark.part_mark_row_counts[0].should eq([8_u64])
      one_mark_serial = compact_lc_parallel_collect(one_mark, batch_rows: 1)
      {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
        expect_raises(CrystalClick::UnsupportedFormatError, /execution context/) do
          compact_lc_parallel_collect(one_mark, 4, 1)
        end
      {% else %}
        caller_thread_id = Thread.current.object_id.to_u64
        CrystalClick::CompactLowCardinalityParallelScanProbe.begin_observing
        compact_lc_parallel_collect(one_mark, 4, 1).should eq(one_mark_serial)
        one_mark_events = CrystalClick::CompactLowCardinalityParallelScanProbe.snapshot
        CrystalClick::CompactLowCardinalityParallelScanProbe.stop_observing
        one_mark_events.map(&.[0]).uniq.should eq([caller_thread_id])
      {% end %}
    ensure
      CrystalClick::CompactLowCardinalityParallelScanProbe.stop_observing
      FileUtils.rm_rf(root)
    end
  end

  it "rejects a late LC frame before callbacks and a late UInt64 companion before its mark" do
    root = File.tempname("crystal-click-compact-lc-parallel-checksums-")
    Dir.mkdir(root)
    begin
      [CrystalClick::CompactMarkFormat::Mrk3, CrystalClick::CompactMarkFormat::Mrk4].each do |format|
        suffix = format.mrk3? ? "mrk3" : "mrk4"
        lc_part = File.join(root, suffix, "lc", "all_1_1_0")
        FileUtils.mkdir_p(File.dirname(lc_part))
        compact_lc_parallel_write_part(lc_part, 101_u64, format)
        lc_data = File.join(lc_part, "data.bin")
        lc_context = CrystalClick::CompactPartPhysicalContext.open(lc_part)
        compact_lc_parallel_corrupt_window_frame!(lc_data, lc_context, "lc", 3)
        lc_table = CrystalClick::TypedPartTable.open_selected_typed([lc_part], ["id", "lc"])
        lc_callbacks = 0
        {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
          expect_raises(CrystalClick::UnsupportedFormatError, /execution contexts/) do
            lc_table.scan_typed_parallel(workers: 4, batch_rows: 1) { |_batch| lc_callbacks += 1 }
          end
        {% else %}
          expect_raises(CrystalClick::CorruptPartError, /compressed frame checksum mismatch/) do
            lc_table.scan_typed_parallel(workers: 4, batch_rows: 1) { |_batch| lc_callbacks += 1 }
          end
        {% end %}
        lc_callbacks.should eq(0)

        companion_part = File.join(root, suffix, "id", "all_1_1_0")
        FileUtils.mkdir_p(File.dirname(companion_part))
        compact_lc_parallel_write_part(companion_part, 101_u64, format, frame_bytes: 7)
        companion_data = File.join(companion_part, "data.bin")
        companion_context = CrystalClick::CompactPartPhysicalContext.open(companion_part)
        _original_companion_data, corrupted_companion_mark = compact_lc_parallel_corrupt_window_frame!(
          companion_data,
          companion_context,
          "id",
          3,
          require_whole_frame: true,
        )
        companion_table = CrystalClick::TypedPartTable.open_selected_typed([companion_part], ["id", "lc"])
        callback_marks = [] of Int32
        {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
          expect_raises(CrystalClick::UnsupportedFormatError, /execution contexts/) do
            companion_table.scan_typed_parallel(workers: 4, batch_rows: 1) do |batch|
              callback_marks << batch.mark_index
            end
          end
        {% else %}
          expect_raises(CrystalClick::CorruptPartError, /compressed frame checksum mismatch/) do
            companion_table.scan_typed_parallel(workers: 4, batch_rows: 1) do |batch|
              callback_marks << batch.mark_index
            end
          end
        {% end %}
        {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
          callback_marks.should be_empty
        {% else %}
          callback_marks.should contain(0)
          callback_marks.should_not contain(corrupted_companion_mark)
        {% end %}
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
    it "stops prefetched delivery on same-size path replacement and joins after callback failure" do
      root = File.tempname("crystal-click-compact-lc-parallel-lifecycle-")
      Dir.mkdir(root)
      begin
        replace_part = File.join(root, "replace", "all_1_1_0")
        Dir.mkdir(File.dirname(replace_part))
        compact_lc_parallel_write_part(replace_part, 101_u64, CrystalClick::CompactMarkFormat::Mrk4)
        replace_data = File.join(replace_part, "data.bin")
        stable_mtime = Time.unix(1_700_000_000)
        File.utime(stable_mtime, stable_mtime, replace_data)
        original = writable_file_bytes(replace_data)
        original_info = File.info(replace_data)
        replacement = original.dup
        replace_table = CrystalClick::TypedPartTable.open_selected_typed([replace_part], ["id", "lc"])

        callbacks = 0
        expect_raises(CrystalClick::CorruptPartError, /source/) do
          replace_table.scan_typed_parallel(workers: 4, batch_rows: 1) do |_batch|
            callbacks += 1
            if callbacks == 1
              compact_lc_parallel_atomic_replace(replace_data, replacement, original_info.modification_time)
              replacement_info = File.info(replace_data)
              replacement_info.size.should eq(original_info.size)
              replacement_info.modification_time.should eq(original_info.modification_time)
              replacement_info.same_file?(original_info).should be_false
            end
          end
        end
        callbacks.should eq(1)

        callback_part = File.join(root, "callback", "all_1_1_0")
        Dir.mkdir(File.dirname(callback_part))
        compact_lc_parallel_write_part(callback_part, 1_001_u64, CrystalClick::CompactMarkFormat::Mrk4)
        table = CrystalClick::TypedPartTable.open_selected_typed([callback_part], ["id", "lc"])
        serial = compact_lc_parallel_collect(table, batch_rows: 1)
        callback_error = IO::Error.new("Compact LC parallel callback sentinel")
        raised = expect_raises(IO::Error) do
          table.scan_typed_parallel(workers: 4, batch_rows: 1) do |_batch|
            raise callback_error
          end
        end
        raised.object_id.should eq(callback_error.object_id)
        compact_lc_parallel_running_workers.should eq(0)
        compact_lc_parallel_collect(table, 4, 1).should eq(serial)

        nested_rows = [] of CompactLCParallelRow
        outer_callbacks = 0
        table.scan_typed_parallel(workers: 4, batch_rows: 1) do |batch|
          outer_callbacks += 1
          next unless outer_callbacks == 1
          outer_ids = batch.values_for("id", UInt64).to_a
          outer_strings = batch.low_cardinality_strings_for("lc").to_a.map(&.dup)
          nested_rows = compact_lc_parallel_collect(table, 4, 1)
          batch.values_for("id", UInt64).to_a.should eq(outer_ids)
          batch.low_cardinality_strings_for("lc").to_a.should eq(outer_strings)
        end
        nested_rows.should eq(serial)
        outer_callbacks.should eq(8)
      ensure
        FileUtils.rm_rf(root)
      end
    end
  {% end %}
end
