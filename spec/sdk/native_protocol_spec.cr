require "spec"
require "../../src/crystal-click/formats"
require "../../src/crystal-click/internal/native/protocol"

private class WireIO < IO
  getter output = IO::Memory.new

  def initialize(bytes : Bytes)
    @input = IO::Memory.new(bytes)
  end

  def read(slice : Bytes) : Int32
    @input.read(slice[0, Math.min(1, slice.size)])
  end

  def write(slice : Bytes) : Nil
    @output.write(slice)
  end
end

private module WireFixture
  # ClickHouse 54429 layout, independently transcribed from TCPHandler,
  # BlockInfo, ProgressValues and ProfileInfo in the pinned C++ archive.
  HELLO       = "0002434801029da90303555443047365727603"
  PARAM_HELLO = "000243480102bba90303555443047365727603"
  DATA        = "0100010002ffffffff00010101780555496e743807"
  EMPTY       = "0100010002ffffffff000000"
  PROGRESS    = "030203040506"
  PROFILE     = "06010203010401"
  TOTALS      = "0700010002ffffffff00010101780555496e743808"
  EXTREMES    = "0800010002ffffffff00010101780555496e743809"
  END_PACKET  = "05"

  def self.bytes(*parts : String) : Bytes
    parts.join.hexbytes
  end
end

describe CrystalClick::Native::Protocol do
  it "replays interleaved 54429 packets without treating an empty block as EOS" do
    io = WireIO.new(WireFixture.bytes(WireFixture::HELLO, WireFixture::EMPTY, WireFixture::PROGRESS,
      WireFixture::DATA, WireFixture::PROFILE, WireFixture::TOTALS, WireFixture::EXTREMES, WireFixture::END_PACKET))
    wire = CrystalClick::Native::Protocol.new(io)
    info = wire.handshake("db", "user", "pass")
    info.name.should eq("CH")
    info.revision.should eq(54429_u64)
    info.display_name.should eq("serv")
    wire.read_packet.as(CrystalClick::Native::Data).batch.should be_nil
    progress = wire.read_packet.as(CrystalClick::Native::Progress)
    {progress.rows, progress.bytes, progress.total_rows, progress.written_rows, progress.written_bytes}.should eq({2_u64, 3_u64, 4_u64, 5_u64, 6_u64})
    wire.read_packet.as(CrystalClick::Native::Data).batch.not_nil![0][0].should eq(7_u8)
    wire.read_packet.as(CrystalClick::Native::ProfileInfo).rows.should eq(1_u64)
    wire.read_packet.as(CrystalClick::Native::Totals).batch.not_nil![0][0].should eq(8_u8)
    wire.read_packet.as(CrystalClick::Native::Extremes).batch.not_nil![0][0].should eq(9_u8)
    wire.read_packet.should be_a(CrystalClick::Native::EndOfStream)
  end

  it "raises a bounded server error including nested errors without exposing the password" do
    # Exception code 42, name E, message 'pass', stack empty, nested code 43.
    io = WireIO.new(WireFixture.bytes(WireFixture::HELLO, "022a0000000145047061737300012b000000014501780000"))
    wire = CrystalClick::Native::Protocol.new(io)
    wire.handshake("db", "user", "pass")
    error = expect_raises(CrystalClick::ServerError) { wire.read_packet }
    error.code.should eq(42)
    error.message.to_s.includes?("pass").should be_false
    error.nested_code.should eq(43)
  end

  it "rejects truncated, oversized and unexpected packets" do
    ["", "03", "038080808080808080808002", "04", "0a", "0e", "ff01", "010178",
     "0100017f", "02" + "2a000000" + "ffffffff0f"].each do |payload|
      wire = CrystalClick::Native::Protocol.new(WireIO.new(payload.hexbytes))
      expect_raises(CrystalClick::Error) { wire.read_packet }
    end
  end

  it "preserves non-ASCII error text without accepting embedded control characters" do
    wire = CrystalClick::Native::Protocol.new(WireIO.new("022a000000014505d09ed0ba0a0000".hexbytes))
    error = expect_raises(CrystalClick::ServerError) { wire.read_packet }
    error.message.should eq("ClickHouse error 42: \u041e\u043a?")
  end

  it "rejects old peers before query transmission" do
    wire = CrystalClick::Native::Protocol.new(WireIO.new("00024348010201000000".hexbytes))
    expect_raises(CrystalClick::Native::ProtocolError) { wire.handshake("db", "user", "pass") }
  end

  it "writes query settings, initial client info, terminator and cancel" do
    io = WireIO.new(WireFixture.bytes(WireFixture::HELLO))
    wire = CrystalClick::Native::Protocol.new(io)
    wire.handshake("db", "user", "pass")
    hello_size = io.output.size
    wire.send_query("SELECT 1", "qid", "user")
    query = io.output.to_slice[hello_size..].hexstring
    # Query and ClientInfo fields follow Connection::sendQuery and
    # ClientInfo::write at revision 54429. The fixture is intentionally
    # independent of the protocol writer.
    query.should eq(
      "01037169640104757365720371696409302e302e302e303a30" +
      "0100076372797374616c0c4372797374616c436c69636b01009da9030000" +
      "08726561646f6e6c79010132" +
      "0f73656e645f6c6f67735f6c6576656c00046e6f6e6500" +
      "02000853454c45435420310200010002ffffffff000000"
    )
    query.starts_with?("010371696401047573657203716964").should be_true
    query.includes?("08726561646f6e6c79010132").should be_true
    query.includes?("0f73656e645f6c6f67735f6c6576656c00046e6f6e65").should be_true
    query.ends_with?("0853454c45435420310200010002ffffffff000000").should be_true
    wire.cancel
    io.output.to_slice.last.should eq(3_u8)
  end

  it "negotiates 54459 and writes the quota addendum after Hello" do
    io = WireIO.new(WireFixture::PARAM_HELLO.hexbytes)
    wire = CrystalClick::Native::Protocol.new(io, revision: 54459_u64)
    wire.revision.should eq(54459_u64)
    wire.handshake("db", "user", "pass").revision.should eq(54459_u64)
    # Client Hello followed by the empty quota key from Connection::sendAddendum.
    io.output.to_slice.hexstring.should eq(
      "000c4372797374616c436c69636b0100bba9030264620475736572047061737300"
    )
  end

  it "writes 54459 ClientInfo and custom parameters after SQL" do
    io = WireIO.new(WireFixture::PARAM_HELLO.hexbytes)
    wire = CrystalClick::Native::Protocol.new(io, revision: 54459_u64)
    wire.handshake("db", "user", "pass")
    start = io.output.size
    before = (Time.utc.to_unix_ns // 1000).to_i64
    wire.send_query("SELECT {x:String}, {page:UInt64}", "qid", "user", [
      {"x", "'John\\'s \\\\ Doe'"}, {"page", "'12'"},
    ])
    after = (Time.utc.to_unix_ns // 1000).to_i64
    query = io.output.to_slice[start..].dup
    # ClientInfo's initial query start time is a fixed-width little-endian Int64.
    stamp_offset = 25
    stamp = IO::Memory.new(query[stamp_offset, 8]).read_bytes(Int64, IO::ByteFormat::LittleEndian)
    (before <= stamp <= after).should be_true
    query[stamp_offset, 8].fill(0_u8)
    # The parameter name `page` collides with a built-in setting. Both names
    # carry CUSTOM=2 and quoted string values, including the escaped apostrophe.
    query.hexstring.should eq(
      "01037169640104757365720371696409302e302e302e303a300000000000000000" +
      "0100076372797374616c0c4372797374616c436c69636b0100bba90300000000000000" +
      "08726561646f6e6c79010132" +
      "0f73656e645f6c6f67735f6c6576656c00046e6f6e65" +
      "1373656e645f70726f66696c655f6576656e747300013000" +
      "0002002053454c454354207b783a537472696e677d2c207b706167653a55496e7436347d" +
      "01780210274a6f686e5c2773205c5c20446f6527047061676502042731322700" +
      "0200010002ffffffff000000"
    )
  end

  it "rejects unsupported revisions, old peers and parameters on the old profile" do
    io = WireIO.new(WireFixture::HELLO.hexbytes)
    expect_raises(CrystalClick::Native::ProtocolError) do
      CrystalClick::Native::Protocol.new(io, revision: 54458_u64)
    end
    io.output.size.should eq(0)
    wire = CrystalClick::Native::Protocol.new(io, revision: 54459_u64)
    expect_raises(CrystalClick::Native::ProtocolError) { wire.handshake("db", "user", "pass") }
    old_io = WireIO.new(WireFixture::HELLO.hexbytes)
    old = CrystalClick::Native::Protocol.new(old_io)
    old.handshake("db", "user", "pass")
    start = old_io.output.size
    expect_raises(CrystalClick::Native::ProtocolError) do
      old.send_query("SELECT {x:String}", "qid", "user", [{"x", "'value'"}])
    end
    old_io.output.size.should eq(start)
  end

  it "rejects invalid parameter names before sending any query bytes" do
    io = WireIO.new(WireFixture::PARAM_HELLO.hexbytes)
    wire = CrystalClick::Native::Protocol.new(io, revision: 54459_u64)
    wire.handshake("db", "user", "pass")
    start = io.output.size
    expect_raises(CrystalClick::Native::ProtocolError) do
      wire.send_query("SELECT 1", "qid", "user", [{"", "'value'"}])
    end
    io.output.size.should eq(start)
  end

  it "reads ordinary 54459 blocks and rejects unsupported controls and custom serialization" do
    # 54454+ adds a per-column custom serialization flag after the type.
    io = WireIO.new(WireFixture.bytes(WireFixture::PARAM_HELLO,
      "0100010002ffffffff00010101780555496e74380007", WireFixture::PROGRESS, WireFixture::PROFILE, "05"))
    wire = CrystalClick::Native::Protocol.new(io, revision: 54459_u64)
    wire.handshake("db", "user", "pass")
    wire.read_packet.as(CrystalClick::Native::Data).batch.not_nil![0][0].should eq(7_u8)
    wire.read_packet.as(CrystalClick::Native::Progress).written_bytes.should eq(6_u64)
    wire.read_packet.as(CrystalClick::Native::ProfileInfo).rows.should eq(1_u64)
    wire.read_packet.should be_a(CrystalClick::Native::EndOfStream)
    ["0a", "0b", "0c", "0d", "0e", "11", "12",
     "0100010002ffffffff00010101780555496e743801"].each do |hex|
      bad = CrystalClick::Native::Protocol.new(WireIO.new(hex.hexbytes), revision: 54459_u64)
      expect_raises(CrystalClick::Error) { bad.read_packet }
    end
  end
end

describe "Native wire boundaries" do
  it "rejects every truncated prefix of the independently encoded packets" do
    [WireFixture::HELLO, WireFixture::DATA, WireFixture::PROGRESS, WireFixture::PROFILE,
     WireFixture::TOTALS, WireFixture::EXTREMES].each do |hex|
      bytes = hex.hexbytes
      bytes.size.times do |size|
        wire = CrystalClick::Native::Protocol.new(WireIO.new(bytes[0, size]))
        expect_raises(CrystalClick::Error) do
          if hex == WireFixture::HELLO
            wire.handshake("db", "user", "pass")
          else
            wire.read_packet
          end
        end
      end
    end
  end

  it "rejects bad block metadata, invalid flags, oversized values and unknown controls" do
    [
      "0100010200",             # invalid overflow flag
      "01000100010000",         # duplicate BlockInfo field
      "01000300",               # newer BlockInfo field
      "01017800",               # named temporary table
      "06010203020401",         # invalid profile boolean
      "038000",                 # noncanonical VarUInt
      "03ffffffffffffffffff02", # UInt64 overflow
      "0100000101ffffffff0f",   # oversized column name
      "10", "11", "12",         # unsupported server controls
    ].each do |hex|
      wire = CrystalClick::Native::Protocol.new(WireIO.new(hex.hexbytes))
      expect_raises(CrystalClick::Error) { wire.read_packet }
    end
  end

  it "applies block limits before allocating or consuming column data" do
    limits = CrystalClick::Native::Limits.new(max_rows: 0)
    wire = CrystalClick::Native::Protocol.new(WireIO.new(WireFixture::DATA.hexbytes), limits)
    expect_raises(CrystalClick::Native::LimitError) { wire.read_packet }
  end

  it "bounds nested exceptions and keeps messages out of inspection" do
    nested = "2b000000014501780001" * 9
    wire = CrystalClick::Native::Protocol.new(WireIO.new(("022a000000014501780001" + nested).hexbytes))
    expect_raises(CrystalClick::Native::ProtocolError) { wire.read_packet }
    error = CrystalClick::ServerError.new(42, "private text")
    error.inspect.includes?("private text").should be_false
    wire.inspect.includes?("WireIO").should be_false
  end

  it "rejects control characters in credentials before writing anything" do
    io = WireIO.new(Bytes.empty)
    wire = CrystalClick::Native::Protocol.new(io)
    expect_raises(CrystalClick::Native::ProtocolError) { wire.handshake("db", "user", "pa\nss") }
    io.output.size.should eq(0)
  end
end
