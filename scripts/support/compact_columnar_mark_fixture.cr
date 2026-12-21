require "../../src/crystal_click"
require "./compact_physical_context_w259_fixture"

module CompactColumnarMarkFixture
  extend self

  def ccm_int32(type : CrystalClick::BinaryDataType, value : Int32) : CrystalClick::BinaryValue
    bytes = Bytes.new(4)
    IO::ByteFormat::LittleEndian.encode(value, bytes)
    CrystalClick::BinaryValue.fixed(type, bytes)
  end

  def ccm_tuple(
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

  def ccm_rows(array_type : CrystalClick::BinaryDataType) : Array(CrystalClick::BinaryValue)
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

  def ccm_callback_shards(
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

  def ccm_mrk_bytes(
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

  def ccm_columns_text(names : Array(String), types : Array(CrystalClick::BinaryDataType)) : String
    String.build do |io|
      io << "columns format version: 1\n" << names.size << " columns:\n"
      names.each_with_index { |name, index| io << '`' << name << "` " << types[index].name << '\n' }
    end
  end

  def ccm_substreams_text(names : Array(String), callbacks : Array(Array(String))) : String
    String.build do |io|
      io << "columns substreams version: 1\n" << names.size << " columns:\n"
      names.each_with_index do |name, index|
        streams = callbacks[index]
        io << streams.size << " substreams for column `" << name << "`:\n"
        streams.each { |stream| io << '\t' << stream << '\n' }
      end
    end
  end

  def ccm_serialization_child_record(type : CrystalClick::BinaryDataType, rows : Int32) : String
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

  def ccm_serialization_text(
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

  def ccm_write_part(
    part_path : String,
    column_name : String,
    type : CrystalClick::BinaryDataType,
    rows : Array(CrystalClick::BinaryValue),
    profile : CrystalClick::BinaryBulkProfile = CrystalClick::BinaryBulkProfile.single_stream,
    mark_format : CrystalClick::CompactMarkFormat = CrystalClick::CompactMarkFormat::Mrk4,
    corrupt_callback_byte : Tuple(String, Int32, UInt8)? = nil,
    rows_per_mark : Int32 = 2,
    frame_bytes : Int32 = 16,
  ) : String
    granules = rows.each_slice(rows_per_mark).map(&.to_a).to_a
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
      frame_bytes: frame_bytes,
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
end
