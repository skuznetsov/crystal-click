require "spec"
require "../../src/crystal-click/internal/mapping"

private record ByteHit, id : UInt8, payload : Bytes, optional : UInt8?
private record NumericHit, u16 : UInt16, u32 : UInt32, u64 : UInt64, u128 : UInt128,
  i8 : Int8, i16 : Int16, i32 : Int32, i64 : Int64, i128 : Int128,
  f32 : Float32, f64 : Float64, flag : Bool
private record NestedHit, text : String, maybe : String?, number : UInt64?,
  strings : Array(String), numbers : Array(UInt64),
  counts : Array(Tuple(String, UInt64)), pairs : Array(Tuple(String, String))

describe CrystalClick::RecordMapper do
  it "binds exact names and types independently of result order" do
    batch = CrystalClick::Batch.new([
      CrystalClick::Column.array_uint8("payload", [2_u64, 2_u64], Bytes[0, 255]),
      CrystalClick::Column.nullable_uint8("optional", Bytes[0, 1], Bytes[7, 99]),
      CrystalClick::Column.uint8("id", Bytes[42, 43]),
    ])
    mapper = CrystalClick::RecordMapper(ByteHit).new(batch.schema)
    first = mapper.read(batch, 0)
    first.id.should eq(42_u8)
    first.payload.should eq(Bytes[0, 255])
    first.optional.should eq(7_u8)
    mapper.read(batch, 1).optional.should be_nil
    mapper.read(batch, 1).payload.should eq(Bytes.empty)
    first.payload[0] = 9
    batch.row(0).get("payload", Bytes).should eq(Bytes[0, 255])
    batch.row(0).get("payload", Array(UInt8)).should eq([0_u8, 255_u8])
    batch.column("id", UInt8).to_a.should eq([42_u8, 43_u8])
    batch.column(1, UInt8?).to_a.should eq([7_u8, nil])
    rows = [] of Int32
    batch.each_row { |row| rows << row.index }
    rows.should eq([0, 1])
    expect_raises(IndexError) { batch.row(2) }
    expect_raises(IndexError) { batch.column(2, UInt8)[-1] }
    expect_raises(CrystalClick::MappingError) { batch.column("id", UInt64) }
  end

  it "rejects ambiguous names, missing or extra fields, and wrong types before reading rows" do
    empty = Bytes.empty
    duplicate = CrystalClick::Batch.new([
      CrystalClick::Column.uint8("id", empty),
      CrystalClick::Column.uint8("id", empty),
    ])
    expect_raises(IndexError) { duplicate.row(0) }
    expect_raises(KeyError) { duplicate["id"] }
    expect_raises(CrystalClick::MappingError) { CrystalClick::RecordMapper(ByteHit).new(duplicate.schema) }

    missing = CrystalClick::Batch.new([CrystalClick::Column.uint8("id", empty)])
    expect_raises(CrystalClick::MappingError) { CrystalClick::RecordMapper(ByteHit).new(missing.schema) }
    expect_raises(CrystalClick::MappingError) { missing.column("id", Time) }

    wrong = CrystalClick::Batch.new([
      CrystalClick::Column.uint8("id", empty),
      CrystalClick::Column.array_uint8("payload", [] of UInt64, empty),
      CrystalClick::Column.uint8("optional", empty),
    ])
    expect_raises(CrystalClick::MappingError) { CrystalClick::RecordMapper(ByteHit).new(wrong.schema) }

    extra = CrystalClick::Batch.new([
      CrystalClick::Column.uint8("id", empty),
      CrystalClick::Column.array_uint8("payload", [] of UInt64, empty),
      CrystalClick::Column.nullable_uint8("optional", empty, empty),
      CrystalClick::Column.uint8("extra", empty),
    ])
    expect_raises(CrystalClick::MappingError) { CrystalClick::RecordMapper(ByteHit).new(extra.schema) }
  end

  it "rejects schema changes after binding" do
    empty = Bytes.empty
    columns = [
      CrystalClick::Column.uint8("id", empty),
      CrystalClick::Column.array_uint8("payload", [] of UInt64, empty),
      CrystalClick::Column.nullable_uint8("optional", empty, empty),
    ]
    schema = CrystalClick::Batch.new(columns).schema
    mapper = CrystalClick::RecordMapper(ByteHit).new(schema)
    reordered = CrystalClick::Batch.new(columns.reverse)
    expect_raises(CrystalClick::MappingError) { mapper.read(reordered, 0) }
  end

  it "reads a later batch with the same ordered schema" do
    first = CrystalClick::Batch.new([
      CrystalClick::Column.uint8("id", Bytes[1]),
      CrystalClick::Column.array_uint8("payload", [1_u64], Bytes[9]),
      CrystalClick::Column.nullable_uint8("optional", Bytes[0], Bytes[2]),
    ])
    second = CrystalClick::Batch.new([
      CrystalClick::Column.uint8("id", Bytes[3]),
      CrystalClick::Column.array_uint8("payload", [0_u64], Bytes.empty),
      CrystalClick::Column.nullable_uint8("optional", Bytes[1], Bytes[88]),
    ])
    mapper = CrystalClick::RecordMapper(ByteHit).new(first.schema)
    mapper.read(second, 0).id.should eq(3_u8)
    mapper.read(second, 0).optional.should be_nil
  end
end

describe CrystalClick::Row do
  it "preserves duplicate aliases by ordinal and rejects ambiguous names" do
    batch = CrystalClick::Batch.new([
      CrystalClick::Column.uint8("x", Bytes[1]),
      CrystalClick::Column.uint8("x", Bytes[2]),
    ])
    row = batch.row(0)
    row[0].should eq(1_u8)
    row[1].should eq(2_u8)
    row.get(1, UInt8).should eq(2_u8)
    expect_raises(KeyError) { row["x"] }
    expect_raises(KeyError) { batch.column("x", UInt8) }
  end
end

describe "Exact typed mapping" do
  it "keeps integer limits, floating point payloads and booleans exact" do
    nan = 0x7fc0002a_u32.unsafe_as(Float32)
    columns = [
      CrystalClick::Column.uint16("u16", [UInt16::MAX]),
      CrystalClick::Column.uint32("u32", [UInt32::MAX]),
      CrystalClick::Column.uint64("u64", [UInt64::MAX]),
      CrystalClick::Column.uint128("u128", [UInt128::MAX]),
      CrystalClick::Column.int8("i8", [Int8::MIN]),
      CrystalClick::Column.int16("i16", [Int16::MIN]),
      CrystalClick::Column.int32("i32", [Int32::MIN]),
      CrystalClick::Column.int64("i64", [Int64::MIN]),
      CrystalClick::Column.int128("i128", [Int128::MIN]),
      CrystalClick::Column.float32("f32", [nan]),
      CrystalClick::Column.float64("f64", [-0.0_f64]),
      CrystalClick::Column.bool("flag", [true]),
    ]
    batch = CrystalClick::Batch.new(columns)
    hit = CrystalClick::RecordMapper(NumericHit).new(batch.schema).read(batch, 0)
    hit.u16.should eq(UInt16::MAX)
    hit.u32.should eq(UInt32::MAX)
    hit.u64.should eq(UInt64::MAX)
    hit.u128.should eq(UInt128::MAX)
    hit.i8.should eq(Int8::MIN)
    hit.i16.should eq(Int16::MIN)
    hit.i32.should eq(Int32::MIN)
    hit.i64.should eq(Int64::MIN)
    hit.i128.should eq(Int128::MIN)
    hit.f32.unsafe_as(UInt32).should eq(0x7fc0002a_u32)
    hit.f64.unsafe_as(UInt64).should eq(0x8000000000000000_u64)
    hit.flag.should be_true
    {% for name, type in {u16: UInt16, u32: UInt32, u64: UInt64, u128: UInt128, i8: Int8, i16: Int16, i32: Int32, i64: Int64, i128: Int128, f32: Float32, f64: Float64, flag: Bool} %}
      lane = batch.column({{name.stringify}}, {{type}})
      {% if type == Float32 %}
        lane[0].unsafe_as(UInt32).should eq(0x7fc0002a_u32)
      {% elsif type == Float64 %}
        lane[0].unsafe_as(UInt64).should eq(0x8000000000000000_u64)
      {% else %}
        lane[0].should eq(hit.{{name}})
      {% end %}
      expect_raises(IndexError) { lane[-1] }
      expect_raises(IndexError) { lane[1_u64] }
    {% end %}
    expect_raises(IndexError) { CrystalClick::Mapping.read(batch["u64"], -1, UInt64) }
    expect_raises(IndexError) { CrystalClick::Mapping.read(batch["u64"], 1, UInt64) }
    expect_raises(CrystalClick::MappingError) { batch.column("u64", Int64) }
    batch.row(0).get("u128", UInt128).should eq(hit.u128)
    expect_raises(CrystalClick::MappingError) { batch.row(0).get("u64", Float64) }
    expect_raises(CrystalClick::MappingError) { batch.column("u64", UInt64?) }
  end

  it "retains arbitrary string bytes, nulls, duplicate map keys and independent values" do
    bytes = String.new(Bytes[0, 255, 97])
    columns = [
      CrystalClick::Column.string("text", [bytes, "other"]),
      CrystalClick::Column.nullable_string("maybe", [nil, bytes] of String?),
      CrystalClick::Column.nullable_uint64("number", [UInt64::MAX, nil] of UInt64?),
      CrystalClick::Column.array_string("strings", [[bytes, ""], [] of String]),
      CrystalClick::Column.array_uint64("numbers", [[UInt64::MAX, 0_u64], [] of UInt64]),
      CrystalClick::Column.map_string_uint64("counts", [[{"x", 1_u64}, {"x", UInt64::MAX}], [] of Tuple(String, UInt64)]),
      CrystalClick::Column.map_string_string("pairs", [[{bytes, "a"}, {bytes, "b"}], [] of Tuple(String, String)]),
    ]
    batch = CrystalClick::Batch.new(columns)
    mapper = CrystalClick::RecordMapper(NestedHit).new(batch.schema)
    first = mapper.read(batch, 0)
    first.text.to_slice.should eq(Bytes[0, 255, 97])
    first.maybe.should be_nil
    first.number.should eq(UInt64::MAX)
    first.counts.should eq([{"x", 1_u64}, {"x", UInt64::MAX}])
    first.pairs.should eq([{bytes, "a"}, {bytes, "b"}])
    first.counts.clear
    first.strings.clear
    batch.column("counts", Array(Tuple(String, UInt64)))[0].size.should eq(2)
    batch.row(0).get("strings", Array(String)).size.should eq(2)
    second = mapper.read(batch, 1)
    second.maybe.should eq(bytes)
    second.number.should be_nil
    second.counts.should be_empty
    retained = batch.row(0)
    replacement = CrystalClick::Batch.new(columns.reverse)
    expect_raises(CrystalClick::MappingError) { mapper.read(replacement, 0) }
    retained.get("text", String).to_slice.should eq(Bytes[0, 255, 97])
  end
end
