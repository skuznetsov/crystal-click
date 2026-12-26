require "spec"
require "../../src/crystal-click/client"

module CrystalClick
  describe "Native INSERT" do
    it "rejects empty input, arbitrary SQL, schema drift and duplicate columns before checkout" do
      Client.open(host: "127.0.0.1", port: 1) do |db|
        x = Column.uint8("x", Bytes[1])
        batch = Batch.new([x])
        ["events RETURNING x", "events VALUES", "events;SELECT 1", "", ".events", "a.b.c", "events\n"].each do |target|
          receipt = db.insert(target, batch, ack: :sync)
          receipt.status.not_sent?.should be_true
          receipt.error.should be_a(ArgumentError)
          receipt.attempt?.should be_nil
        end
        db.insert_batches("events", [] of Batch, ack: :sync).error.should be_a(ArgumentError)
        db.insert("events", Batch.new([x, x]), ack: :sync).error.should be_a(ArgumentError)
        db.insert("events", Batch.new([Column.uint8("x", Bytes.empty)]), ack: :sync).error.should be_a(ArgumentError)
        db.insert("events", Batch.new([Column.uint8("x) VALUES (1)", Bytes[7])]), ack: :sync).error.should be_a(ArgumentError)
        next_batch = Batch.new([Column.uint8("y", Bytes[1])])
        failed = db.insert_batches("events", [batch, next_batch], ack: :sync)
        failed.status.not_sent?.should be_true
        failed.rows.should eq(2)
        failed.error.should be_a(ArgumentError)
      end
    end
  end
end

private module InsertPeer
  HELLO    = "0002434801029da90303555443047365727603".hexbytes
  SAMPLE   = "0100010002ffffffff00010001780555496e7438".hexbytes
  COLUMNS  = "0b0003616263".hexbytes
  PROGRESS = "030000000109".hexbytes
  REFUSAL  = "022a0000000145046f6f70730000".hexbytes
  ROW      = "0200010002ffffffff00010101780555496e743807".hexbytes
  MARKER   = "0200010002ffffffff000000".hexbytes

  def self.read(peer, expected : Bytes)
    received = Bytes.new(expected.size)
    peer.read_fully(received)
    received.should eq(expected)
  end

  def self.query(peer)
    request = peer.gets(" VALUES").not_nil!
    request.should contain("INSERT INTO `default`.`events` (`x`) VALUES")
    request.should contain("\x0casync_insert\x01\x010")
    request.should_not contain("readonly")
    read(peer, MARKER)
  end

  def self.test(batch = CrystalClick::Batch.new([CrystalClick::Column.uint8("x", Bytes[7])]),
                timeout = 3.seconds, &)
    server = TCPServer.new("127.0.0.1", 0)
    begin
      CrystalClick::Client.open(host: "127.0.0.1", port: server.local_address.port, query_timeout: timeout,
        cleanup_timeout: 50.milliseconds, io_timeout: 2.seconds) do |db|
        result = Channel(CrystalClick::InsertReceipt).new(1)
        spawn { result.send(db.insert_columns("default.events", [batch[0]], ack: :sync)) }
        server.accept do |peer|
          peer.read_timeout = 2.seconds
          peer.write(HELLO)
          query(peer)
          yield peer, result
        end
      end
    ensure
      server.close
    end
  end
end

module CrystalClick
  describe "Native INSERT exchange" do
    it "holds the receipt through the sample, two progress packets and the final marker" do
      InsertPeer.test do |peer, result|
        peer.write(InsertPeer::COLUMNS)
        peer.write(InsertPeer::PROGRESS)
        peer.write(InsertPeer::SAMPLE)
        InsertPeer.read(peer, InsertPeer::ROW)
        InsertPeer.read(peer, InsertPeer::MARKER)
        peer.write(InsertPeer::PROGRESS)
        select
        when result.receive then fail "progress or a local flush confirmed the insert"
        when timeout(15.milliseconds)
        end
        peer.write_byte(5_u8)
        receipt = result.receive
        receipt.confirmed?.should be_true
        receipt.ack.sync?.should be_true
        receipt.outcome.not_nil!.snapshot.written_rows.should eq(2)
        receipt.outcome.not_nil!.snapshot.written_bytes.should eq(18)
        receipt.outcome.not_nil!.boundary.end_of_stream?.should be_true
        receipt.attempt?.should_not be_nil
      end
    end

    it "rejects a mismatched sample before sending any rows" do
      InsertPeer.test do |peer, result|
        sample = InsertPeer::SAMPLE.dup
        sample[13] = 'y'.ord.to_u8
        peer.write(sample)
        receipt = result.receive
        receipt.rejected?.should be_true
        receipt.error.should be_a(MappingError)
        receipt.outcome.not_nil!.schema.not_nil![0].name.should eq("y")
        peer.read_byte.should be_nil
      end
    end

    it "classifies the same server exception by whether upload could have started" do
      InsertPeer.test do |peer, result|
        peer.write(InsertPeer::REFUSAL)
        receipt = result.receive
        receipt.rejected?.should be_true
        receipt.error.as(ServerError).code.should eq(42)
        receipt.inspect.should_not contain("oops")
        receipt.to_s.should_not contain("oops")
      end
      InsertPeer.test do |peer, result|
        peer.write(InsertPeer::SAMPLE)
        InsertPeer.read(peer, InsertPeer::ROW)
        InsertPeer.read(peer, InsertPeer::MARKER)
        peer.write(InsertPeer::REFUSAL)
        receipt = result.receive
        receipt.unknown?.should be_true
        receipt.outcome.not_nil!.boundary.server_exception?.should be_true
        receipt.error.as(ServerError).code.should eq(42)
      end
    end

    it "refuses premature success, duplicate metadata and invalid samples" do
      ["05", "0b00000b0000", "0100010002ffffffff000000",
       "0100010002ffffffff00010101780555496e743807", InsertPeer::SAMPLE.hexstring + "05"].each do |reply|
        InsertPeer.test do |peer, result|
          peer.write(reply.hexbytes)
          receipt = result.receive
          receipt.unknown?.should be_true
          receipt.error.should be_a(Native::ProtocolError)
          receipt.outcome.not_nil!.boundary.unknown?.should be_true
        end
      end
    end

    it "consumes an exception following a sample in the same read buffer before uploading" do
      InsertPeer.test do |peer, result|
        peer.write((InsertPeer::SAMPLE.hexstring + InsertPeer::REFUSAL.hexstring).hexbytes)
        receipt = result.receive
        receipt.rejected?.should be_true
        receipt.error.as(ServerError).code.should eq(42)
        peer.read_byte.should be_nil
      end
    end

    it "receives progress and a server exception during a large block without waiting for the upload" do
      batch = Batch.new([Column.string("x", ["a" * (4 * 1024 * 1024)])])
      InsertPeer.test(batch) do |peer, result|
        peer.write("0100010002ffffffff000100017806537472696e67".hexbytes)
        peer.read_fully(Bytes.new(4096))
        peer.write((InsertPeer::PROGRESS.hexstring + InsertPeer::REFUSAL.hexstring).hexbytes)
        # No more reads from this peer. Finishing the whole write would block.
        receipt = result.receive
        receipt.unknown?.should be_true
        receipt.error.as(ServerError).code.should eq(42)
        receipt.outcome.not_nil!.snapshot.written_rows.should eq(1)
      end
    end

    it "reports a stopped local exchange and unknown delivery if the terminal packet never arrives" do
      InsertPeer.test(timeout: 250.milliseconds) do |peer, result|
        peer.write(InsertPeer::SAMPLE)
        InsertPeer.read(peer, InsertPeer::ROW)
        InsertPeer.read(peer, InsertPeer::MARKER)
        receipt = result.receive
        receipt.unknown?.should be_true
        receipt.outcome.not_nil!.stop_reason.should eq(StopReason::Deadline)
        receipt.attempt?.should_not be_nil
      end
    end

    it "validates even the last block and accounts for serialization flags before dispatch" do
      x = Batch.new([Column.uint8("x", Bytes[7])])
      larger = Batch.new([Column.uint8("x", Bytes[7, 8])])
      size = InsertPeer::ROW.size - 10 + 1
      Client.open(host: "127.0.0.1", port: 1, limits: Native::Limits.new(max_block_bytes: size.to_i64)) do |db|
        db.insert_block_bytes(x).should eq(size)
        receipt = db.insert_batches("events", [x, larger], ack: :sync)
        receipt.not_sent?.should be_true
        receipt.error.should be_a(Native::LimitError)
        receipt.attempt?.should be_nil
        db.close
        closed = db.insert("events", x, ack: :sync)
        closed.not_sent?.should be_true
        closed.outcome.not_nil!.stop_reason.should eq(StopReason::ClientClosed)
      end
      io = IO::Memory.new
      Native::Writer.new(io).write_packet_block(x, custom_serialization: true)
      io.to_slice.hexstring.should eq("010101780555496e74380007")
      io.size.should eq(size)
    end
  end
end
