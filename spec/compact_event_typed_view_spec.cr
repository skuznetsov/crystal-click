require "./spec_helper"

struct CrystalClick::WidePartTableBatch
  def event_view_batch_sidecar_present? : Bool
    !@batch_sidecar.nil?
  end
end

private def event_view_type : CrystalClick::BinaryDataType
  CrystalClick::StaticBinaryBulkColumnDeclaration.parse(
    CrystalClick::WideTypePlan::TYPE_ARRAY_TUPLE_UINT64_STRING,
  ) || raise "exact Array(Tuple) event type did not parse"
end

private def event_view_rows : Array(Array(Tuple(UInt64, Bytes)))
  [
    [] of Tuple(UInt64, Bytes),
    [
      {101_u64, Bytes.empty},
      {102_u64, Bytes[0x00_u8]},
      {103_u64, Bytes[0xff_u8]},
    ] of Tuple(UInt64, Bytes),
    [
      {201_u64, Bytes[0x7f_u8]},
      {202_u64, Bytes[0x80_u8]},
      {203_u64, Bytes[0x00_u8, 0xff_u8]},
    ] of Tuple(UInt64, Bytes),
    [
      {301_u64, Bytes[0x7f_u8, 0x80_u8, 0xff_u8]},
      {302_u64, Bytes.empty},
    ] of Tuple(UInt64, Bytes),
  ] of Array(Tuple(UInt64, Bytes))
end

private def event_view_write_part(
  part_path : String,
  profile : CrystalClick::BinaryBulkProfile,
  frame_bytes : Int = 32,
) : String
  type = event_view_type
  tuple_type = type.child_at(0)
  row_values = event_view_rows.map do |items|
    elements = items.map do |number, payload|
      CrystalClick::BinaryValue.tuple(
        tuple_type,
        [
          CrystalClick::BinaryValue.uint64(number),
          CrystalClick::BinaryValue.string(tuple_type.child_at(1), payload),
        ] of CrystalClick::BinaryValue,
      )
    end
    CrystalClick::BinaryValue.array(type, elements)
  end
  granules = [] of Array(CrystalClick::BinaryValue)
  row_values.each_slice(2) { |slice| granules << slice.to_a }
  column = CrystalClick::CompactPartColumn.binary_bulk("a_events", type, granules)
  keys = Slice(UInt64).new(4) { |index| 17_u64 + index.to_u64 * 4_u64 }
  CrystalClick::CompactPartWriter.write_uint64_columns(
    part_path,
    "z_row_id",
    keys,
    [column] of CrystalClick::CompactPartColumn,
    rows_per_mark: 2,
    frame_bytes: frame_bytes,
    mark_format: CrystalClick::CompactMarkFormat::Mrk4,
    profile: profile,
  )
end

private def event_view_range_cuts_frame?(part_path : String, mark_index : Int) : Bool
  context = CrystalClick::CompactPartPhysicalContext.open(part_path)
  event_stream_names = context.physical_roster
    .select { |slot| slot.column_name == "a_events" }
    .map { |slot| slot.stream_name.not_nil! }
  start, finish = context.compact_snapshot_event_range("a_events", event_stream_names, mark_index)
  budget = CrystalClick::CompressedStreamBudget.read_default
  index = CrystalClick::CompressedFrameIndex.new(
    writable_file_bytes(File.join(part_path, "data.bin")),
    budget.limits,
    budget,
  )
  first_frame, after_last_frame = index.touched_frame_bounds(start, finish)
  return false if first_frame >= after_last_frame

  frames = index.frames
  start > frames[first_frame].logical_start || finish < frames[after_last_frame - 1].logical_end
end

private def event_view_collect(table : CrystalClick::TypedPartTable) : Tuple(
  Array(Tuple(Int32, UInt64, UInt64, UInt64, Array(UInt64))),
  Array(Tuple(Int32, Int32, Int32)),
  Array(Tuple(Int32, Int32, Int32, UInt64, Array(UInt8))),
)
  callbacks = [] of Tuple(Int32, UInt64, UInt64, UInt64, Array(UInt64))
  rows = [] of Tuple(Int32, Int32, Int32)
  tuples = [] of Tuple(Int32, Int32, Int32, UInt64, Array(UInt8))
  table.scan_typed_event_views do |batch|
    batch.column_names.should eq(table.columns)
    batch.event_view_batch_sidecar_present?.should be_false
    key_values = batch.values_for("z_row_id")
    batch.values_for("z_row_id", UInt64).should eq(key_values)
    expect_raises(CrystalClick::UnsupportedFormatError) { batch.values_for("a_events") }
    expect_raises(CrystalClick::UnsupportedFormatError) { batch.array_tuple_uint64_string_view_for("z_row_id") }
    callbacks << {
      batch.mark_index,
      batch.mark_row_offset,
      batch.part_row_offset,
      batch.source_row_offset,
      key_values.to_a,
    }
    batch.row_count.not_nil!.should eq(2_u64)
    view = batch.array_tuple_uint64_string_view_for("a_events")
    view.row_count.should eq(2)
    view.each_row do |row_index, row|
      rows << {batch.mark_index, row_index, row.tuple_count}
      tuple_index = 0_i32
      row.each_tuple do |number, string_bytes|
        string_bytes.read_only?.should be_true
        tuples << {batch.mark_index, row_index, tuple_index, number, string_bytes.to_a}
        tuple_index += 1
      end
      tuple_index.should eq(row.tuple_count)
    end
  end
  {callbacks, rows, tuples}
end

describe "Typed Compact ordinary MRK4 Array(Tuple) event views" do
  it "reads exact raw bytes by whole mark with arbitrary names and either projection order" do
    root = File.tempname("crystal-click-event-view-")
    Dir.mkdir(root)
    begin
      part_path = File.join(root, "events", "all_1_1_0")
      FileUtils.mkdir_p(File.dirname(part_path))
      event_view_write_part(part_path, CrystalClick::BinaryBulkProfile.with_size_stream)

      {[
        "a_events",
        "z_row_id",
      ] of String, [
        "z_row_id",
        "a_events",
      ] of String}.each do |projection|
        table = CrystalClick::TypedPartTable.open_selected_typed([part_path], projection)
        table.columns.should eq(projection)
        table.column_types.should eq(projection.map do |name|
          {name, name == "a_events" ? CrystalClick::WideTypePlan::TYPE_ARRAY_TUPLE_UINT64_STRING : "UInt64"}
        end)

        callbacks, rows, tuples = event_view_collect(table)
        callbacks.should eq([
          {0_i32, 0_u64, 0_u64, 0_u64, [17_u64, 21_u64]},
          {1_i32, 0_u64, 2_u64, 2_u64, [25_u64, 29_u64]},
        ])
        rows.should eq([
          {0_i32, 0_i32, 0_i32},
          {0_i32, 1_i32, 3_i32},
          {1_i32, 0_i32, 3_i32},
          {1_i32, 1_i32, 2_i32},
        ])
        tuples.should eq([
          {0_i32, 1_i32, 0_i32, 101_u64, [] of UInt8},
          {0_i32, 1_i32, 1_i32, 102_u64, [0x00_u8]},
          {0_i32, 1_i32, 2_i32, 103_u64, [0xff_u8]},
          {1_i32, 0_i32, 0_i32, 201_u64, [0x7f_u8]},
          {1_i32, 0_i32, 1_i32, 202_u64, [0x80_u8]},
          {1_i32, 0_i32, 2_i32, 203_u64, [0x00_u8, 0xff_u8]},
          {1_i32, 1_i32, 0_i32, 301_u64, [0x7f_u8, 0x80_u8, 0xff_u8]},
          {1_i32, 1_i32, 1_i32, 302_u64, [] of UInt8},
        ])
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "keeps partial-frame bytes stable across nested scans and expires retained views" do
    root = File.tempname("crystal-click-event-view-reentry-")
    Dir.mkdir(root)
    begin
      part_path = File.join(root, "all_1_1_0")
      event_view_write_part(part_path, CrystalClick::BinaryBulkProfile.with_size_stream, frame_bytes: 13)
      event_view_range_cuts_frame?(part_path, 0).should be_true
      event_view_range_cuts_frame?(part_path, 1).should be_true
      table = CrystalClick::TypedPartTable.open_selected_typed(
        [part_path],
        ["a_events", "z_row_id"],
      )

      outer_callbacks = 0
      nested_callbacks = 0
      nested = false
      retained_view = nil.as(CrystalClick::CompactArrayTupleUInt64StringView?)
      table.scan_typed_event_views do |batch|
        outer_callbacks += 1
        next if nested

        view = batch.array_tuple_uint64_string_view_for("a_events")
        retained_view = view
        captured = nil.as(Bytes?)
        view.each_row do |row_index, row|
          next unless row_index == 1
          row.each_tuple do |number, string_bytes|
            captured = string_bytes if number == 103_u64
          end
        end
        captured.not_nil!.to_a.should eq([0xff_u8])
        captured.not_nil!.read_only?.should be_true

        nested = true
        table.scan_typed_event_views do |_nested_batch|
          nested_callbacks += 1
        end
        GC.collect
        view.row_count.should eq(2)
        captured.not_nil!.to_a.should eq([0xff_u8])
      end
      outer_callbacks.should eq(2)
      nested_callbacks.should eq(2)
      GC.collect
      expect_raises(ArgumentError, /Compact Array\(Tuple\) view expired after its callback/) do
        retained_view.not_nil!.each_row { |_row_index, _row| }
      end

      aborted_callbacks = 0
      aborted_view = nil.as(CrystalClick::CompactArrayTupleUInt64StringView?)
      expect_raises(Exception, "event view callback abort") do
        table.scan_typed_event_views do |_batch|
          aborted_callbacks += 1
          aborted_view = _batch.array_tuple_uint64_string_view_for("a_events")
          raise Exception.new("event view callback abort")
        end
      end
      aborted_callbacks.should eq(1)
      expect_raises(ArgumentError) do
        aborted_view.not_nil!.each_row { |_row_index, _row| }
      end

      retry_callbacks = 0
      table.scan_typed_event_views do |_batch|
        retry_callbacks += 1
      end
      retry_callbacks.should eq(2)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "guards same-view row reentry and keeps the next row aligned when a row is skipped" do
    root = File.tempname("crystal-click-event-view-row-guard-")
    Dir.mkdir(root)
    begin
      part_path = File.join(root, "all_1_1_0")
      event_view_write_part(part_path, CrystalClick::BinaryBulkProfile.with_size_stream)
      table = CrystalClick::TypedPartTable.open_selected_typed(
        [part_path],
        ["a_events", "z_row_id"],
      )

      seen_first_mark = [] of Tuple(Int32, UInt64, Array(UInt8))
      seen_after_skip = [] of UInt64
      callbacks = 0
      table.scan_typed_event_views do |batch|
        callbacks += 1
        view = batch.array_tuple_uint64_string_view_for("a_events")
        if batch.mark_index == 0
          retained_row = nil.as(CrystalClick::CompactArrayTupleUInt64StringView::Row?)
          view.each_row do |row_index, row|
            next unless row_index == 1

            retained_row = row
            expect_raises(ArgumentError) do
              view.each_row { |_nested_index, _nested_row| }
            end
            row.each_tuple do |number, string_bytes|
              seen_first_mark << {row_index, number, string_bytes.to_a}
            end
          end
          seen_first_mark.should eq([
            {1_i32, 101_u64, [] of UInt8},
            {1_i32, 102_u64, [0x00_u8]},
            {1_i32, 103_u64, [0xff_u8]},
          ])
          expect_raises(ArgumentError) do
            retained_row.not_nil!.each_tuple { |_number, _string_bytes| }
          end
        else
          view.each_row do |row_index, row|
            if row_index == 0
              row.tuple_count.should eq(3)
              next
            end
            row.each_tuple { |number, _string_bytes| seen_after_skip << number }
          end
        end
      end

      callbacks.should eq(2)
      seen_after_skip.should eq([301_u64, 302_u64])
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "leaves the existing scan_typed nested String output owned and byte-exact" do
    root = File.tempname("crystal-click-event-view-owned-")
    Dir.mkdir(root)
    begin
      part_path = File.join(root, "all_1_1_0")
      event_view_write_part(part_path, CrystalClick::BinaryBulkProfile.with_size_stream)
      table = CrystalClick::TypedPartTable.open_selected_typed(
        [part_path],
        ["z_row_id", "a_events"],
      )
      actual = [] of Array(Tuple(UInt64, Array(UInt8)))
      table.scan_typed(batch_rows: 1) do |batch|
        batch.array_tuple_uint64_string_for("a_events").each do |row|
          actual << row.map { |number, value| {number, value.to_slice.to_a} }
        end
      end
      actual.should eq(event_view_rows.map do |row|
        row.map { |number, payload| {number, payload.to_a} }
      end)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "delivers the healthy prefix before rejecting a late bad checksum with unchanged mtime" do
    root = File.tempname("crystal-click-event-view-checksum-")
    Dir.mkdir(root)
    begin
      part_path = File.join(root, "all_1_1_0")
      event_view_write_part(part_path, CrystalClick::BinaryBulkProfile.with_size_stream)
      data_path = File.join(part_path, "data.bin")
      mtime = Time.unix(1_700_000_000)
      File.utime(mtime, mtime, data_path)
      original_info = File.info(data_path)
      budget = CrystalClick::CompressedStreamBudget.read_default
      index = CrystalClick::CompressedFrameIndex.new(writable_file_bytes(data_path), budget.limits, budget)
      checksum_offset = index.frames.last.compressed_offset
      toggle_checksum = -> do
        File.open(data_path, "r+") do |file|
          file.seek(checksum_offset)
          byte = file.read_byte.not_nil!
          file.seek(checksum_offset)
          file.write_byte(byte ^ 1_u8)
        end
        File.utime(mtime, mtime, data_path)
      end

      table = CrystalClick::TypedPartTable.open_selected_typed([part_path], ["a_events", "z_row_id"])
      seen_marks = [] of Int32
      expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
        table.scan_typed_event_views do |batch|
          seen_marks << batch.mark_index
          batch.values_for("z_row_id").to_a.should eq([17_u64, 21_u64])
          toggle_checksum.call
          changed_info = File.info(data_path)
          changed_info.same_file?(original_info).should be_true
          changed_info.size.should eq(original_info.size)
          changed_info.modification_time.should eq(original_info.modification_time)
        end
      end
      seen_marks.should eq([0_i32])

      toggle_checksum.call
      callbacks, _rows, _tuples = event_view_collect(table)
      callbacks.map(&.[0]).should eq([0_i32, 1_i32])
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "rechecks the geometry of a previously delivered frame on the next mark" do
    root = File.tempname("crystal-click-event-view-geometry-")
    Dir.mkdir(root)
    begin
      part_path = File.join(root, "all_1_1_0")
      event_view_write_part(part_path, CrystalClick::BinaryBulkProfile.with_size_stream)
      data_path = File.join(part_path, "data.bin")
      mtime = Time.unix(1_700_000_000)
      File.utime(mtime, mtime, data_path)
      original_info = File.info(data_path)
      size_offset = CrystalClick::CompressedBlock::CHECKSUM_SIZE.to_i64 + 5_i64
      original_size = File.open(data_path, "rb") do |file|
        file.seek(size_offset)
        file.read_bytes(UInt32, IO::ByteFormat::LittleEndian)
      end
      write_frame_size = ->(size : UInt32) do
        File.open(data_path, "r+b") do |file|
          file.seek(size_offset)
          file.write_bytes(size, IO::ByteFormat::LittleEndian)
        end
        File.utime(mtime, mtime, data_path)
      end

      table = CrystalClick::TypedPartTable.open_selected_typed([part_path], ["a_events", "z_row_id"])
      seen_marks = [] of Int32
      expect_raises(CrystalClick::CorruptPartError, /frame geometry changed since Compact mark-grid admission/) do
        table.scan_typed_event_views do |batch|
          seen_marks << batch.mark_index
          write_frame_size.call(original_size + 1_u32)
          changed_info = File.info(data_path)
          changed_info.same_file?(original_info).should be_true
          changed_info.size.should eq(original_info.size)
          changed_info.modification_time.should eq(original_info.modification_time)
        end
      end
      seen_marks.should eq([0_i32])

      write_frame_size.call(original_size)
      callbacks, _rows, _tuples = event_view_collect(table)
      callbacks.map(&.[0]).should eq([0_i32, 1_i32])
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "rejects unsupported String0 and non-pair selections before the first callback" do
    root = File.tempname("crystal-click-event-view-reject-")
    Dir.mkdir(root)
    begin
      [
        {
          "string0",
          CrystalClick::BinaryBulkProfile.single_stream,
          ["a_events", "z_row_id"] of String,
        },
        {
          "missing-key",
          CrystalClick::BinaryBulkProfile.with_size_stream,
          ["a_events"] of String,
        },
      ].each do |case_name, profile, projection|
        part_path = File.join(root, case_name, "all_1_1_0")
        FileUtils.mkdir_p(File.dirname(part_path))
        event_view_write_part(part_path, profile)
        table = CrystalClick::TypedPartTable.open_selected_typed([part_path], projection)
        callbacks = 0
        expect_raises(CrystalClick::UnsupportedFormatError) do
          table.scan_typed_event_views do |_batch|
            callbacks += 1
          end
        end
        callbacks.should eq(0)
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
