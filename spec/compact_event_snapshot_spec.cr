require "./spec_helper"

class CrystalClick::CompactEventSnapshotRangeCache
  def populated_ranges_for_spec : Int32
    @entries.count { |entry| !entry.nil? }
  end
end

class CrystalClick::CompactEventSnapshotSession
  def populated_event_ranges_for_spec : Int32?
    @snapshot.as?(CrystalClick::CompactEventSnapshotRangeCache).try(&.populated_ranges_for_spec)
  end

  # Inject a bad checksum into the private image after capture.
  def flip_captured_event_checksum_for_spec!(frame_offset : Int64) : Nil
    cache = @snapshot.as(CrystalClick::CompactEventSnapshotRangeCache)
    byte = cache.snapshot.data.to_unsafe + frame_offset.to_i
    byte.value ^= 1_u8
  end
end

private COMPACT_EVENT_SNAPSHOT_ROWS = [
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
  [] of Tuple(UInt64, Bytes),
  [] of Tuple(UInt64, Bytes),
]

private def compact_event_snapshot_write_part(
  part_path : String,
  frame_bytes : Int = 16,
  rows : Array(Array(Tuple(UInt64, Bytes))) = COMPACT_EVENT_SNAPSHOT_ROWS,
  rows_per_mark : Int = 2,
) : String
  event_type = CrystalClick::StaticBinaryBulkColumnDeclaration.parse(
    CrystalClick::WideTypePlan::TYPE_ARRAY_TUPLE_UINT64_STRING,
  ) || raise "event type did not parse"
  tuple_type = event_type.child_at(0)
  rows = rows.map do |items|
    children = items.map do |number, payload|
      CrystalClick::BinaryValue.tuple(
        tuple_type,
        [
          CrystalClick::BinaryValue.uint64(number),
          CrystalClick::BinaryValue.string(tuple_type.child_at(1), payload),
        ] of CrystalClick::BinaryValue,
      )
    end
    CrystalClick::BinaryValue.array(event_type, children)
  end
  granules = [] of Array(CrystalClick::BinaryValue)
  rows.each_slice(rows_per_mark) { |slice| granules << slice.to_a }
  event_column = CrystalClick::CompactPartColumn.binary_bulk("events", event_type, granules)
  keys = Slice(UInt64).new(rows.size) { |index| 17_u64 + index.to_u64 * 4_u64 }
  CrystalClick::CompactPartWriter.write_uint64_columns(
    part_path,
    "id",
    keys,
    [event_column] of CrystalClick::CompactPartColumn,
    rows_per_mark: rows_per_mark,
    frame_bytes: frame_bytes,
    mark_format: CrystalClick::CompactMarkFormat::Mrk4,
    profile: CrystalClick::BinaryBulkProfile.with_size_stream,
  )
end

private def compact_event_snapshot_collect(session, rows_per_mark : Int = 2) : Array({UInt64, Array({UInt64, Array(UInt8)})})
  rows = [] of {UInt64, Array({UInt64, Array(UInt8)})}
  session.scan do |batch|
    batch.column_names.should eq(["id", "events"])
    batch.row_count.not_nil!.should eq(rows_per_mark.to_u64)
    keys = batch.values_for("id", UInt64)
    view = batch.array_tuple_uint64_string_view_for("events")
    view.each_row do |row_index, row|
      row_values = [] of {UInt64, Array(UInt8)}
      row.each_tuple { |number, bytes| row_values << {number, bytes.to_a} }
      rows << {keys[row_index], row_values}
    end
  end
  rows
end

private def compact_event_snapshot_collect_reversed(session) : {Array(UInt64), Array(UInt64)}
  keys = [] of UInt64
  event_values = [] of UInt64
  session.scan do |batch|
    batch.column_names.should eq(["events", "id"])
    # Key slices are callback-scoped; copy here before retaining them.
    keys.concat(batch.values_for("id").to_a)
    view = batch.array_tuple_uint64_string_view_for("events")
    view.each_row do |_row_index, row|
      row.each_tuple { |number, _bytes| event_values << number }
    end
  end
  {keys, event_values}
end

private def compact_event_snapshot_reseal_manifest!(part : String, *changed_names : String) : Nil
  checksums = CrystalClick::PartChecksums.open(part)
  records = checksums.entries.map do |name, entry|
    if changed_names.includes?(name)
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

private def compact_event_snapshot_separate_frames!(part : String, append_string_byte_at : Int32? = nil) : Nil
  physical = CrystalClick::CompactPartPhysicalContext.open(part)
  data = IO::Memory.new
  marks = IO::Memory.new
  endian = IO::ByteFormat::LittleEndian
  slot_count = 0
  physical.granule_count.times do |index|
    keys = physical.read_window("id", index, 1).granules.first
    events = physical.read_window("events", index, 1).granules.first
    slot_count = keys.shards.size + events.shards.size
    # Keep the original MRK4 slot order and bytes, but align each column with
    # its own complete frame. The writer usually packs both into a granule.
    {keys, events}.each do |granule|
      raw = IO::Memory.new
      granule.shards.each do |shard|
        marks.write_bytes(data.size.to_u64, endian)
        marks.write_bytes(raw.size.to_u64, endian)
        raw.write(shard.bytes)
      end
      if granule.same?(events) && index == append_string_byte_at
        raw.write_byte(0_u8)
      end
      data.write(CrystalClick::CompressedMarkWriter.encode_all(raw.to_slice, frame_bytes: raw.size))
    end
    marks.write_bytes(events.row_count, endian)
  end
  slot_count.times do
    marks.write_bytes(data.size.to_u64, endian)
    marks.write_bytes(0_u64, endian)
  end
  marks.write_bytes(0_u64, endian)
  write_bytes(part, "data.bin", data.to_slice)
  write_bytes(part, "data.mrk4", marks.to_slice)
  compact_event_snapshot_reseal_manifest!(part, "data.bin", "data.mrk4")
end

describe "Compact exact event snapshot session" do
  it "rechecks a cached event frame before its callback and permits a restored retry" do
    root = File.tempname("crystal-click-event-snapshot-warm-checksum-")
    Dir.mkdir(root)
    begin
      part = compact_event_snapshot_write_part(File.join(root, "all_1_1_0"))
      physical = CrystalClick::CompactPartPhysicalContext.open(part)
      # The final two rows have empty arrays and use one complete size frame.
      # The earlier marks have strings and exercise the multi-frame fallback.
      event = physical.read_window("events", 2, 1).granules.first
      interval = {event.shards.first.logical_start, event.shards.last.logical_end}
      bounds = physical.frame_index.touched_frame_bounds(*interval)
      bounds[1].should eq(bounds[0] + 1)
      frame = physical.frame_index.frames[bounds[0]]
      frame.logical_start.should eq(interval[0])
      frame.logical_end.should eq(interval[1])

      table = CrystalClick::TypedPartTable.open_selected_typed([part], ["id", "events"])
      table.with_compact_event_snapshot do |session|
        expected = compact_event_snapshot_collect(session)
        session.populated_event_ranges_for_spec.should eq(1)
        session.flip_captured_event_checksum_for_spec!(frame.compressed_offset)
        seen_marks = [] of Int32
        begin
          expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
            session.scan { |batch| seen_marks << batch.mark_index }
          end
          seen_marks.should eq([0, 1])
        ensure
          session.flip_captured_event_checksum_for_spec!(frame.compressed_offset)
        end
        compact_event_snapshot_collect(session).should eq(expected)
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "falls back for an oversized complete event frame beside a cached small mark" do
    root = File.tempname("crystal-click-event-snapshot-oversized-fallback-")
    Dir.mkdir(root)
    begin
      small_payload = Bytes[0x2a_u8, 0x00_u8, 0xff_u8]
      large_payload = Bytes.new(CrystalClick::CompactEventSnapshotRangeCache::MAX_RANGE_BYTES + 64) do |index|
        (index % 251).to_u8
      end
      rows = [
        [{11_u64, small_payload}] of Tuple(UInt64, Bytes),
        [{22_u64, large_payload}] of Tuple(UInt64, Bytes),
      ] of Array(Tuple(UInt64, Bytes))
      part = compact_event_snapshot_write_part(
        File.join(root, "all_1_1_0"),
        frame_bytes: 512 * 1024,
        rows: rows,
        rows_per_mark: 1,
      )
      compact_event_snapshot_separate_frames!(part)

      physical = CrystalClick::CompactPartPhysicalContext.open(part)
      ranges = Array.new(2) do |mark_index|
        event = physical.read_window("events", mark_index, 1).granules.first
        {event.shards.first.logical_start, event.shards.last.logical_end}
      end
      small_start, small_finish = ranges[0]
      large_start, large_finish = ranges[1]
      (small_finish - small_start).should be <= CrystalClick::CompactEventSnapshotRangeCache::MAX_RANGE_BYTES
      (large_finish - large_start).should be > CrystalClick::CompactEventSnapshotRangeCache::MAX_RANGE_BYTES
      CrystalClick::CompressedMarkReader.cacheable_single_frame_range?(
        physical.frame_index, small_start, small_finish,
      ).should be_true
      CrystalClick::CompressedMarkReader.cacheable_single_frame_range?(
        physical.frame_index, large_start, large_finish,
      ).should be_true
      CrystalClick::CompactEventSnapshotRangeCache.cacheable_range?(
        physical.frame_index, large_start, large_finish,
      ).should be_false

      expected = [
        {17_u64, [{11_u64, small_payload.to_a}] of {UInt64, Array(UInt8)}},
        {21_u64, [{22_u64, large_payload.to_a}] of {UInt64, Array(UInt8)}},
      ] of {UInt64, Array({UInt64, Array(UInt8)})}
      table = CrystalClick::TypedPartTable.open_selected_typed([part], ["id", "events"])
      table.with_compact_event_snapshot do |session|
        session.populated_event_ranges_for_spec.should eq(0)
        2.times do
          compact_event_snapshot_collect(session, 1).should eq(expected)
          session.populated_event_ranges_for_spec.should eq(1)
        end
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "reuses one authenticated image with exact empty and zero-byte String lanes" do
    root = File.tempname("crystal-click-event-snapshot-")
    Dir.mkdir(root)
    begin
      part = compact_event_snapshot_write_part(File.join(root, "all_1_1_0"))
      table = CrystalClick::TypedPartTable.open_selected_typed([part], ["id", "events"])
      table.compact_event_snapshot_contexts_same?.should be_true
      expected = [
        {17_u64, [] of {UInt64, Array(UInt8)}},
        {21_u64, [
          {101_u64, [] of UInt8},
          {102_u64, [0x00_u8]},
          {103_u64, [0xff_u8]},
        ] of {UInt64, Array(UInt8)}},
        {25_u64, [
          {201_u64, [0x7f_u8]},
          {202_u64, [0x80_u8]},
          {203_u64, [0x00_u8, 0xff_u8]},
        ] of {UInt64, Array(UInt8)}},
        {29_u64, [
          {301_u64, [0x7f_u8, 0x80_u8, 0xff_u8]},
          {302_u64, [] of UInt8},
        ] of {UInt64, Array(UInt8)}},
        {33_u64, [] of {UInt64, Array(UInt8)}},
        {37_u64, [] of {UInt64, Array(UInt8)}},
      ] of {UInt64, Array({UInt64, Array(UInt8)})}

      table.with_compact_event_snapshot do |session|
        compact_event_snapshot_collect(session).should eq(expected)
        GC.collect
        compact_event_snapshot_collect(session).should eq(expected)
      end

      callbacks = 0
      table.scan_typed_event_views do |_batch|
        callbacks += 1
      end
      callbacks.should eq(3)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "supports reversed selection and copies callback-scoped keys" do
    root = File.tempname("crystal-click-event-snapshot-reversed-")
    Dir.mkdir(root)
    begin
      part = compact_event_snapshot_write_part(File.join(root, "all_1_1_0"))
      table = CrystalClick::TypedPartTable.open_selected_typed([part], ["events", "id"])
      table.compact_event_snapshot_contexts_same?.should be_true

      keys = [] of UInt64
      event_values = [] of UInt64
      table.with_compact_event_snapshot do |session|
        keys, event_values = compact_event_snapshot_collect_reversed(session)
      end
      keys.should eq([17_u64, 21_u64, 25_u64, 29_u64, 33_u64, 37_u64])
      event_values.should eq([101_u64, 102_u64, 103_u64, 201_u64, 202_u64, 203_u64, 301_u64, 302_u64])
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "rejects a wrong selected shape before invoking the lexical callback" do
    root = File.tempname("crystal-click-event-snapshot-shape-")
    Dir.mkdir(root)
    begin
      part = compact_event_snapshot_write_part(File.join(root, "all_1_1_0"))
      table = CrystalClick::TypedPartTable.open_selected_typed([part], ["id"])
      callbacks = 0
      expect_raises(CrystalClick::UnsupportedFormatError, /event views require one ordinary MRK4/) do
        table.with_compact_event_snapshot do |_session|
          callbacks += 1
        end
      end
      callbacks.should eq(0)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "rejects a coalesced event range that cuts a compressed frame before callbacks" do
    root = File.tempname("crystal-click-event-snapshot-split-")
    Dir.mkdir(root)
    begin
      part = compact_event_snapshot_write_part(File.join(root, "all_1_1_0"), frame_bytes: 7)
      table = CrystalClick::TypedPartTable.open_selected_typed([part], ["id", "events"])
      callbacks = 0
      expect_raises(CrystalClick::UnsupportedFormatError, /range cuts through a compressed frame/) do
        table.with_compact_event_snapshot do |_session|
          callbacks += 1
        end
      end
      callbacks.should eq(0)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "rejects a same-size post-admission mutation before exposing a session" do
    root = File.tempname("crystal-click-event-snapshot-hash-")
    Dir.mkdir(root)
    begin
      part = compact_event_snapshot_write_part(File.join(root, "all_1_1_0"))
      table = CrystalClick::TypedPartTable.open_selected_typed([part], ["id", "events"])
      path = File.join(part, "data.bin")
      original = writable_file_bytes(path)
      bytes = original.dup
      bytes[bytes.size - 1] ^= 1_u8
      File.open(path, "wb") { |file| file.write(bytes) }

      callbacks = 0
      expect_raises(CrystalClick::CorruptPartError, /hash differs/) do
        table.with_compact_event_snapshot do |session|
          session.scan { |_batch| callbacks += 1 }
        end
      end
      callbacks.should eq(0)

      File.open(path, "wb") { |file| file.write(original) }
      table.with_compact_event_snapshot do |session|
        compact_event_snapshot_collect(session).size.should eq(6)
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "keeps a captured image stable after source mutation and retries with fresh scan credits" do
    root = File.tempname("crystal-click-event-snapshot-retry-")
    Dir.mkdir(root)
    begin
      part = compact_event_snapshot_write_part(File.join(root, "all_1_1_0"))
      table = CrystalClick::TypedPartTable.open_selected_typed([part], ["id", "events"])
      retained = nil.as(CrystalClick::CompactEventSnapshotSession?)
      abort_error = Exception.new("event snapshot callback abort")

      table.with_compact_event_snapshot do |session|
        retained = session
        expect_raises(ArgumentError, /already scanning/) do
          session.scan do |_batch|
            session.scan { |_nested| }
          end
        end

        2.times do
          expect_raises(ArgumentError, /scope is already open/) do
            table.with_compact_event_snapshot do |nested|
              nested.scan { |_batch| }
            end
          end
        end
        compact_event_snapshot_collect(session).size.should eq(6)

        expect_raises(Exception, "event snapshot callback abort") do
          session.scan do |_batch|
            raise abort_error
          end
        end.should be(abort_error)

        path = File.join(part, "data.bin")
        original = writable_file_bytes(path)
        original[0] ^= 1_u8
        File.open(path, "wb") { |file| file.write(original) }
        compact_event_snapshot_collect(session).size.should eq(6)

        expect_raises(ArgumentError, /owner fiber/) do
          errors = Channel(Exception?).new(1)
          spawn do
            error = nil.as(Exception?)
            begin
              session.scan { |_batch| }
            rescue ex : Exception
              error = ex
            ensure
              errors.send(error)
            end
          end
          if error = errors.receive
            raise error
          end
        end
      end

      expect_raises(ArgumentError, /closed/) do
        retained.not_nil!.scan { |_batch| }
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "rejects extra String payload bytes in a correctly checksummed event frame" do
    root = File.tempname("crystal-click-event-snapshot-string-extent-")
    Dir.mkdir(root)
    begin
      part = compact_event_snapshot_write_part(File.join(root, "all_1_1_0"))
      compact_event_snapshot_separate_frames!(part, append_string_byte_at: 1)

      table = CrystalClick::TypedPartTable.open_selected_typed([part], ["id", "events"])
      live_marks = [] of Int32
      expect_raises(CrystalClick::CorruptPartError, /callback contains trailing bytes/) do
        table.scan_typed_event_views { |batch| live_marks << batch.mark_index }
      end
      live_marks.should eq([0])

      table = CrystalClick::TypedPartTable.open_selected_typed([part], ["id", "events"])
      snapshot_marks = [] of Int32
      table.with_compact_event_snapshot do |session|
        expect_raises(CrystalClick::CorruptPartError, /callback contains trailing bytes/) do
          session.scan { |batch| snapshot_marks << batch.mark_index }
        end
      end
      snapshot_marks.should eq([0])
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "checks a selected late frame checksum after admitting the resealed outer file" do
    root = File.tempname("crystal-click-event-snapshot-checksum-")
    Dir.mkdir(root)
    begin
      part = compact_event_snapshot_write_part(File.join(root, "all_1_1_0"))
      physical = CrystalClick::CompactPartPhysicalContext.open(part)
      damaged_mark = 1
      damaged_window = physical.read_window("events", damaged_mark, 1).granules.first
      damaged_shard = damaged_window.shards.reverse_each.find { |shard| shard.logical_end > shard.logical_start } ||
                      raise "fixture has no nonempty event range"
      bounds = physical.frame_index.touched_frame_bounds(damaged_shard.logical_start, damaged_shard.logical_end)
      damaged_frame = physical.frame_index.frames[bounds[1] - 1]

      (0...damaged_mark).each do |mark|
        ["id", "events"].each do |column|
          prior = physical.read_window(column, mark, 1).granules.first
          prior.shards.each do |shard|
            next if shard.logical_end <= shard.logical_start
            prior_bounds = physical.frame_index.touched_frame_bounds(shard.logical_start, shard.logical_end)
            (prior_bounds[0]...prior_bounds[1]).each do |frame_index|
              physical.frame_index.frames[frame_index].compressed_offset.should_not eq(damaged_frame.compressed_offset)
            end
          end
        end
      end

      data_path = File.join(part, "data.bin")
      bytes = writable_file_bytes(data_path)
      bytes[damaged_frame.compressed_offset.to_i] ^= 1_u8
      File.open(data_path, "wb") { |file| file.write(bytes) }
      compact_event_snapshot_reseal_manifest!(part, "data.bin")

      table = CrystalClick::TypedPartTable.open_selected_typed([part], ["id", "events"])
      seen_marks = [] of Int32
      expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
        table.with_compact_event_snapshot do |session|
          session.scan do |batch|
            seen_marks << batch.mark_index
          end
        end
      end
      seen_marks.should eq([0])
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
