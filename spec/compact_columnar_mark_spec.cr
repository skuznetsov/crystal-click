require "./spec_helper"
require "file_utils"
require "../scripts/support/compact_physical_context_w259_fixture"

class CrystalClick::BinaryBulkStream
  def ccm_authenticated_window_owner_for_spec : CrystalClick::CompactPartPhysicalWindow?
    @authenticated_window_owner
  end
end

class CrystalClick::CompactPartPhysicalWindow
  def ccm_authenticated_shard_bytes_for_spec(mark : Int, slot_index : Int) : Bytes
    shard_bytes_for_authenticated_reader(mark, slot_index)
  end
end

class CrystalClick::CompactColumnarMark
  def ccm_streams_for_spec : CrystalClick::BinaryBulkStreams
    @streams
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

private def ccm_int32(type : CrystalClick::BinaryDataType, value : Int32) : CrystalClick::BinaryValue
  bytes = Bytes.new(4)
  IO::ByteFormat::LittleEndian.encode(value, bytes)
  CrystalClick::BinaryValue.fixed(type, bytes)
end

private def ccm_tuple(
  array_type : CrystalClick::BinaryDataType,
  x : UInt32,
  y : Int32?,
) : CrystalClick::BinaryValue
  tuple_type = array_type.child_at(0)
  nullable_type = tuple_type.child_at(1)
  x_type = tuple_type.child_at(0)
  x_bytes = Bytes.new(4)
  IO::ByteFormat::LittleEndian.encode(x, x_bytes)
  y_value = if y.nil?
              CrystalClick::BinaryValue.nullable(nullable_type)
            else
              CrystalClick::BinaryValue.nullable(nullable_type, ccm_int32(nullable_type.child_at(0), y.not_nil!))
            end
  CrystalClick::BinaryValue.tuple(
    tuple_type,
    [
      CrystalClick::BinaryValue.fixed(x_type, x_bytes),
      y_value,
    ] of CrystalClick::BinaryValue,
  )
end

private def ccm_rows(array_type : CrystalClick::BinaryDataType) : Array(CrystalClick::BinaryValue)
  [
    CrystalClick::BinaryValue.array(array_type, [] of CrystalClick::BinaryValue),
    CrystalClick::BinaryValue.array(array_type, [
      ccm_tuple(array_type, 0x1234_5678_u32, 7_i32),
      ccm_tuple(array_type, 0x90ab_cdef_u32, nil),
    ] of CrystalClick::BinaryValue),
    CrystalClick::BinaryValue.array(array_type, [
      ccm_tuple(array_type, 0x0102_0304_u32, -2_i32),
    ] of CrystalClick::BinaryValue),
    CrystalClick::BinaryValue.array(array_type, [] of CrystalClick::BinaryValue),
    CrystalClick::BinaryValue.array(array_type, [
      ccm_tuple(array_type, 99_u32, nil),
      ccm_tuple(array_type, 100_u32, 11_i32),
    ] of CrystalClick::BinaryValue),
    CrystalClick::BinaryValue.array(array_type, [
      ccm_tuple(array_type, 0xaabb_ccdd_u32, Int32::MIN),
    ] of CrystalClick::BinaryValue),
    CrystalClick::BinaryValue.array(array_type, [] of CrystalClick::BinaryValue),
    CrystalClick::BinaryValue.array(array_type, [
      ccm_tuple(array_type, UInt32::MAX, -123_456_789_i32),
    ] of CrystalClick::BinaryValue),
  ] of CrystalClick::BinaryValue
end

private def ccm_callback_shards(
  name : String,
  type : CrystalClick::BinaryDataType,
  granules : Array(Array(CrystalClick::BinaryValue)),
  profile : CrystalClick::BinaryBulkProfile,
) : Tuple(Array(String), Array(Array(Bytes)))
  streams = CrystalClick::BinaryBulkCodec.encode(type, granules, profile: profile)
  physical = CrystalClick::BinaryBulkPhysicalPlan.new(type, name, profile)
  callback_names = CrystalClick::CompactBinaryBulkNormalizer.new(type, name, profile)
    .expected_physical_callback_roster
  name_to_role = Hash(String, String).new
  physical.stream_names.each do |role, physical_name|
    name_to_role[physical_name] = role
  end
  mark_shards = Array(Array(Bytes)).new(granules.size)
  granules.size.times do |mark|
    mark_shards << callback_names.map do |callback_name|
      role = name_to_role[callback_name]? || raise "callback has no BinaryBulk role: #{callback_name}"
      lane = streams.stream(role)
      start = lane.offset_at(mark)
      finish = lane.offset_at(mark + 1)
      lane.borrowed_slice(start, finish - start)
    end
  end
  {callback_names, mark_shards}
end

private def ccm_mrk_bytes(
  mode : CrystalClick::CompactMarkFormat,
  slot_count : Int,
  row_counts : Array(UInt64),
  positions : Array(Tuple(UInt64, UInt64)),
) : Bytes
  raise "MRK fixture has an incomplete position grid" unless positions.size == row_counts.size * slot_count + 1
  record_size = slot_count * 16 + 8
  marks = Bytes.new((row_counts.size + 1) * record_size, 0_u8)
  row_counts.each_with_index do |rows, mark|
    slot_count.times do |slot|
      CompactPhysicalContextW259Fixture.write_u64(marks, mark * record_size + slot * 16, positions[mark * slot_count + slot][0])
      CompactPhysicalContextW259Fixture.write_u64(marks, mark * record_size + slot * 16 + 8, positions[mark * slot_count + slot][1])
    end
    CompactPhysicalContextW259Fixture.write_u64(marks, mark * record_size + slot_count * 16, rows)
  end
  terminal = positions.last
  eof = row_counts.size * record_size
  slot_count.times do |slot|
    CompactPhysicalContextW259Fixture.write_u64(marks, eof + slot * 16, terminal[0])
    CompactPhysicalContextW259Fixture.write_u64(marks, eof + slot * 16 + 8, terminal[1])
  end
  CompactPhysicalContextW259Fixture.write_u64(marks, eof + slot_count * 16, 0_u64)
  marks
end

private def ccm_columns_text(names : Array(String), types : Array(CrystalClick::BinaryDataType)) : String
  String.build do |io|
    io << "columns format version: 1\n" << names.size << " columns:\n"
    names.each_with_index { |name, index| io << '`' << name << "` " << types[index].name << '\n' }
  end
end

private def ccm_substreams_text(names : Array(String), callbacks : Array(Array(String))) : String
  String.build do |io|
    io << "columns substreams version: 1\n" << names.size << " columns:\n"
    names.each_with_index do |name, index|
      streams = callbacks[index]
      io << streams.size << " substreams for column `" << name << "`:\n"
      streams.each { |stream| io << '\t' << stream << '\n' }
    end
  end
end

private def ccm_serialization_child_record(type : CrystalClick::BinaryDataType, rows : Int32) : String
  record = String.build do |io|
    io << "{\"kind\":\"Default\",\"num_defaults\":0,\"num_rows\":" << rows
    if type.tag == CrystalClick::BinaryDataType::TAG_NAMED_TUPLE ||
       type.tag == CrystalClick::BinaryDataType::TAG_UNNAMED_TUPLE
      io << ",\"subcolumns\":["
      type.child_count.times do |index|
        io << ',' if index > 0
        io << ccm_serialization_child_record(type.child_at(index), rows)
      end
      io << ']'
    end
    io << '}'
  end
  record
end

private def ccm_serialization_text(
  names : Array(String),
  types : Array(CrystalClick::BinaryDataType),
  row_count : Int32,
  profile : CrystalClick::BinaryBulkProfile,
) : String
  String.build do |io|
    io << "{\"version\":1,\"columns\":["
    names.each_with_index do |name, index|
      io << ',' if index > 0
      type = types[index]
      io << "{\"kind\":\"Default\",\"name\":\"" << name
      io << "\",\"num_defaults\":0,\"num_rows\":" << row_count
      if type.tag == CrystalClick::BinaryDataType::TAG_NAMED_TUPLE ||
         type.tag == CrystalClick::BinaryDataType::TAG_UNNAMED_TUPLE
        io << ",\"subcolumns\":["
        type.child_count.times do |child_index|
          io << ',' if child_index > 0
          io << ccm_serialization_child_record(type.child_at(child_index), row_count)
        end
        io << ']'
      end
      io << '}'
    end
    io << "],\"types_serialization_versions\":{\"string\":"
    io << (profile.with_size_stream? ? 1 : 0) << ",\"map\":0}"
    io << ",\"propagate_types_serialization_versions_to_nested_types\":true}"
  end
end

private def ccm_write_part(
  part_path : String,
  column_name : String,
  type : CrystalClick::BinaryDataType,
  rows : Array(CrystalClick::BinaryValue),
  profile : CrystalClick::BinaryBulkProfile = CrystalClick::BinaryBulkProfile.single_stream,
  mark_format : CrystalClick::CompactMarkFormat = CrystalClick::CompactMarkFormat::Mrk4,
  corrupt_callback_byte : Tuple(String, Int32, UInt8)? = nil,
) : String
  granules = rows.each_slice(2).map(&.to_a).to_a
  names = ["pk", column_name] of String
  key_type = CrystalClick::BinaryDataType.primitive("UInt64")
  types = [key_type, type] of CrystalClick::BinaryDataType
  profiles = [CrystalClick::BinaryBulkProfile.single_stream, profile] of CrystalClick::BinaryBulkProfile
  key_granules = Array(Array(CrystalClick::BinaryValue)).new(granules.size)
  key_value = 100_u64
  granules.each do |mark_rows|
    key_granules << mark_rows.map do |_row|
      bytes = Bytes.new(sizeof(UInt64))
      IO::ByteFormat::LittleEndian.encode(key_value, bytes)
      key_value += 1_u64
      CrystalClick::BinaryValue.fixed(key_type, bytes)
    end
  end
  all_granules = [key_granules, granules] of Array(Array(CrystalClick::BinaryValue))
  callbacks = Array(Array(String)).new(2)
  shards = Array(Array(Array(Bytes))).new(2)
  2.times do |column_index|
    callback_names, column_shards = ccm_callback_shards(names[column_index], types[column_index], all_granules[column_index], profiles[column_index])
    callbacks << callback_names
    shards << column_shards
  end

  if corruption = corrupt_callback_byte
    callback_name, byte_offset, replacement = corruption
    column_index = callbacks.index { |names| names.includes?(callback_name) } ||
                   raise "corruption callback is absent from the fixture roster: #{callback_name}"
    callback_index = callbacks[column_index].index(callback_name) ||
                     raise "corruption callback is absent from its fixture column: #{callback_name}"
    lane = shards[column_index][0][callback_index]
    unless byte_offset >= 0 && byte_offset < lane.size
      raise "corruption offset is outside the fixture callback: #{callback_name}"
    end
    lane[byte_offset] = replacement
  end

  row_counts = granules.map { |mark_rows| mark_rows.size.to_u64 }
  slot_count = if mark_format.mrk4?
                 callbacks.sum(&.size)
               else
                 names.size
               end
  raw = IO::Memory.new
  queries = [] of UInt64
  mark_offsets = [0_u64]
  logical_offset = 0_u64
  row_counts.size.times do |mark|
    if mark_format.mrk4?
      2.times do |column_index|
        shards[column_index][mark].each do |shard|
          queries << logical_offset
          raw.write(shard)
          logical_offset += shard.size.to_u64
        end
      end
    else
      2.times do |column_index|
        queries << logical_offset
        shards[column_index][mark].each do |shard|
          raw.write(shard)
          logical_offset += shard.size.to_u64
        end
      end
    end
    mark_offsets << logical_offset
  end
  queries << logical_offset
  positioned = CrystalClick::CompressedMarkWriter.encode_with_positions(
    raw.to_slice,
    mark_offsets,
    row_counts,
    queries,
    frame_bytes: 16,
  )

  Dir.mkdir_p(part_path)
  File.write(File.join(part_path, "columns.txt"), ccm_columns_text(names, types))
  File.write(File.join(part_path, "count.txt"), "#{rows.size}\n")
  File.write(File.join(part_path, "default_compression_codec.txt"), "CODEC(LZ4)")
  File.write(
    File.join(part_path, "serialization.json"),
    ccm_serialization_text(names, types, rows.size, profile),
  )
  marks_name = mark_format.mrk4? ? "data.mrk4" : "data.mrk3"
  File.write(File.join(part_path, marks_name), ccm_mrk_bytes(mark_format, slot_count, row_counts, positioned.positions))
  if mark_format.mrk4?
    File.write(File.join(part_path, "columns_substreams.txt"), ccm_substreams_text(names, callbacks))
  end
  File.write(File.join(part_path, "data.bin"), positioned.files.data)
  CompactPhysicalContextW259Fixture.refresh_checksums(part_path)
  part_path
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
  streams = mark.ccm_streams_for_spec
  first_role = streams.roles.first? || raise "columnar mark has no normalized lanes"
  first_stream = streams.stream(first_role)
  first_stream.ccm_authenticated_window_owner_for_spec.should_not be_nil
  owner = first_stream.ccm_authenticated_window_owner_for_spec.not_nil!

  streams.roles.each do |role|
    stream = streams.stream(role)
    stream.offset_count.should eq(2)
    stream.offset_at(0).should eq(0_u64)
    stream.offset_at(1).should eq(stream.byte_size.to_u64)
    stream.ccm_authenticated_window_owner_for_spec.not_nil!.same?(owner).should be_true

    physical_name = physical.stream_names[role]?
    physical_name.should_not be_nil
    slot_index = physical_names.index(physical_name.not_nil!)
    slot_index.should_not be_nil
    expected = owner.ccm_authenticated_shard_bytes_for_spec(owner.first_mark, slot_index.not_nil!)
    borrowed = stream.borrowed_slice(0_u64, stream.byte_size.to_u64)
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

  it "enumerates a mark window with the same output and budget charges as individual reads" do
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
      scanned_budget.charge_snapshot.should eq(direct_budget.charge_snapshot)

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
