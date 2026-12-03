require "./spec_helper"

module CrystalClick::CompactLowCardinalityCompanionScanProbe
  alias Snapshot = {Int32, Int32, Int32, Int32}

  class_property enabled = false
  class_property watched_data_path = ""
  class_property transient_maps = 0_i32
  class_property retained_maps = 0_i32
  class_property retained_closes = 0_i32
  class_property retained_pointers = Set(UInt64).new
  class_property frame_index_builds = 0_i32
  class_property before_descriptor_open : Proc(Nil)? = nil

  def self.begin_observing(data_path : String) : Nil
    self.watched_data_path = File.expand_path(data_path)
    self.transient_maps = 0_i32
    self.retained_maps = 0_i32
    self.retained_closes = 0_i32
    self.retained_pointers = Set(UInt64).new
    self.frame_index_builds = 0_i32
    self.before_descriptor_open = nil
    self.enabled = true
  end

  def self.stop_observing : Nil
    self.enabled = false
    self.before_descriptor_open = nil
  end

  def self.watching?(path : String) : Bool
    enabled && File.expand_path(path) == watched_data_path
  end

  def self.record_transient_map(path : String) : Nil
    self.transient_maps += 1 if watching?(path)
  end

  def self.record_retained_map(path : String, pointer : UInt64) : Nil
    if watching?(path)
      self.retained_maps += 1
      retained_pointers << pointer
    end
    nil
  end

  def self.record_retained_close(pointer : UInt64) : Nil
    if enabled && retained_pointers.includes?(pointer)
      retained_pointers.delete(pointer)
      self.retained_closes += 1
    end
    nil
  end

  def self.tracks_pointer?(pointer : UInt64) : Bool
    retained_pointers.includes?(pointer)
  end

  def self.record_frame_index : Nil
    self.frame_index_builds += 1 if enabled
  end

  def self.snapshot : Snapshot
    {transient_maps, retained_maps, retained_closes, frame_index_builds}
  end
end

module CrystalClick::MMapDataSource
  def self.with_file(
    path : String,
    expected_size : Int64,
    max_size : Int64,
    retained_mapping_cache : CrystalClick::CompactRetainedDataMappingCache? = nil,
    & : Bytes ->
  ) : Nil
    CompactLowCardinalityCompanionScanProbe.record_transient_map(path)
    previous_def(path, expected_size, max_size, retained_mapping_cache) { |bytes| yield bytes }
  end

  def self.open_mapped_file(
    path : String,
    expected_size : Int64,
    max_size : Int64,
    shared : Bool = false,
  ) : MappedFile
    mapped = previous_def(path, expected_size, max_size, shared: shared)
    CompactLowCardinalityCompanionScanProbe.record_retained_map(
      path,
      mapped.bytes.to_unsafe.address.to_u64,
    )
    mapped
  end

  def self.open_mapped_file(
    path : String,
    expected_size : Int64,
    max_size : Int64,
    shared : Bool = false,
    & : File::Info -> Nil
  ) : MappedFile
    if hook = CompactLowCardinalityCompanionScanProbe.before_descriptor_open
      CompactLowCardinalityCompanionScanProbe.before_descriptor_open = nil
      hook.call
    end
    mapped = previous_def(path, expected_size, max_size, shared: shared) { |info| yield info }
    CompactLowCardinalityCompanionScanProbe.record_retained_map(
      path,
      mapped.bytes.to_unsafe.address.to_u64,
    )
    mapped
  end
end

class CrystalClick::MMapDataSource::MappedFile
  def close : Nil
    pointer = bytes.to_unsafe.address.to_u64
    tracked = CompactLowCardinalityCompanionScanProbe.tracks_pointer?(pointer)
    previous_def
    CompactLowCardinalityCompanionScanProbe.record_retained_close(pointer) if tracked
    nil
  end
end

class CrystalClick::CompressedFrameIndex
  def initialize(data : Bytes, limits : CompressedStreamLimits, budget : CompressedStreamBudget)
    previous_def(data, limits, budget)
    CompactLowCardinalityCompanionScanProbe.record_frame_index
  end
end

private def compact_lc_companion_type(declaration : String) : CrystalClick::BinaryDataType
  CrystalClick::StaticBinaryBulkColumnDeclaration.parse(declaration).not_nil!
end

private def compact_lc_companion_lc_value(type : CrystalClick::BinaryDataType, value : String) : CrystalClick::BinaryValue
  CrystalClick::BinaryValue.low_cardinality(
    type,
    CrystalClick::BinaryValue.string(type.child_at(0), value.to_slice),
  )
end

private def compact_lc_companion_fixture(
  part_path : String,
  mark_format : CrystalClick::CompactMarkFormat,
  include_extra : Bool = false,
) : Tuple(CrystalClick::CompactPartTable, Array(String), Array(UInt64), Array(UInt64))
  row_count = 8
  values = ["first\u0000value", "shared", "shared", "second", "", "third\u00ff", "fourth", "first\u0000value"]
  lc_type = compact_lc_companion_type("LowCardinality(String)")
  uint64_type = compact_lc_companion_type("UInt64")
  lc_granules = values.each_slice(2).map do |rows|
    rows.map { |value| compact_lc_companion_lc_value(lc_type, value) }
  end.to_a
  first_values = Array(UInt64).new(row_count) { |index| 101_u64 + index.to_u64 }
  second_values = Array(UInt64).new(row_count) { |index| 501_u64 + index.to_u64 * 3_u64 }
  first_granules = first_values.each_slice(2).map { |rows| rows.map { |value| CrystalClick::BinaryValue.uint64(value) } }.to_a
  second_granules = second_values.each_slice(2).map { |rows| rows.map { |value| CrystalClick::BinaryValue.uint64(value) } }.to_a

  columns = [
    CrystalClick::CompactPartColumn.binary_bulk("left", uint64_type, first_granules),
    CrystalClick::CompactPartColumn.binary_bulk("right", uint64_type, second_granules),
    CrystalClick::CompactPartColumn.binary_bulk("lc", lc_type, lc_granules),
  ]
  selected = ["lc", "left", "right"]
  if include_extra
    string_type = compact_lc_companion_type("String")
    extra_granules = values.each_slice(2).map do |rows|
      rows.map { |value| CrystalClick::BinaryValue.string(string_type, value.to_slice) }
    end.to_a
    columns << CrystalClick::CompactPartColumn.binary_bulk("extra", string_type, extra_granules)
    selected << "extra"
  end

  keys = Slice(UInt64).new(row_count) { |index| index.to_u64 + 1_u64 }
  CrystalClick::CompactPartWriter.write_uint64_columns(
    part_path,
    "pk",
    keys,
    columns,
    rows_per_mark: 2,
    frame_bytes: 13,
    mark_format: mark_format,
  )
  table = CrystalClick::CompactPartTable.open_selected_typed([part_path], selected)
  {table, values, first_values, second_values}
end

private def compact_lc_companion_scan_rows(
  table : CrystalClick::CompactPartTable,
) : Tuple(Array(String), Array(UInt64), Array(UInt64))
  strings = [] of String
  left = [] of UInt64
  right = [] of UInt64
  table.scan_typed(batch_rows: 2) do |batch|
    batch.low_cardinality_strings_for("lc").each { |value| strings << String.new(value.to_slice) }
    left.concat(batch.values_for("left", UInt64).to_a)
    right.concat(batch.values_for("right", UInt64).to_a)
  end
  {strings, left, right}
end

private def compact_lc_companion_atomic_replace(path : String, bytes : Bytes, modification_time : Time? = nil) : Nil
  replacement_path = "#{path}.replacement"
  File.write(replacement_path, bytes)
  if time = modification_time
    File.utime(time, time, replacement_path)
  end
  File.rename(replacement_path, path)
  nil
end

describe "Compact LowCardinality companion scan image" do
  it "reuses one mapped image and one frame index for mixed MRK3 and MRK4 scans" do
    root = File.tempname("crystal-click-lc-companion-image-")
    Dir.mkdir(root)
    begin
      [CrystalClick::CompactMarkFormat::Mrk3, CrystalClick::CompactMarkFormat::Mrk4].each do |format|
        suffix = format.mrk3? ? "mrk3" : "mrk4"
        part = File.join(root, suffix, "all_1_1_0")
        Dir.mkdir(File.dirname(part))
        table, expected_strings, expected_left, expected_right = compact_lc_companion_fixture(part, format)
        data_path = File.join(part, "data.bin")

        CrystalClick::CompactLowCardinalityCompanionScanProbe.begin_observing(data_path)
        observed_strings, observed_left, observed_right = compact_lc_companion_scan_rows(table)
        snapshot = CrystalClick::CompactLowCardinalityCompanionScanProbe.snapshot
        CrystalClick::CompactLowCardinalityCompanionScanProbe.stop_observing

        observed_strings.should eq(expected_strings)
        observed_left.should eq(expected_left)
        observed_right.should eq(expected_right)
        snapshot.should eq({1, 1, 1, 1})
      end
    ensure
      CrystalClick::CompactLowCardinalityCompanionScanProbe.stop_observing
      FileUtils.rm_rf(root)
    end
  end

  it "keeps the mapped image lazy for LC-only, nonadmitted mixed, and empty candidate scans" do
    root = File.tempname("crystal-click-lc-companion-lazy-")
    Dir.mkdir(root)
    begin
      format = CrystalClick::CompactMarkFormat::Mrk4
      part = File.join(root, "all_1_1_0")
      table, expected, _, _ = compact_lc_companion_fixture(part, format)
      lc_only = CrystalClick::CompactPartTable.open_selected_typed([part], ["lc"])
      part_with_extra = File.join(root, "with-extra", "all_1_1_0")
      Dir.mkdir(File.dirname(part_with_extra))
      compact_lc_companion_fixture(part_with_extra, format, include_extra: true)
      nonadmitted = CrystalClick::CompactPartTable.open_selected_typed([part_with_extra], ["lc", "left", "extra"])
      data_path = File.join(part, "data.bin")

      CrystalClick::CompactLowCardinalityCompanionScanProbe.begin_observing(data_path)
      lc_values = [] of String
      lc_only.scan_typed { |batch| batch.low_cardinality_strings_for("lc").each { |value| lc_values << String.new(value.to_slice) } }
      lc_snapshot = CrystalClick::CompactLowCardinalityCompanionScanProbe.snapshot
      CrystalClick::CompactLowCardinalityCompanionScanProbe.begin_observing(File.join(part_with_extra, "data.bin"))
      nonadmitted.scan_typed { |_batch| }
      nonadmitted_snapshot = CrystalClick::CompactLowCardinalityCompanionScanProbe.snapshot
      CrystalClick::CompactLowCardinalityCompanionScanProbe.begin_observing(data_path)
      table.scan_typed_candidate_marks([[] of Int32]) { |_batch| }
      empty_snapshot = CrystalClick::CompactLowCardinalityCompanionScanProbe.snapshot
      CrystalClick::CompactLowCardinalityCompanionScanProbe.stop_observing

      lc_values.should eq(expected)
      lc_snapshot[1].should eq(0)
      nonadmitted_snapshot[1].should eq(0)
      empty_snapshot.should eq({0, 0, 0, 0})
    ensure
      CrystalClick::CompactLowCardinalityCompanionScanProbe.stop_observing
      FileUtils.rm_rf(root)
    end
  end

  it "closes the retained image after a callback error" do
    root = File.tempname("crystal-click-lc-companion-callback-error-")
    Dir.mkdir(root)
    begin
      part = File.join(root, "all_1_1_0")
      table, _, _, _ = compact_lc_companion_fixture(part, CrystalClick::CompactMarkFormat::Mrk4)
      data_path = File.join(part, "data.bin")
      CrystalClick::CompactLowCardinalityCompanionScanProbe.begin_observing(data_path)

      expect_raises(Exception, "callback sentinel") do
        table.scan_typed do |_batch|
          raise "callback sentinel"
        end
      end
      snapshot = CrystalClick::CompactLowCardinalityCompanionScanProbe.snapshot
      CrystalClick::CompactLowCardinalityCompanionScanProbe.stop_observing
      snapshot[1..2].should eq({1, 1})
    ensure
      CrystalClick::CompactLowCardinalityCompanionScanProbe.stop_observing
      FileUtils.rm_rf(root)
    end
  end

  it "checks the full LC grid before the first callback and binds the image to its source" do
    root = File.tempname("crystal-click-lc-companion-source-guard-")
    Dir.mkdir(root)
    begin
      part = File.join(root, "all_1_1_0")
      table, _, _, _ = compact_lc_companion_fixture(part, CrystalClick::CompactMarkFormat::Mrk4)
      data_path = File.join(part, "data.bin")
      context = CrystalClick::CompactPartPhysicalContext.open(part)
      lc_window = context.read_window("lc", 0, 4)
      final_lc_shard = lc_window.granules.last.shards.reverse.find { |shard| shard.logical_byte_size > 0_u64 } ||
                       raise("LC fixture has no nonempty final mark shard")
      final_lc_byte = final_lc_shard.logical_end - 1
      frame = context.frame_index.frames.find do |candidate|
        candidate.logical_start <= final_lc_byte && candidate.logical_end > final_lc_byte
      end || raise("LC fixture has no frame for its final byte")
      original = writable_file_bytes(data_path)
      damaged = original.dup
      damaged[frame.compressed_offset.to_i + CrystalClick::CompressedBlock::CHECKSUM_SIZE + 9] ^= 0xff_u8
      File.write(data_path, damaged)

      CrystalClick::CompactLowCardinalityCompanionScanProbe.begin_observing(data_path)
      callbacks = 0_i32
      expect_raises(CrystalClick::CorruptPartError) do
        table.scan_typed { |_batch| callbacks += 1 }
      end
      damaged_snapshot = CrystalClick::CompactLowCardinalityCompanionScanProbe.snapshot
      CrystalClick::CompactLowCardinalityCompanionScanProbe.stop_observing
      callbacks.should eq(0)
      damaged_snapshot[1].should eq(0)
      File.write(data_path, original)

      FileUtils.rm_rf(part)
      table, _, _, _ = compact_lc_companion_fixture(part, CrystalClick::CompactMarkFormat::Mrk4)
      original = writable_file_bytes(data_path)
      original_info = File.info(data_path)
      replacement = original.dup
      replaced = false
      CrystalClick::CompactLowCardinalityCompanionScanProbe.begin_observing(data_path)
      CrystalClick::CompactLowCardinalityCompanionScanProbe.before_descriptor_open = -> do
        compact_lc_companion_atomic_replace(data_path, replacement, original_info.modification_time)
        replaced = true
        nil
      end
      callbacks = 0_i32
      expect_raises(CrystalClick::CorruptPartError) do
        table.scan_typed { |_batch| callbacks += 1 }
      end
      race_snapshot = CrystalClick::CompactLowCardinalityCompanionScanProbe.snapshot
      CrystalClick::CompactLowCardinalityCompanionScanProbe.stop_observing
      replaced.should be_true
      callbacks.should eq(0)
      race_snapshot[1..2].should eq({0, 0})
      File.write(data_path, original)
    ensure
      CrystalClick::CompactLowCardinalityCompanionScanProbe.stop_observing
      FileUtils.rm_rf(root)
    end
  end

  it "rejects same-size source replacement before later indexed reads" do
    root = File.tempname("crystal-click-lc-companion-replacement-")
    Dir.mkdir(root)
    begin
      part = File.join(root, "all_1_1_0")
      table, _, _, _ = compact_lc_companion_fixture(part, CrystalClick::CompactMarkFormat::Mrk4)
      data_path = File.join(part, "data.bin")
      original = writable_file_bytes(data_path)
      replacement = original.dup
      replacement[replacement.size - 1] ^= 0x01_u8
      callbacks = 0_i32
      CrystalClick::CompactLowCardinalityCompanionScanProbe.begin_observing(data_path)
      expect_raises(CrystalClick::CorruptPartError) do
        table.scan_typed do |_batch|
          callbacks += 1
          if callbacks == 1
            compact_lc_companion_atomic_replace(data_path, replacement)
          end
        end
      end
      snapshot = CrystalClick::CompactLowCardinalityCompanionScanProbe.snapshot
      CrystalClick::CompactLowCardinalityCompanionScanProbe.stop_observing
      callbacks.should eq(1)
      snapshot[1..2].should eq({1, 1})
      File.write(data_path, original)
    ensure
      CrystalClick::CompactLowCardinalityCompanionScanProbe.stop_observing
      FileUtils.rm_rf(root)
    end
  end
end
