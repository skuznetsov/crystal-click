require "./spec_helper"
require "json"

private def cjrwb_batch(payload : Bytes) : Tuple(CrystalClick::CompactJsonColumnarBatch, Slice(UInt8))
  nullable_uint32 = CrystalClick::BinaryDataType.nullable(CrystalClick::BinaryDataType.primitive("UInt32"))
  nullable_string = CrystalClick::BinaryDataType.nullable(CrystalClick::BinaryDataType.primitive("String"))
  batch = CrystalClick::CompactJsonColumnarBatch.from_layout(
    ["a\"key", "flag", "metric", "missing", "owned_null", "rank"],
    [] of String,
    {"owned_null" => nullable_string, "rank" => nullable_uint32} of String => CrystalClick::BinaryDataType,
    2,
    16_u64,
  )
  batch.begin_mark!(0, "writer", "/writer", 0, 0_u64, 0_u64, 0_u64, 2_u64)
  batch.append_column_cell!(
    batch.column_for("a\"key").not_nil!,
    0,
    CrystalClick::CompactJsonColumnarCell.borrowed_string(payload),
  )
  batch.append_column_cell!(
    batch.column_for("flag").not_nil!,
    0,
    CrystalClick::CompactJsonColumnarCell.bool(false),
  )
  batch.append_value!("metric", 0, CrystalClick::BinaryValue.uint64(42_u64))
  batch.append_value!("owned_null", 0, CrystalClick::BinaryValue.null(nullable_string))
  lane = batch.begin_nullable_uint32_fill!("rank", nullable_uint32).not_nil!
  lane[0][0] = 7_u32
  lane[0][1] = 11_u32
  lane[1][0] = 0_u8
  lane[1][1] = 1_u8
  batch.complete_nullable_uint32_fill!("rank", 2)
  {batch, lane[1]}
end

private def cjrwb_reference_json(payload : Bytes, rank_null : Bool) : Bytes
  io = IO::Memory.new
  JSON.build(io) do |json|
    json.object do
      json.field("a\"key") { json.string { |escaped| escaped.write(payload) } }
      json.field("flag") { json.bool(false) }
      json.field("metric") { json.number(42_u64) }
      json.field("owned_null") { json.null }
      json.field("rank") do
        if rank_null
          json.null
        else
          json.number(7_u32)
        end
      end
    end
  end
  io.to_slice
end

private def cjrwb_reference_frame(id : UInt64, json : Bytes) : Bytes
  io = IO::Memory.new
  io.write_bytes(id, IO::ByteFormat::LittleEndian)
  remaining = json.size.to_u64
  while remaining >= 0x80_u64
    io.write_byte(((remaining & 0x7f_u64) | 0x80_u64).to_u8)
    remaining >>= 7
  end
  io.write_byte(remaining.to_u8)
  io.write(json)
  io.to_slice
end

describe CrystalClick::CompactJsonColumnarRowBinaryWriter do
  it "writes exact borrowed bytes and scalar fallbacks, omitting absence but retaining explicit null" do
    payload = Bytes.new(256) { |index| index.to_u8 }
    batch, mutable_nulls = cjrwb_batch(payload)
    writer = CrystalClick::CompactJsonColumnarRowBinaryWriter.new
    output = IO::Memory.new

    writer.write_row(output, 0x0102_0304_0506_0708_u64, batch, 0)
    expected_first = cjrwb_reference_frame(0x0102_0304_0506_0708_u64, cjrwb_reference_json(payload, false))
    output.to_slice.should eq(expected_first)
    String.new(cjrwb_reference_json(payload, false)).should contain("\\u007f")

    # The output owns its bytes; changing the source after the synchronous call
    # cannot alter the already encoded frame.
    payload[0] = 0xfe_u8
    output.to_slice.should eq(expected_first)

    # Row 1 has no sparse cells. Its active Nullable(UInt32) lane still emits
    # an explicit null rather than omitting the field.
    writer.write_row(output, 9_u64, batch, 1)
    row_one = IO::Memory.new
    JSON.build(row_one) { |json| json.object { json.field("rank") { json.null } } }
    expected_both = IO::Memory.new
    expected_both.write(expected_first)
    expected_both.write(cjrwb_reference_frame(9_u64, row_one.to_slice))
    output.to_slice.should eq(expected_both.to_slice)

    # A malformed lane raises after earlier fields have been encoded. No
    # partial RowBinary frame escapes, and the same writer can recover.
    mutable_nulls[0] = 2_u8
    failed_output = IO::Memory.new
    expect_raises(CrystalClick::CorruptPartError) do
      writer.write_row(failed_output, 10_u64, batch, 0)
    end
    failed_output.size.should eq(0)

    mutable_nulls[0] = 1_u8
    writer.write_row(failed_output, 10_u64, batch, 0)
    expected_after_recovery = cjrwb_reference_frame(10_u64, cjrwb_reference_json(payload, true))
    failed_output.to_slice.should eq(expected_after_recovery)
  end
end
