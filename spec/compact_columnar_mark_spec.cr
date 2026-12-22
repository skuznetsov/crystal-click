require "./spec_helper"
require "file_utils"
require "../scripts/support/compact_physical_context_w259_fixture"
require "../scripts/support/compact_columnar_mark_fixture"

include CompactColumnarMarkFixture

class CrystalClick::CompactPartPhysicalWindow
  def ccm_authenticated_shard_bytes_for_spec(mark : Int, slot_index : Int) : Bytes
    shard_bytes_for_authenticated_reader(mark, slot_index)
  end
end

struct CrystalClick::CompactColumnarIntSpan
  def ccm_owner_for_spec : Array(Int32)
    @owner
  end
end

class CrystalClick::CompactColumnarMark
  def ccm_slab_owners_for_spec
    {@node_counts.ccm_owner_for_spec, @array_offsets.ccm_owner_for_spec, @string_offsets.ccm_owner_for_spec}
  end

  def ccm_window_for_spec : CrystalClick::CompactPartPhysicalWindow
    @owner.as(CrystalClick::CompactPartPhysicalWindow)
  end

  def ccm_each_lane_for_spec(& : String, Bytes ->) : Nil
    @lanes.size.should eq(@plan.role_count)
    @lanes.each_with_index { |lane, index| yield @plan.role_at(index), lane }
  end
end

class CrystalClick::CompactBinaryBulkColumnReader
  def ccm_callback_roster_for_spec : Array(String)
    @normalizer.expected_physical_callback_roster
  end
end

class CrystalClick::CompactColumnarPlan
  def decode_mark_for_spec(
    streams : CrystalClick::BinaryBulkStreams,
    row_count : UInt64,
    budget : CrystalClick::BinaryCodecBudget,
  ) : CrystalClick::CompactColumnarMark
    decode_mark(streams, row_count, budget)
  end
end

private def ccm_nested_tuple(
  tuple_type : CrystalClick::BinaryDataType,
  strings : Array(String?),
) : CrystalClick::BinaryValue
  array_type = tuple_type.child_at(0)
  nullable_type = array_type.child_at(0)
  values = strings.map do |value|
    if value.nil?
      CrystalClick::BinaryValue.nullable(nullable_type)
    else
      string = CrystalClick::BinaryValue.string(nullable_type.child_at(0), value.not_nil!.to_slice)
      CrystalClick::BinaryValue.nullable(nullable_type, string)
    end
  end
  CrystalClick::BinaryValue.tuple(
    tuple_type,
    [CrystalClick::BinaryValue.array(array_type, values)] of CrystalClick::BinaryValue,
  )
end

private def ccm_partial_frame_intersection?(part_path : String, column_name : String, mark_index : Int) : Bool
  physical = CrystalClick::CompactPartPhysicalContext.open(part_path)
  window = physical.read_window(column_name, mark_index, 1)
  data = File.read(File.join(part_path, "data.bin")).to_slice
  frames = CrystalClick::CompressedFrameIndex.new(
    data,
    CrystalClick::CompressedStreamLimits.new,
    CrystalClick::CompressedStreamBudget.read_default,
  ).frames
  window.granules.first.shards.any? do |shard|
    next false if shard.logical_start == shard.logical_end
    frames.any? do |frame|
      (frame.logical_start < shard.logical_start && shard.logical_start < frame.logical_end) ||
        (frame.logical_start < shard.logical_end && shard.logical_end < frame.logical_end)
    end
  end
end

private def ccm_replace_lane(
  source : CrystalClick::BinaryBulkStreams,
  role : String,
  bytes : Bytes,
) : CrystalClick::BinaryBulkStreams
  streams = Hash(String, CrystalClick::BinaryBulkStream).new
  source.roles.each do |candidate|
    lane = source.stream(candidate)
    streams[candidate] = if candidate == role
                           CrystalClick::BinaryBulkStream.new(bytes, lane.offsets)
                         else
                           lane
                         end
  end
  CrystalClick::BinaryBulkStreams.new(source.mark_count, streams)
end

private def ccm_replace_single_mark_lane(
  source : CrystalClick::BinaryBulkStreams,
  role : String,
  bytes : Bytes,
) : CrystalClick::BinaryBulkStreams
  raise ArgumentError.new("replacement helper requires one mark") unless source.mark_count == 1
  streams = Hash(String, CrystalClick::BinaryBulkStream).new
  source.roles.each do |candidate|
    lane = source.stream(candidate)
    streams[candidate] = if candidate == role
                           CrystalClick::BinaryBulkStream.new(bytes, [0_u64, bytes.size.to_u64])
                         else
                           lane
                         end
  end
  CrystalClick::BinaryBulkStreams.new(1, streams)
end

private def ccm_assert_exact_single_mark_grid(streams : CrystalClick::BinaryBulkStreams) : Nil
  streams.roles.each do |role|
    lane = streams.stream(role)
    lane.offset_count.should eq(2)
    lane.offset_at(0).should eq(0_u64)
    lane.offset_at(1).should eq(lane.byte_size.to_u64)
  end
end

private def ccm_open_transport_reader(
  part_path : String,
  type : CrystalClick::BinaryDataType,
  limits : CrystalClick::CompressedStreamLimits,
) : Tuple(CrystalClick::CompactBinaryBulkColumnReader, CrystalClick::CompressedStreamBudget)
  budget = CrystalClick::CompressedStreamBudget.new(limits)
  reader = CrystalClick::CompactBinaryBulkColumnReader.open(
    part_path,
    "items",
    type,
    transport_limits: limits,
    transport_budget: budget,
    columnar: true,
  )
  {reader, budget}
end

private def ccm_read_retained_root(
  part_path : String,
  type : CrystalClick::BinaryDataType,
  mark_index : Int,
) : CrystalClick::CompactColumnarView
  reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "items", type, columnar: true)
  reader.read_columnar_mark(mark_index).root
end

private def ccm_assert_borrowed_callback_lanes(
  mark : CrystalClick::CompactColumnarMark,
  type : CrystalClick::BinaryDataType,
  column_name : String,
  profile : CrystalClick::BinaryBulkProfile,
  physical_names : Array(String),
) : Nil
  physical = CrystalClick::BinaryBulkPhysicalPlan.new(type, column_name, profile)
  owner = mark.ccm_window_for_spec
  owner.mark_count.should eq(1)
  mark.ccm_each_lane_for_spec do |role, borrowed|
    borrowed.read_only?.should be_true
    physical_name = physical.stream_names[role]?
    physical_name.should_not be_nil
    slot_index = physical_names.index(physical_name.not_nil!)
    slot_index.should_not be_nil
    expected = owner.ccm_authenticated_shard_bytes_for_spec(owner.first_mark, slot_index.not_nil!)
    borrowed.size.should eq(expected.size)
    if borrowed.size > 0
      borrowed.to_unsafe.address.should eq(expected.to_unsafe.address)
    end
  end
  nil
end

describe "Compact columnar MRK4 marks" do
  it "reads every row of a selected mark and writes exact RowBinary" do
    root = File.tempname("crystal-click-columnar-mark-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      uint32 = CrystalClick::BinaryDataType.primitive("UInt32")
      int32 = CrystalClick::BinaryDataType.primitive("Int32")
      nullable_int32 = CrystalClick::BinaryDataType.nullable(int32)
      tuple = CrystalClick::BinaryDataType.tuple(
        [uint32, nullable_int32] of CrystalClick::BinaryDataType,
        ["x", "y"] of String,
      )
      array_type = CrystalClick::BinaryDataType.array(tuple)
      rows = ccm_rows(array_type)
      ccm_write_part(part_path, "items", array_type, rows)
      ccm_partial_frame_intersection?(part_path, "items", 1).should be_true

      expect_raises(CrystalClick::UnsupportedFormatError) do
        CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "items", array_type)
      end
      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "items", array_type, columnar: true)
      # The normalizer's exported roster must not expose the prepared names
      # or the array used to validate later live callbacks.
      detached_roster = reader.ccm_callback_roster_for_spec
      detached_roster.first.to_unsafe[0] = 'X'.ord.to_u8
      detached_roster.pop
      reader.ccm_callback_roster_for_spec.should eq(reader.physical_stream_names)

      mark = reader.read_columnar_mark(1)
      ccm_assert_borrowed_callback_lanes(
        mark,
        array_type,
        "items",
        reader.ordinary_profile,
        reader.physical_stream_names,
      )
      mark.row_count.should eq(2)

      root_view = mark.root
      root_view.count.should eq(2)
      root_view.array_range(0).should eq(0...1)
      root_view.array_range(1).should eq(1...1)
      expect_raises(IndexError) { root_view.array_range(2) }
      expect_raises(IndexError) { root_view.array_values(-1) }
      expect_raises(ArgumentError) { root_view.tuple_child(0) }
      values = root_view.array_values(0)
      values.count.should eq(1)
      x_bytes = values.tuple_child(0).leaf_bytes(0)
      x_bytes.to_a.should eq(Bytes[4_u8, 3_u8, 2_u8, 1_u8].to_a)
      x_bytes.read_only?.should be_true
      expect_raises(IndexError) { values.tuple_child(2) }
      expect_raises(IndexError) { values.tuple_child(0).leaf_bytes(1) }
      nullable_y = values.tuple_child(1)
      nullable_y.nullable_null?(0).should be_false
      nullable_y.nullable_child(0).not_nil!.leaf_bytes(0).to_a.should eq(Bytes[0xfe_u8, 0xff_u8, 0xff_u8, 0xff_u8].to_a)

      actual = IO::Memory.new
      mark.write_row_binary(actual)
      actual.to_slice.should eq(Bytes[1_u8, 4_u8, 3_u8, 2_u8, 1_u8, 0_u8, 0xfe_u8, 0xff_u8, 0xff_u8, 0xff_u8, 0_u8])

      limits = CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS
      legacy_budget = CrystalClick::BinaryCodecBudget.new(limits)
      legacy_reader = CrystalClick::CompactBinaryBulkColumnReader.open(
        part_path,
        "items",
        array_type,
        columnar: true,
        codec_budget: legacy_budget,
      )
      legacy_before = {legacy_budget.node_count, legacy_budget.element_count, legacy_budget.wire_byte_count}
      legacy_reader.read_marks(1, 1)
      legacy_delta = {
        legacy_budget.node_count - legacy_before[0],
        legacy_budget.element_count - legacy_before[1],
        legacy_budget.wire_byte_count - legacy_before[2],
      }

      columnar_budget = CrystalClick::BinaryCodecBudget.new(limits)
      columnar_reader = CrystalClick::CompactBinaryBulkColumnReader.open(
        part_path,
        "items",
        array_type,
        columnar: true,
        codec_budget: columnar_budget,
      )
      columnar_before = {columnar_budget.node_count, columnar_budget.element_count, columnar_budget.wire_byte_count}
      columnar_reader.read_columnar_mark(1)
      columnar_delta = {
        columnar_budget.node_count - columnar_before[0],
        columnar_budget.element_count - columnar_before[1],
        columnar_budget.wire_byte_count - columnar_before[2],
      }
      columnar_delta.should eq(legacy_delta)

      retained_view = ccm_read_retained_root(part_path, array_type, 1)
      reader.read_columnar_mark(2).row_count.should eq(2)
      GC.collect
      retained_view.array_values(0).tuple_child(0).leaf_bytes(0).to_a.should eq(Bytes[4_u8, 3_u8, 2_u8, 1_u8].to_a)
      retained_view.array_range(1).should eq(1...1)

      expect_raises(ArgumentError) { reader.read_columnar_mark(-1) }
      expect_raises(ArgumentError) { reader.read_columnar_mark(reader.mark_count) }
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "enumerates a mark window with equivalent output and logical charges" do
    root = File.tempname("crystal-click-columnar-mark-window-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      array_type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
      rows = (1_u64..260_u64).map do |value|
        CrystalClick::BinaryValue.array(array_type, [CrystalClick::BinaryValue.uint64(value)])
      end.to_a
      ccm_write_part(part_path, "items", array_type, rows)
      limits = CrystalClick::CompressedStreamLimits.new
      direct, direct_budget = ccm_open_transport_reader(part_path, array_type, limits)
      scanned, scanned_budget = ccm_open_transport_reader(part_path, array_type, limits)

      expected = IO::Memory.new
      direct.read_columnar_mark(127_i8).write_row_binary(expected)
      expected_nested = IO::Memory.new
      direct.read_columnar_mark(0).write_row_binary(expected_nested)
      direct.read_columnar_mark(128).write_row_binary(expected)
      retained = [] of CrystalClick::CompactColumnarMark
      nested = IO::Memory.new
      scanned.each_columnar_mark(127_i8, 2_i8) do |mark|
        if retained.empty?
          scanned.each_columnar_mark(0, 1) { |inner| inner.write_row_binary(nested) }
        end
        retained << mark
      end
      nested.to_slice.should eq(expected_nested.to_slice)
      scanned_charges = scanned_budget.charge_snapshot
      direct_charges = direct_budget.charge_snapshot
      scanned_charges.records.should eq(direct_charges.records)
      scanned_charges.result_bytes.should eq(direct_charges.result_bytes)
      scanned_charges.file_bytes.should be < direct_charges.file_bytes
      scanned_charges.decoded_bytes.should be <= direct_charges.decoded_bytes

      before_empty = scanned_budget.charge_snapshot
      scanned.each_columnar_mark(scanned.mark_count, 0) { raise "empty window yielded a mark" }
      scanned_budget.charge_snapshot.should eq(before_empty)
      expect_raises(ArgumentError) do
        scanned.each_columnar_mark(scanned.mark_count, 1) { raise "invalid window yielded a mark" }
      end

      GC.collect
      actual = IO::Memory.new
      retained.each { |mark| mark.write_row_binary(actual) }
      retained.size.should eq(2)
      actual.to_slice.should eq(expected.to_slice)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "isolates slab ranges, handles oversized reservations and preserves earlier offsets" do
    slab = CrystalClick::CompactColumnarIntSlab.new
    first = slab.reserve(1023)
    first[1022] = 91
    large = slab.reserve(CrystalClick::CompactColumnarIntSlab::MAX_SLAB + 1)
    large[0] = 17
    last = slab.reserve(1)
    last.ccm_owner_for_spec.same?(first.ccm_owner_for_spec).should be_true
    last[0] = 42
    expect_raises(IndexError) { first[1023] }
    expect_raises(IndexError) { last[-1] = 0 }
    expect_raises(IndexError) { last.subspan(1, 1) }
    next_slab = slab.reserve(1)
    next_slab.ccm_owner_for_spec.same?(first.ccm_owner_for_spec).should be_false
    next_slab[0] = 33
    first[1022].should eq(91)
    last[0].should eq(42)
    large[0].should eq(17)
  end

  it "retains independent Array and String offsets after nested scans and mapping teardown" do
    root = File.tempname("crystal-click-retained-offsets-")
    part_path = File.join(root, "all_1_1_0")
    retained = [] of CrystalClick::CompactColumnarMark
    expected = [] of Bytes
    begin
      Dir.mkdir(root)
      t = CrystalClick::BinaryDataType
      type = t.tuple([t.array(t.nullable(t.primitive("String")))], ["items"])
      rows = Array(CrystalClick::BinaryValue).new(160) do |index|
        values = Array(String?).new(index % 5) do |child|
          child == 1 ? nil : "#{index}/#{child}"
        end
        output = IO::Memory.new
        output.write_byte(values.size.to_u8)
        values.each do |value|
          if value
            output.write_byte(0_u8)
            output.write_byte(value.bytesize.to_u8)
            output << value
          else
            output.write_byte(1_u8)
          end
        end
        expected << output.to_slice.dup
        ccm_nested_tuple(type, values)
      end
      ccm_write_part(part_path, "nested", type, rows, CrystalClick::BinaryBulkProfile.with_size_stream, frame_bytes: 4096)
      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "nested", type, columnar: true)
      reader.each_columnar_mark(0, 80, immutable: true) do |mark|
        if retained.size == 31
          reader.each_columnar_mark(79, 1) do |inner|
            inner.root.tuple_child(0).array_values(1).count.should eq(4)
          end
        end
        retained << mark
      end
      reader.each_columnar_mark(0, 80) { |mark| mark.root.count.should eq(2) }
    ensure
      FileUtils.rm_rf(root)
    end

    GC.collect
    retained.size.should eq(80)
    first_owners = retained.first.ccm_slab_owners_for_spec
    second_owners = retained[1].ccm_slab_owners_for_spec
    first_owners[0].same?(second_owners[0]).should be_true
    first_owners[1].same?(second_owners[1]).should be_true
    first_owners[1].same?(first_owners[2]).should be_true
    retained.reverse_each.with_index do |mark, index|
      first = (79 - index) * 2
      output = IO::Memory.new
      mark.write_row_binary(output)
      output.to_slice.should eq(expected[first] + expected[first + 1])
      values = mark.root.tuple_child(0).array_values(1)
      values.count.should eq((first + 1) % 5)
      if values.count > 0
        bytes = values.nullable_child(0).not_nil!.leaf_bytes(0)
        bytes.read_only?.should be_true
        String.new(bytes).should eq("#{first + 1}/0")
      end
    end
  end

  it "keeps the physical occurrence bound even for roots without child edges" do
    root = File.tempname("crystal-click-bound-occurrences-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      type = CrystalClick::BinaryDataType.primitive("UInt64")
      rows = Array.new(64) { |i| CrystalClick::BinaryValue.uint64(i.to_u64) }
      ccm_write_part(part_path, "items", type, rows, rows_per_mark: 64)
      limits = CrystalClick::BinaryCodecLimits.new(max_depth: 64, max_nodes: 4096, max_elements: 32, max_bytes: 1_000_000)
      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "items", type, limits, columnar: true)
      expect_raises(CrystalClick::CorruptPartError, /bounded domain/) { reader.read_columnar_mark(0) }
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "enforces the complete wire budget before yielding directly bound lanes" do
    root = File.tempname("crystal-click-bound-budget-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
      rows = [CrystalClick::BinaryValue.array(type, [CrystalClick::BinaryValue.uint64(7_u64)])]
      ccm_write_part(part_path, "items", type, rows)
      limits = CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS
      budget = CrystalClick::BinaryCodecBudget.new(limits)
      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "items", type, codec_budget: budget, columnar: true)
      before = budget.wire_byte_count
      reader.read_marks(0, 1)
      required = (budget.wire_byte_count - before).to_u64
      required.should be > 0_u64
      [false, true].each do |immutable|
        [0_u64, 1_u64].each do |shortfall|
          shared = CrystalClick::BinaryCodecBudget.new(limits)
          scanned = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "items", type, codec_budget: shared, columnar: true)
          shared.charge_wire_bytes(shared.remaining_wire_bytes - required + shortfall)
          if shortfall == 0
            delivered = 0
            scanned.each_columnar_mark(0, 1, immutable: immutable) { |_| delivered += 1 }
            delivered.should eq(1)
            shared.remaining_wire_bytes.should eq(0_u64)
          else
            expect_raises(CrystalClick::CorruptPartError, /byte limit exceeded/) do
              scanned.each_columnar_mark(0, 1, immutable: immutable) { |_| raise "over-budget mark escaped" }
            end
          end
        end
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "rejects an authenticated non-binary null flag before delivery in both scan modes" do
    root = File.tempname("crystal-click-bound-null-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      t = CrystalClick::BinaryDataType
      type = t.array(t.nullable(t.primitive("UInt64")))
      profile = CrystalClick::BinaryBulkProfile.single_stream
      callback = CrystalClick::BinaryBulkPhysicalPlan.new(type, "items", profile).stream_name_for("root.elements.nulls")
      rows = [CrystalClick::BinaryValue.array(type, [CrystalClick::BinaryValue.nullable(type.child_at(0))])]
      ccm_write_part(part_path, "items", type, rows, profile, corrupt_callback_byte: {callback, 0, 2_u8})
      [false, true].each do |immutable|
        reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "items", type, columnar: true)
        expect_raises(CrystalClick::CorruptPartError, /null-map/) do
          reader.each_columnar_mark(0, 1, immutable: immutable) { |_| raise "invalid null flag escaped" }
        end
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "charges each scan independently and decodes a shared frame once per cursor" do
    root = File.tempname("crystal-click-columnar-shared-frame-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      array_type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
      rows = (1_u64..8_u64).map do |value|
        CrystalClick::BinaryValue.array(array_type, [CrystalClick::BinaryValue.uint64(value)])
      end.to_a
      ccm_write_part(part_path, "items", array_type, rows, frame_bytes: 4096)
      physical = CrystalClick::CompactPartPhysicalContext.open(part_path)
      physical.frame_index.frames.size.should eq(1)
      frame = physical.frame_index.frames.first
      reader, budget = ccm_open_transport_reader(part_path, array_type, CrystalClick::CompressedStreamLimits.new)
      data_size = File.info(physical.data_path).size
      initial = budget.charge_snapshot
      reader.each_columnar_mark(0, 2) do |mark|
        if budget.decoded_byte_count == initial.decoded_bytes + frame.decompressed_size
          # A nested scan owns its own cursor and its own file charge.
          before_nested = budget.charge_snapshot
          reader.each_columnar_mark(2, 1) { |nested| nested.write_row_binary(IO::Memory.new) }
          after_nested = budget.charge_snapshot
          after_nested.file_bytes.should eq(before_nested.file_bytes + data_size)
          after_nested.decoded_bytes.should eq(before_nested.decoded_bytes + frame.decompressed_size)
        end
        mark.write_row_binary(IO::Memory.new)
      end
      after_scan = budget.charge_snapshot
      after_scan.file_bytes.should eq(initial.file_bytes + 2 * data_size)
      after_scan.decoded_bytes.should eq(initial.decoded_bytes + 2 * frame.decompressed_size)
      reader.each_columnar_mark(0, 2) { |mark| mark.write_row_binary(IO::Memory.new) }
      after_second = budget.charge_snapshot
      after_second.file_bytes.should eq(after_scan.file_bytes + data_size)
      after_second.decoded_bytes.should eq(after_scan.decoded_bytes + frame.decompressed_size)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "keeps actual file, decode and output limits binding on a shared frame" do
    root = File.tempname("crystal-click-columnar-exact-budget-")
    part = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
      rows = (1_u64..8_u64).map do |value|
        CrystalClick::BinaryValue.array(type, [CrystalClick::BinaryValue.uint64(value)])
      end.to_a
      ccm_write_part(part, "items", type, rows, frame_bytes: 4096)
      probe, budget = ccm_open_transport_reader(part, type, CrystalClick::CompressedStreamLimits.new)
      probe.each_columnar_mark(0, 2) { |_| }
      exact = budget.charge_snapshot
      {nil, "file-byte", "decoded-byte", "result-byte"}.each do |short|
        limits = CrystalClick::CompressedStreamLimits.new(
          max_file_bytes: exact.file_bytes - (short == "file-byte" ? 1 : 0),
          max_decoded_bytes: exact.decoded_bytes - (short == "decoded-byte" ? 1 : 0),
          max_result_bytes: exact.result_bytes - (short == "result-byte" ? 1 : 0),
        )
        reader, actual = ccm_open_transport_reader(part, type, limits)
        delivered = 0
        if short
          expect_raises(CrystalClick::CorruptPartError, /#{short} limit exceeded/) do
            reader.each_columnar_mark(0, 2) { |_| delivered += 1 }
          end
          delivered.should eq(short == "result-byte" ? 1 : 0)
        else
          reader.each_columnar_mark(0, 2) { |_| delivered += 1 }
          delivered.should eq(2)
          actual.charge_snapshot.should eq(exact)
          expect_raises(CrystalClick::CorruptPartError, /file-byte limit exceeded/) do
            reader.each_columnar_mark(0, 1) { |_| raise "unexpected retry" }
          end
        end
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "refreshes a valid rewritten frame without mutating the previous result" do
    root = File.tempname("crystal-click-columnar-rewrite-")
    part = File.join(root, "all_1_1_0")
    other = File.join(root, "all_2_2_0")
    begin
      Dir.mkdir(root)
      type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
      {part, other}.each_with_index do |path, i|
        rows = (1_u64..8_u64).map do |value|
          CrystalClick::BinaryValue.array(type, [CrystalClick::BinaryValue.uint64(value + (i * 10).to_u64)])
        end.to_a
        ccm_write_part(path, "items", type, rows, frame_bytes: 4096)
      end
      path = File.join(part, "data.bin")
      payload = File.read(File.join(other, "data.bin"))
      payload.bytesize.should eq(File.size(path))
      stamp = File.info(path).modification_time
      reader, budget = ccm_open_transport_reader(part, type, CrystalClick::CompressedStreamLimits.new)
      before = budget.charge_snapshot
      retained = [] of CrystalClick::CompactColumnarMark
      reader.each_columnar_mark(0, 2) do |mark|
        retained << mark
        if retained.size == 1
          File.open(path, "r+") { |file| file.write(payload.to_slice) }
          File.utime(stamp, stamp, path)
        end
      end
      actual = IO::Memory.new
      retained.each { |mark| mark.write_row_binary(actual) }
      expected = IO::Memory.new
      [1_u64, 2_u64, 13_u64, 14_u64].each do |value|
        expected.write_byte(1_u8)
        expected.write_bytes(value, IO::ByteFormat::LittleEndian)
      end
      actual.to_slice.should eq(expected.to_slice)
      budget.decoded_byte_count.should eq(before.decoded_bytes + 2 * 8 * 24)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "authenticates a cached frame again after the callback changes its payload" do
    root = File.tempname("crystal-click-columnar-shared-frame-change-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      array_type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
      rows = (1_u64..8_u64).map do |value|
        CrystalClick::BinaryValue.array(array_type, [CrystalClick::BinaryValue.uint64(value)])
      end.to_a
      ccm_write_part(part_path, "items", array_type, rows, frame_bytes: 4096)
      physical = CrystalClick::CompactPartPhysicalContext.open(part_path)
      physical.frame_index.frames.size.should eq(1)
      frame = physical.frame_index.frames.first
      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "items", array_type, columnar: true)
      retained = [] of CrystalClick::CompactColumnarMark
      stamp = File.info(physical.data_path).modification_time
      expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
        reader.each_columnar_mark(0, 2) do |mark|
          retained << mark
          File.open(physical.data_path, "r+") do |file|
            offset = frame.compressed_offset + CrystalClick::CompressedBlock::CHECKSUM_SIZE + 9
            file.seek(offset)
            byte = file.read_byte || raise "missing compressed payload"
            file.seek(offset)
            file.write_byte(byte ^ 0x01_u8)
          end
          File.utime(stamp, stamp, physical.data_path)
        end
      end
      retained.size.should eq(1)
      retained.first.write_row_binary(IO::Memory.new)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "charges a replacement source again even when its size and timestamp match" do
    root = File.tempname("crystal-click-columnar-shared-frame-replace-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      array_type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
      rows = (1_u64..8_u64).map do |value|
        CrystalClick::BinaryValue.array(array_type, [CrystalClick::BinaryValue.uint64(value)])
      end.to_a
      ccm_write_part(part_path, "items", array_type, rows, frame_bytes: 4096)
      physical = CrystalClick::CompactPartPhysicalContext.open(part_path)
      physical.frame_index.frames.size.should eq(1)
      frame = physical.frame_index.frames.first
      reader, budget = ccm_open_transport_reader(part_path, array_type, CrystalClick::CompressedStreamLimits.new)
      source = physical.data_path
      stamp = File.info(source).modification_time
      replacement = File.join(root, "replacement.bin")
      File.write(replacement, File.read(source))
      File.utime(stamp, stamp, replacement)
      size = File.info(source).size
      before = budget.charge_snapshot
      marks = [] of CrystalClick::CompactColumnarMark
      reader.each_columnar_mark(0, 2) do |mark|
        marks << mark
        File.rename(replacement, source) if marks.size == 1
      end
      after = budget.charge_snapshot
      after.file_bytes.should eq(before.file_bytes + 2 * size)
      # The identical authenticated frame can reuse the owned decoded bytes.
      after.decoded_bytes.should eq(before.decoded_bytes + frame.decompressed_size)
      marks.size.should eq(2)
      marks.each { |mark| mark.write_row_binary(IO::Memory.new) }
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "checks the current file after a same-size, same-mtime replacement between marks" do
    root = File.tempname("crystal-click-columnar-mark-replacement-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      array_type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
      rows = (1_u64..8_u64).map do |value|
        CrystalClick::BinaryValue.array(array_type, [CrystalClick::BinaryValue.uint64(value)])
      end.to_a
      ccm_write_part(part_path, "items", array_type, rows)
      physical = CrystalClick::CompactPartPhysicalContext.open(part_path)
      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "items", array_type, columnar: true)
      last_mark = reader.mark_count - 1
      last_shard = physical.read_window("items", last_mark, 1).granules.first.shards.first
      first_frame, _ = physical.frame_index.touched_frame_bounds(last_shard.logical_start, last_shard.logical_end)
      checksum_offset = physical.frame_index.frames[first_frame].compressed_offset.to_i
      data_path = physical.data_path
      stamp = Time.utc(2026, 1, 1)
      File.utime(stamp, stamp, data_path)
      original_info = File.info(data_path)
      replacement = File.join(root, "replacement.bin")
      bad_data = File.read(data_path).to_slice.dup
      bad_data[checksum_offset] ^= 0x01_u8
      File.write(replacement, bad_data)
      File.utime(stamp, stamp, replacement)

      expected = IO::Memory.new
      reader.read_columnar_mark(last_mark - 1).write_row_binary(expected)
      retained = [] of CrystalClick::CompactColumnarMark
      expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
        reader.each_columnar_mark(last_mark - 1, 2) do |mark|
          retained << mark
          retained.size.should eq(1)
          File.rename(replacement, data_path)
          current_info = File.info(data_path)
          current_info.same_file?(original_info).should be_false
          current_info.size.should eq(original_info.size)
          current_info.modification_time.should eq(original_info.modification_time)
        end
      end
      GC.collect
      actual = IO::Memory.new
      retained.first.write_row_binary(actual)
      actual.to_slice.should eq(expected.to_slice)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "preserves nested Array boundaries and floating point payload bits" do
    root = File.tempname("crystal-click-columnar-nested-array-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      float64 = CrystalClick::BinaryDataType.primitive("Float64")
      inner_array = CrystalClick::BinaryDataType.array(float64)
      nested_array = CrystalClick::BinaryDataType.array(inner_array)
      positive_zero = 0_u64
      negative_zero = 0x8000_0000_0000_0000_u64
      nan64 = 0x7ff8_0000_0000_0042_u64
      values_127 = [
        CrystalClick::BinaryValue.float64_bits(positive_zero),
        CrystalClick::BinaryValue.float64_bits(negative_zero),
        CrystalClick::BinaryValue.float64_bits(nan64),
      ] of CrystalClick::BinaryValue
      124.times { values_127 << CrystalClick::BinaryValue.float64_bits(positive_zero) }
      values_128 = (0...128).map { CrystalClick::BinaryValue.float64_bits(positive_zero) }
      first_row = CrystalClick::BinaryValue.array(
        nested_array,
        [
          CrystalClick::BinaryValue.array(inner_array, [] of CrystalClick::BinaryValue),
          CrystalClick::BinaryValue.array(inner_array, values_127),
          CrystalClick::BinaryValue.array(inner_array, values_128),
        ] of CrystalClick::BinaryValue,
      )
      second_row = CrystalClick::BinaryValue.array(nested_array, [] of CrystalClick::BinaryValue)
      ccm_write_part(part_path, "items", nested_array, [first_row, second_row] of CrystalClick::BinaryValue)

      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "items", nested_array, columnar: true)
      mark = reader.read_columnar_mark(0)
      mark.root.array_range(0).should eq(0...3)
      mark.root.array_range(1).should eq(3...3)
      nested = mark.root.array_values(0)
      nested.array_range(0).should eq(0...0)
      nested.array_range(1).should eq(0...127)
      nested.array_range(2).should eq(127...255)
      nested.array_values(1).leaf_bytes(0).to_a.should eq(Bytes[0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8].to_a)
      nested.array_values(1).leaf_bytes(1).to_a.should eq(Bytes[0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0x80_u8].to_a)
      nested.array_values(1).leaf_bytes(2).to_a.should eq(Bytes[0x42_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0_u8, 0xf8_u8, 0x7f_u8].to_a)

      actual = IO::Memory.new
      mark.write_row_binary(actual)
      expected = IO::Memory.new
      expected.write(CrystalClick::BinaryValueCodec.encode_value(first_row))
      expected.write(CrystalClick::BinaryValueCodec.encode_value(second_row))
      actual.to_slice.should eq(expected.to_slice)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "writes WithSizeStream strings across VarUInt length boundaries" do
    root = File.tempname("crystal-click-columnar-string-boundaries-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      string_type = CrystalClick::BinaryDataType.primitive("String")
      array_type = CrystalClick::BinaryDataType.array(string_type)
      lengths = [127, 128, 16_383, 16_384] of Int32
      payloads = lengths.map { |length| String.build(length) { |io| length.times { io << 's' } } }
      first_row = CrystalClick::BinaryValue.array(
        array_type,
        payloads.map { |payload| CrystalClick::BinaryValue.string(string_type, payload.to_slice) },
      )
      second_row = CrystalClick::BinaryValue.array(array_type, [] of CrystalClick::BinaryValue)
      ccm_write_part(
        part_path,
        "items",
        array_type,
        [first_row, second_row] of CrystalClick::BinaryValue,
        CrystalClick::BinaryBulkProfile.with_size_stream,
      )

      reader = CrystalClick::CompactBinaryBulkColumnReader.open(
        part_path,
        "items",
        array_type,
        columnar: true,
      )
      mark = reader.read_columnar_mark(0)
      strings = mark.root.array_values(0)
      strings.count.should eq(4)
      lengths.each_with_index do |length, index|
        strings.leaf_bytes(index).size.should eq(length)
        strings.leaf_bytes(index).should eq(payloads[index].to_slice)
      end

      expected = IO::Memory.new
      expected.write_byte(4_u8)
      expected.write_byte(0x7f_u8)
      expected.write(payloads[0].to_slice)
      expected.write(Bytes[0x80_u8, 0x01_u8])
      expected.write(payloads[1].to_slice)
      expected.write(Bytes[0xff_u8, 0x7f_u8])
      expected.write(payloads[2].to_slice)
      expected.write(Bytes[0x80_u8, 0x80_u8, 0x01_u8])
      expected.write(payloads[3].to_slice)
      expected.write_byte(0_u8)
      actual = IO::Memory.new
      mark.write_row_binary(actual)
      actual.to_slice.should eq(expected.to_slice)
      actual.to_slice.should eq(
        CrystalClick::BinaryValueCodec.encode_value(first_row) +
        CrystalClick::BinaryValueCodec.encode_value(second_row),
      )
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "rejects a malformed physical WithSizeStream payload extent" do
    root = File.tempname("crystal-click-columnar-string-corrupt-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      string_type = CrystalClick::BinaryDataType.primitive("String")
      nullable_string = CrystalClick::BinaryDataType.nullable(string_type)
      array_type = CrystalClick::BinaryDataType.array(nullable_string)
      tuple_type = CrystalClick::BinaryDataType.tuple(
        [array_type] of CrystalClick::BinaryDataType,
        ["items"] of String,
      )
      profile = CrystalClick::BinaryBulkProfile.with_size_stream
      size_role = "root.field.0.elements.nested.string_sizes"
      size_callback = CrystalClick::BinaryBulkPhysicalPlan.new(tuple_type, "nested", profile)
        .stream_name_for(size_role)
      rows = [
        ccm_nested_tuple(tuple_type, ["a"] of String?),
        ccm_nested_tuple(tuple_type, [] of String?),
      ] of CrystalClick::BinaryValue

      # The callback still has a valid authenticated frame/checksum and exact
      # MRK4 extent; only its declared String byte length disagrees with data.
      ccm_write_part(
        part_path,
        "nested",
        tuple_type,
        rows,
        profile,
        corrupt_callback_byte: {size_callback, 0, 2_u8},
      )
      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "nested", tuple_type, columnar: true)
      columnar_error = expect_raises(CrystalClick::CorruptPartError, /callback tape is truncated/) do
        reader.read_columnar_mark(0)
      end
      legacy_reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "nested", tuple_type)
      legacy_error = expect_raises(CrystalClick::CorruptPartError, /callback tape is truncated/) do
        legacy_reader.read_marks(0, 1)
      end
      columnar_error.message.should eq(legacy_error.message)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "honors the exact MRK4 transport record cap on columnar and legacy reads" do
    root = File.tempname("crystal-click-columnar-record-budget-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      uint64 = CrystalClick::BinaryDataType.primitive("UInt64")
      inner_array = CrystalClick::BinaryDataType.array(uint64)
      nested_array = CrystalClick::BinaryDataType.array(inner_array)
      value = CrystalClick::BinaryValue.array(
        nested_array,
        [CrystalClick::BinaryValue.array(inner_array, [CrystalClick::BinaryValue.uint64(9_u64)] of CrystalClick::BinaryValue)] of CrystalClick::BinaryValue,
      )
      empty = CrystalClick::BinaryValue.array(nested_array, [] of CrystalClick::BinaryValue)
      ccm_write_part(part_path, "items", nested_array, [value, empty] of CrystalClick::BinaryValue)

      default_limits = CrystalClick::CompressedStreamLimits.new
      probe_reader, probe_budget = ccm_open_transport_reader(part_path, nested_array, default_limits)
      probe_before = probe_budget.charge_snapshot
      probe_reader.read_columnar_mark(0)
      probe_after = probe_budget.charge_snapshot
      probe_after.file_bytes.should be > probe_before.file_bytes
      probe_after.records.should be > probe_before.records
      probe_after.decoded_bytes.should be > probe_before.decoded_bytes
      probe_after.result_bytes.should be > probe_before.result_bytes
      columnar_delta = {
        probe_after.file_bytes - probe_before.file_bytes,
        probe_after.records - probe_before.records,
        probe_after.decoded_bytes - probe_before.decoded_bytes,
        probe_after.result_bytes - probe_before.result_bytes,
      }

      legacy_probe_reader, legacy_probe_budget = ccm_open_transport_reader(part_path, nested_array, default_limits)
      legacy_probe_before = legacy_probe_budget.charge_snapshot
      legacy_probe_before.should eq(probe_before)
      legacy_probe_reader.read_marks(0, 1)
      legacy_probe_after = legacy_probe_budget.charge_snapshot
      legacy_delta = {
        legacy_probe_after.file_bytes - legacy_probe_before.file_bytes,
        legacy_probe_after.records - legacy_probe_before.records,
        legacy_probe_after.decoded_bytes - legacy_probe_before.decoded_bytes,
        legacy_probe_after.result_bytes - legacy_probe_before.result_bytes,
      }
      columnar_delta.should eq(legacy_delta)

      # Cap each consumptive counter at the successful probe's final total.
      # Both readers must still pass with no headroom after admission.
      exact_records = probe_after.records
      exact_limits = CrystalClick::CompressedStreamLimits.new(
        max_file_bytes: probe_after.file_bytes,
        max_records: exact_records,
        max_decoded_bytes: probe_after.decoded_bytes,
        max_result_bytes: probe_after.result_bytes,
      )
      exact_legacy_reader, exact_legacy_budget = ccm_open_transport_reader(part_path, nested_array, exact_limits)
      exact_legacy_reader.read_marks(0, 1)
      exact_legacy_budget.charge_snapshot.should eq(probe_after)

      exact_columnar_reader, exact_columnar_budget = ccm_open_transport_reader(part_path, nested_array, exact_limits)
      exact_columnar_reader.read_columnar_mark(0)
      exact_columnar_budget.charge_snapshot.should eq(probe_after)

      short_limits = CrystalClick::CompressedStreamLimits.new(max_records: exact_records - 1)
      short_columnar_reader, short_columnar_budget = ccm_open_transport_reader(part_path, nested_array, short_limits)
      columnar_error = expect_raises(CrystalClick::CorruptPartError, /header-record limit exceeded/) do
        short_columnar_reader.read_columnar_mark(0)
      end

      short_legacy_reader, short_legacy_budget = ccm_open_transport_reader(part_path, nested_array, short_limits)
      legacy_error = expect_raises(CrystalClick::CorruptPartError, /header-record limit exceeded/) do
        short_legacy_reader.read_marks(0, 1)
      end
      columnar_error.message.should eq(legacy_error.message)
      short_columnar_budget.record_count.should eq(short_legacy_budget.record_count)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "admits WithSizeStream strings in a different recursive shape and preserves empty child ranges" do
    root = File.tempname("crystal-click-columnar-string-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      string_type = CrystalClick::BinaryDataType.primitive("String")
      nullable_string = CrystalClick::BinaryDataType.nullable(string_type)
      array_type = CrystalClick::BinaryDataType.array(nullable_string)
      tuple_type = CrystalClick::BinaryDataType.tuple(
        [array_type] of CrystalClick::BinaryDataType,
        ["items"] of String,
      )
      rows = [
        ccm_nested_tuple(tuple_type, ["a", nil, String.build(256) { |io| 256.times { io << 's' } }] of String?),
        ccm_nested_tuple(tuple_type, [] of String?),
        ccm_nested_tuple(tuple_type, [] of String?),
        ccm_nested_tuple(tuple_type, [] of String?),
      ] of CrystalClick::BinaryValue
      ccm_write_part(
        part_path,
        "nested",
        tuple_type,
        rows,
        CrystalClick::BinaryBulkProfile.with_size_stream,
      )

      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "nested", tuple_type, columnar: true)
      mixed = reader.read_columnar_mark(0)
      ccm_assert_borrowed_callback_lanes(
        mixed,
        tuple_type,
        "nested",
        reader.ordinary_profile,
        reader.physical_stream_names,
      )
      mixed.root.count.should eq(2)
      strings = mixed.root.tuple_child(0).array_values(0)
      strings.count.should eq(3)
      strings.nullable_null?(0).should be_false
      short_payload = strings.nullable_child(0).not_nil!.leaf_bytes(0)
      short_payload.to_a.should eq("a".to_slice.to_a)
      short_payload.read_only?.should be_true
      strings.nullable_null?(1).should be_true
      strings.nullable_child(1).should be_nil
      long_payload = String.build(256) { |io| 256.times { io << 's' } }
      long_bytes = strings.nullable_child(2).not_nil!.leaf_bytes(0)
      long_bytes.to_a.should eq(long_payload.to_slice.to_a)
      long_bytes.read_only?.should be_true

      actual = IO::Memory.new
      mixed.write_row_binary(actual)
      actual.to_slice[6, 2].to_a.should eq(Bytes[0x80_u8, 0x02_u8].to_a)
      expected = IO::Memory.new
      expected.write(Bytes[3_u8, 0_u8, 1_u8, 0x61_u8, 1_u8, 0_u8, 0x80_u8, 0x02_u8])
      expected << long_payload
      expected.write_byte(0_u8)
      actual.to_slice.should eq(expected.to_slice)

      empty_child_mark = reader.read_columnar_mark(1)
      ccm_assert_borrowed_callback_lanes(
        empty_child_mark,
        tuple_type,
        "nested",
        reader.ordinary_profile,
        reader.physical_stream_names,
      )
      empty_arrays = empty_child_mark.root.tuple_child(0)
      empty_arrays.array_range(0).should eq(0...0)
      empty_arrays.array_range(1).should eq(0...0)
      empty_arrays.array_values(0).count.should eq(0)
      empty_row_binary = IO::Memory.new
      empty_child_mark.write_row_binary(empty_row_binary)
      empty_row_binary.to_slice.should eq(Bytes[0_u8, 0_u8])
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "rejects a late selected-frame checksum change after retaining an earlier mark" do
    root = File.tempname("crystal-click-columnar-late-checksum-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      uint32 = CrystalClick::BinaryDataType.primitive("UInt32")
      int32 = CrystalClick::BinaryDataType.primitive("Int32")
      nullable_int32 = CrystalClick::BinaryDataType.nullable(int32)
      tuple = CrystalClick::BinaryDataType.tuple(
        [uint32, nullable_int32] of CrystalClick::BinaryDataType,
        ["x", "y"] of String,
      )
      array_type = CrystalClick::BinaryDataType.array(tuple)
      ccm_write_part(part_path, "items", array_type, ccm_rows(array_type))

      physical = CrystalClick::CompactPartPhysicalContext.open(part_path)
      late_mark = physical.granule_count - 1
      late_window = physical.read_window("items", late_mark, 1)
      late_shard = late_window.granules.first.shards.find do |shard|
        shard.logical_end > shard.logical_start
      end || raise "late columnar mark has no nonempty lane"
      late_bounds = physical.frame_index.touched_frame_bounds(late_shard.logical_start, late_shard.logical_end)
      late_frame = physical.frame_index.frames[late_bounds[1] - 1]

      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "items", array_type, columnar: true)
      retained = reader.read_columnar_mark(1).root
      data_path = File.join(part_path, "data.bin")
      stable_mtime = File.info(data_path).modification_time
      File.open(data_path, "r+") do |file|
        file.seek(late_frame.compressed_offset)
        checksum = file.read_byte || raise "late frame has no checksum byte"
        file.seek(late_frame.compressed_offset)
        file.write_byte(checksum ^ 0x01_u8)
      end
      File.utime(stable_mtime, stable_mtime, data_path)

      error = expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
        reader.read_columnar_mark(late_mark)
      end
      error.message.not_nil!.should contain("checksum mismatch")
      retained.array_values(0).tuple_child(0).leaf_bytes(0).to_a.should eq(Bytes[4_u8, 3_u8, 2_u8, 1_u8].to_a)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "revalidates unrelated live headers while leaving unrelated checksums lazy" do
    root = File.tempname("crystal-click-columnar-unrelated-frame-")
    part_path = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      uint32 = CrystalClick::BinaryDataType.primitive("UInt32")
      int32 = CrystalClick::BinaryDataType.primitive("Int32")
      nullable_int32 = CrystalClick::BinaryDataType.nullable(int32)
      tuple = CrystalClick::BinaryDataType.tuple(
        [uint32, nullable_int32] of CrystalClick::BinaryDataType,
        ["x", "y"] of String,
      )
      array_type = CrystalClick::BinaryDataType.array(tuple)
      ccm_write_part(part_path, "items", array_type, ccm_rows(array_type))

      physical = CrystalClick::CompactPartPhysicalContext.open(part_path)
      selected_window = physical.read_window("items", 0, 1)
      selected_frames = [] of Int32
      selected_window.granules.first.shards.each do |shard|
        next if shard.logical_start == shard.logical_end

        first_frame, after_last_frame = physical.frame_index.touched_frame_bounds(shard.logical_start, shard.logical_end)
        (first_frame...after_last_frame).each do |frame_index|
          selected_frames << frame_index
        end
      end
      selected_frames = selected_frames.uniq
      unrelated_index = physical.frame_index.frames.each_index.find do |frame_index|
        !selected_frames.includes?(frame_index.to_i32)
      end || raise "fixture has no compressed frame outside mark 0's touched data"
      unrelated_frame = physical.frame_index.frames[unrelated_index]

      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "items", array_type, columnar: true)
      retained = reader.read_columnar_mark(0).root
      expected_x_bytes = Bytes[0x78_u8, 0x56_u8, 0x34_u8, 0x12_u8]
      retained.array_values(1).tuple_child(0).leaf_bytes(0).to_a.should eq(expected_x_bytes.to_a)
      data_path = File.join(part_path, "data.bin")
      stable_mtime = File.info(data_path).modification_time
      header_method_offset = unrelated_frame.compressed_offset + CrystalClick::CompressedBlock::CHECKSUM_SIZE
      checksum_offset = unrelated_frame.compressed_offset
      original_method = unrelated_frame.method
      original_checksum = nil.as(UInt8?)
      File.open(data_path, "r+") do |file|
        file.seek(checksum_offset)
        original_checksum = file.read_byte || raise "unrelated frame has no checksum byte"

        file.seek(header_method_offset)
        file.write_byte(0xff_u8)
      end
      File.utime(stable_mtime, stable_mtime, data_path)
      File.info(data_path).modification_time.should eq(stable_mtime)

      expect_raises(CrystalClick::UnsupportedFormatError, /unsupported ClickHouse compression method/) do
        reader.read_columnar_mark(0)
      end
      retained.array_values(1).tuple_child(0).leaf_bytes(0).to_a.should eq(expected_x_bytes.to_a)

      File.open(data_path, "r+") do |file|
        file.seek(header_method_offset)
        file.write_byte(original_method)
        file.seek(checksum_offset)
        file.write_byte(original_checksum.not_nil! ^ 0x01_u8)
      end
      File.utime(stable_mtime, stable_mtime, data_path)
      File.info(data_path).modification_time.should eq(stable_mtime)

      reread = reader.read_columnar_mark(0)
      reread.root.array_values(1).tuple_child(0).leaf_bytes(0).to_a.should eq(expected_x_bytes.to_a)
      retained.array_values(1).tuple_child(0).leaf_bytes(0).to_a.should eq(expected_x_bytes.to_a)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "rejects unsupported String profile and MRK3 marks" do
    root = File.tempname("crystal-click-columnar-reject-")
    part_path = File.join(root, "single_stream")
    mrk3_path = File.join(root, "mrk3")
    begin
      Dir.mkdir(root)
      string_type = CrystalClick::BinaryDataType.primitive("String")
      nullable_string = CrystalClick::BinaryDataType.nullable(string_type)
      array_type = CrystalClick::BinaryDataType.array(nullable_string)
      rows = [
        CrystalClick::BinaryValue.array(array_type, [
          CrystalClick::BinaryValue.nullable(nullable_string, CrystalClick::BinaryValue.string("single")),
        ] of CrystalClick::BinaryValue),
        CrystalClick::BinaryValue.array(array_type, [] of CrystalClick::BinaryValue),
      ] of CrystalClick::BinaryValue

      ccm_write_part(part_path, "items", array_type, rows)
      expect_raises(CrystalClick::UnsupportedFormatError) do
        CrystalClick::CompactBinaryBulkColumnReader.open(part_path, "items", array_type, columnar: true)
      end

      ccm_write_part(
        mrk3_path,
        "items",
        array_type,
        rows,
        CrystalClick::BinaryBulkProfile.with_size_stream,
        CrystalClick::CompactMarkFormat::Mrk3,
      )
      expect_raises(CrystalClick::UnsupportedFormatError) do
        CrystalClick::CompactBinaryBulkColumnReader.open(mrk3_path, "items", array_type, columnar: true)
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "rejects a malformed nullable flag in an exact detached normalized lane" do
    int32 = CrystalClick::BinaryDataType.primitive("Int32")
    nullable_int32 = CrystalClick::BinaryDataType.nullable(int32)
    array_type = CrystalClick::BinaryDataType.array(nullable_int32)
    value = CrystalClick::BinaryValue.array(array_type, [
      CrystalClick::BinaryValue.nullable(nullable_int32, ccm_int32(int32, 7_i32)),
      CrystalClick::BinaryValue.nullable(nullable_int32),
    ] of CrystalClick::BinaryValue)
    streams = CrystalClick::BinaryBulkCodec.encode(
      array_type,
      [[value]] of Array(CrystalClick::BinaryValue),
    )
    default_limits = CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS
    valid_plan = CrystalClick::CompactColumnarPlan.new(
      array_type,
      CrystalClick::BinaryBulkProfile.single_stream,
      default_limits,
    )
    successful_budget = CrystalClick::BinaryCodecBudget.new(default_limits)
    valid_plan.decode_mark_for_spec(streams, 1_u64, successful_budget)
    tight_limits = CrystalClick::BinaryCodecLimits.new(
      max_depth: default_limits.max_depth,
      max_nodes: successful_budget.node_count - 1_i64,
      max_elements: default_limits.max_elements,
      max_bytes: default_limits.max_bytes,
    )
    tight_plan = CrystalClick::CompactColumnarPlan.new(
      array_type,
      CrystalClick::BinaryBulkProfile.single_stream,
      tight_limits,
    )
    expect_raises(CrystalClick::CorruptPartError) do
      tight_plan.decode_mark_for_spec(
        streams,
        1_u64,
        CrystalClick::BinaryCodecBudget.new(tight_limits),
      )
    end

    null_role = streams.roles.find { |role| role.ends_with?(".nulls") } || raise "NULL lane is missing"
    bad_nulls = streams.stream(null_role).bytes
    bad_nulls[0] = 2_u8
    malformed = ccm_replace_lane(streams, null_role, bad_nulls)
    ccm_assert_exact_single_mark_grid(malformed)
    plan = CrystalClick::CompactColumnarPlan.new(
      array_type,
      CrystalClick::BinaryBulkProfile.single_stream,
      CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS,
    )

    expect_raises(CrystalClick::CorruptPartError) do
      plan.decode_mark_for_spec(
        malformed,
        1_u64,
        CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS),
      )
    end

    data_role = streams.roles.find { |role| role.ends_with?(".data") } || raise "numeric lane is missing"
    numeric_lane = streams.stream(data_role)
    numeric_lane.byte_size.should eq(2 * sizeof(Int32))
    truncated_numeric = numeric_lane.bytes[0, numeric_lane.byte_size - sizeof(Int32)]
    truncated = ccm_replace_single_mark_lane(streams, data_role, truncated_numeric)
    ccm_assert_exact_single_mark_grid(truncated)
    extent_error = expect_raises(CrystalClick::CorruptPartError, /numeric lane extent/) do
      plan.decode_mark_for_spec(
        truncated,
        1_u64,
        CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS),
      )
    end
    extent_error.message.not_nil!.should contain("numeric lane extent")
  end
end

{% if flag?(:nested_columnar_profile) %}
  describe "Compact disjoint padded columnar scan" do
    it "decodes owned complete LZ4 frames without changing retained marks" do
      root = File.tempname("crystal-click-columnar-padded-")
      part = File.join(root, "all_1_1_0")
      begin
        Dir.mkdir(root)
        t = CrystalClick::BinaryDataType
        element = t.primitive("UInt64")
        type = t.array(element)
        rows = Array.new(12) do |row|
          CrystalClick::BinaryValue.array(type, Array.new(8) do |i|
            CrystalClick::BinaryValue.uint64((row * 8 + i).to_u64)
          end)
        end
        ccm_write_part(part, "items", type, rows, frame_bytes: 16)
        [false, true].each do |immutable|
          reader = CrystalClick::CompactBinaryBulkColumnReader.open(part, "items", type, columnar: true)
          expected = IO::Memory.new
          reader.read_columnar_mark(0).write_row_binary(expected)
          retained = [] of CrystalClick::CompactColumnarMark
          CrystalClick::NestedColumnarProfile.start
          begin
            reader.each_columnar_mark(0, 2, immutable: immutable) { |mark| retained << mark }
            CrystalClick::NestedColumnarProfile.current?.not_nil!.disjoint_padded_calls.should be > 0
          ensure
            CrystalClick::NestedColumnarProfile.finish
          end
          actual = IO::Memory.new
          retained[0].write_row_binary(actual)
          actual.to_slice.should eq(expected.to_slice)
        end
      ensure
        FileUtils.rm_rf(root)
      end
    end
  end
{% end %}

describe "Disjoint padded compressed frame destination" do
  it "rejects invalid destinations and non-LZ4 frames before decoding" do
    payload = IO::Memory.new
    payload.write_byte(CrystalClick::CompressedBlock::METHOD_LZ4)
    payload.write_bytes(16_u32, IO::ByteFormat::LittleEndian)
    payload.write_bytes(6_u32, IO::ByteFormat::LittleEndian)
    payload.write_byte(0x60_u8)
    payload.write("abcdef".to_slice)
    frame = IO::Memory.new
    CrystalClick::CityHashV1.hash128(payload.to_slice).each do |word|
      frame.write_bytes(word, IO::ByteFormat::LittleEndian)
    end
    frame.write(payload.to_slice)
    data = Bytes.new(frame.size + 32)
    frame.to_slice.copy_to(data)
    target = Bytes.new(6 + CrystalClick::LZ4::PADDING_SIZE)
    decode = ->(destination : Bytes) do
      CrystalClick::CompressedBlock.decode_frame_into_disjoint_padded_destination(data, 0_i64, destination)
    end
    decode.call(target).output.should eq("abcdef".to_slice)
    expect_raises(CrystalClick::CorruptPartError, /destination size mismatch/) { decode.call(target[0, 12]) }
    expect_raises(CrystalClick::BoundsError, /writable/) { decode.call(".............".to_slice) }
    expect_raises(CrystalClick::BoundsError, /disjoint/) { decode.call(data[25, 13]) }
    expect_raises(CrystalClick::BoundsError, /disjoint/) { decode.call(data[0, 13]) }
    shared = Bytes.new(frame.size + 6)
    frame.to_slice.copy_to(shared[6, frame.size])
    expect_raises(CrystalClick::BoundsError, /disjoint/) do
      CrystalClick::CompressedBlock.decode_frame_into_disjoint_padded_destination(shared[6, frame.size], 0_i64, shared[0, 13])
    end
    data[CrystalClick::CompressedBlock::CHECKSUM_SIZE] = CrystalClick::CompressedBlock::METHOD_ZSTD
    expect_raises(CrystalClick::UnsupportedFormatError, /requires LZ4/) { decode.call(target) }
  end
end
