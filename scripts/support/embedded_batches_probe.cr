require "../../src/crystal-click/storage"

root = ARGV[0]? || raise "expected temporary root"
strings = CrystalClick::EmbeddedMergeTreeTable.create(File.join(root, "strings"), "pk", "value")
sink = CrystalClick::EmbeddedSink.new(strings, rows_per_mark: 2)
batch = CrystalClick::Batch.new([
  CrystalClick::Column.uint64("pk", [0_u64, 7_u64, UInt64::MAX]),
  CrystalClick::Column.string("value", ["", "a\0b", "é"]),
])
receipt = sink.accept(batch)
raise(receipt.error || Exception.new("string publication failed")) unless receipt.status.published?

json = CrystalClick::EmbeddedMergeTreeTable.create_json(
  File.join(root, "json"), "pk", "record",
  [{"f32", "Float32"}, {"f64", "Float64"}, {"i16", "Int16"}, {"i32", "Int32"}, {"i8", "Int8"},
   {"kind", "String"}, {"signed", "Int64"}, {"size", "UInt64"}, {"u16", "UInt16"}, {"u32", "UInt32"}, {"u8", "UInt8"}]
)
batch = CrystalClick::Batch.new([
  CrystalClick::Column.uint64("pk", [1_u64, 2_u64]),
  CrystalClick::Column.float32("record.f32", [1.25_f32, 0_f32]),
  CrystalClick::Column.float64("record.f64", [-2.5_f64, 0_f64]),
  CrystalClick::Column.int16("record.i16", [Int16::MIN, 0_i16]),
  CrystalClick::Column.int32("record.i32", [Int32::MIN, 0_i32]),
  CrystalClick::Column.int8("record.i8", [Int8::MIN, 0_i8]),
  CrystalClick::Column.string("record.kind", ["x\0y", ""]),
  CrystalClick::Column.int64("record.signed", [Int64::MIN, 9_i64]),
  CrystalClick::Column.uint64("record.size", [UInt64::MAX, 0_u64]),
  CrystalClick::Column.uint16("record.u16", [UInt16::MAX, 0_u16]),
  CrystalClick::Column.uint32("record.u32", [UInt32::MAX, 0_u32]),
  CrystalClick::Column.uint8("record.u8", Bytes[UInt8::MAX, 0]),
])
receipt = CrystalClick::EmbeddedSink.new(json, rows_per_mark: 2).accept(batch)
raise(receipt.error || Exception.new("JSON publication failed")) unless receipt.status.published?

seen = 0
CrystalClick::EmbeddedSource.new(json, batch_rows: 1).each do |actual, position|
  raise "wrong JSON schema or offset" unless actual.schema == batch.schema && position.source_row_offset == seen
  batch.schema.size.times do |i|
    raise "JSON path readback differs" unless actual[i][0] == batch[i][seen]
  end
  seen += 1
end
raise "short JSON readback" unless seen == batch.row_count
