require "spec"
require "../../src/crystal-click/client"

private record InsertRow, u8 : UInt8, u16 : UInt16, u32 : UInt32, u64 : UInt64, u128 : UInt128,
  i8 : Int8, i16 : Int16, i32 : Int32, i64 : Int64, i128 : Int128,
  f32 : Float32, f64 : Float64, flag : Bool, text : String,
  opt8 : UInt8?, opt64 : UInt64?, opt_text : String?, bytes : Bytes,
  byte_array : Array(UInt8), strings : Array(String), numbers : Array(UInt64),
  counts : Array(Tuple(String, UInt64)), pairs : Array(Tuple(String, String))

private record InvalidInsertRow, value : Time
private alias SdkInsertRowId = UInt64
private record AliasedInsertRow, id : SdkInsertRowId, optional : UInt8?

private struct UnreadableInsertRow
  def initialize(@value : UInt64)
  end
end

private class InsertRowsSpy < CrystalClick::Client
  getter calls = 0
  getter seen : Tuple(String, CrystalClick::Batch, CrystalClick::InsertAck)?

  def insert(table : String, batch : CrystalClick::Batch, *, ack : CrystalClick::InsertAck) : CrystalClick::InsertReceipt
    @calls += 1
    @seen = {table, batch, ack}
    raise "failure after dispatch" if table == "fail"
    CrystalClick::InsertReceipt.new(:confirmed, ack, batch.row_count.to_i64, 1)
  end
end

describe CrystalClick::Batch do
  it "converts every exact mapped field and preserves owned values" do
    bytes = Bytes[0, 255]
    byte_array = [1_u8, 2_u8]
    strings = ["one", "two"]
    counts = [{"dup", 1_u64}, {"dup", UInt64::MAX}]
    pairs = [{"dup", "a"}, {"dup", "b"}]
    raw = String.new(Bytes[0, 255, 97])
    row = InsertRow.new(1_u8, UInt16::MAX, UInt32::MAX, UInt64::MAX, UInt128::MAX,
      Int8::MIN, Int16::MIN, Int32::MIN, Int64::MIN, Int128::MIN,
      1.5_f32, -0.0_f64, true, raw, nil, 5_u64, nil, bytes, byte_array, strings,
      [9_u64], counts, pairs)
    batch = CrystalClick::Batch.from_rows([row])
    batch.row_count.should eq(1)
    batch.column_count.should eq(23)
    batch.schema[0].name.should eq("u8")
    batch.schema[17].type_name.should eq("Array(UInt8)")
    batch.schema[18].type_name.should eq("Array(UInt8)")
    batch.schema[21].type_name.should eq("Map(String, UInt64)")
    batch.schema[22].type_name.should eq("Map(String, String)")
    copy = CrystalClick::RecordMapper(InsertRow).new(batch.schema).read(batch, 0)
    copy.u8.should eq(row.u8)
    copy.u16.should eq(row.u16)
    copy.u32.should eq(row.u32)
    copy.u64.should eq(row.u64)
    copy.u128.should eq(row.u128)
    copy.i8.should eq(row.i8)
    copy.i16.should eq(row.i16)
    copy.i32.should eq(row.i32)
    copy.i64.should eq(row.i64)
    copy.i128.should eq(row.i128)
    copy.f32.should eq(row.f32)
    copy.f64.unsafe_as(UInt64).should eq(0x8000000000000000_u64)
    copy.flag.should be_true
    copy.text.to_slice.should eq(Bytes[0, 255, 97])
    copy.opt8.should be_nil
    copy.opt64.should eq(5_u64)
    copy.opt_text.should be_nil
    copy.counts.should eq([{"dup", 1_u64}, {"dup", UInt64::MAX}])
    copy.pairs.should eq([{"dup", "a"}, {"dup", "b"}])
    bytes[0] = 42
    byte_array.clear
    strings.clear
    counts.clear
    pairs.clear
    batch.row(0).get("bytes", Bytes).should eq(Bytes[0, 255])
    batch.row(0).get("byte_array", Array(UInt8)).should eq([1_u8, 2_u8])
    batch.row(0).get("strings", Array(String)).should eq(["one", "two"])
    batch.row(0).get("counts", Array(Tuple(String, UInt64))).size.should eq(2)
    batch.row(0).get("pairs", Array(Tuple(String, String))).size.should eq(2)
  end

  it "supports named tuples with nullable fields and preserves row order" do
    rows = [
      {id: 1_u8, opt: nil.as(UInt64?), text: "a".as(String?)},
      {id: 2_u8, opt: 3_u64.as(UInt64?), text: nil.as(String?)},
    ]
    batch = CrystalClick::Batch.from_rows(rows)
    batch.schema[0].name.should eq("id")
    batch.schema[1].type_name.should eq("Nullable(UInt64)")
    batch.column("id", UInt8).to_a.should eq([1_u8, 2_u8])
    batch.column("opt", UInt64?).to_a.should eq([nil, 3_u64])
    batch.column("text", String?).to_a.should eq(["a", nil])
  end

  it "preserves aliased types and both nullable values across rows" do
    rows = [AliasedInsertRow.new(UInt64::MAX, nil), AliasedInsertRow.new(0_u64, 255_u8)]
    batch = CrystalClick::Batch.from_rows(rows)
    batch.schema[0].type_name.should eq("UInt64")
    batch.schema[1].type_name.should eq("Nullable(UInt8)")
    batch.column("id", SdkInsertRowId).to_a.should eq([UInt64::MAX, 0_u64])
    batch.column("optional", UInt8?).to_a.should eq([nil, 255_u8])
  end

  it "checks the client row limit before building columns" do
    limits = CrystalClick::Native::Limits.new(max_rows: 1)
    CrystalClick::Client.open(limits: limits) do |db|
      result = db.insert_rows("events", [InvalidInsertRow.new(Time.utc)] * 2, ack: :sync)
      result.not_sent?.should be_true
      result.attempt?.should be_nil
      result.rows.should eq(2)
      result.error.should be_a(CrystalClick::Native::LimitError)
    end
  end

  it "rejects unsupported fields and empty input before dispatch" do
    expect_raises(CrystalClick::MappingError) do
      CrystalClick::Batch.from_rows([InvalidInsertRow.new(Time.utc)])
    end
    expect_raises(CrystalClick::MappingError) do
      CrystalClick::Batch.from_rows([] of InsertRow)
    end
    expect_raises(CrystalClick::MappingError, /no accessor/) do
      CrystalClick::Batch.from_rows([UnreadableInsertRow.new(1_u64)])
    end
    expect_raises(CrystalClick::MappingError) do
      CrystalClick::Batch.from_rows(["not a record"])
    end
  end
end

describe CrystalClick::Client do
  it "delegates converted rows and preserves errors raised after dispatch" do
    client = InsertRowsSpy.new
    begin
      receipt = client.insert_rows("events", [AliasedInsertRow.new(4_u64, nil)], ack: CrystalClick::InsertAck::Sync)
      receipt.status.should eq(CrystalClick::InsertStatus::Confirmed)
      table, batch, ack = client.seen.not_nil!
      table.should eq("events")
      ack.should eq(CrystalClick::InsertAck::Sync)
      batch.column("id", UInt64)[0].should eq(4_u64)
      expect_raises(Exception, "failure after dispatch") do
        client.insert_rows("fail", [AliasedInsertRow.new(5_u64, 1_u8)], ack: CrystalClick::InsertAck::Sync)
      end
      client.calls.should eq(2)
    ensure
      client.close
    end
  end

  it "reports local row mapping failures as not sent" do
    CrystalClick::Client.open(host: "127.0.0.1", port: 1) do |client|
      receipt = client.insert_rows("events", [InvalidInsertRow.new(Time.utc)], ack: CrystalClick::InsertAck::Sync)
      receipt.status.should eq(CrystalClick::InsertStatus::NotSent)
      receipt.ack.should eq(CrystalClick::InsertAck::Sync)
      receipt.rows.should eq(1_i64)
      receipt.error.should be_a(CrystalClick::MappingError)
      receipt.attempt?.should be_nil

      empty = client.insert_rows("events", [] of AliasedInsertRow, ack: CrystalClick::InsertAck::Sync)
      empty.status.should eq(CrystalClick::InsertStatus::NotSent)
      empty.rows.should eq(0_i64)
      empty.error.should be_a(CrystalClick::MappingError)
    end
  end
end
