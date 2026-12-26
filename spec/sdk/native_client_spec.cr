require "spec"
require "../../src/crystal-click/client"

# A scripted loopback peer controls packet boundaries and silent periods.
# The separate integration suite uses real server processes for both transports.
private record NativeByte, x : UInt8

private module NativePeer
  HELLO  = "0002434801029da90303555443047365727603".hexbytes
  HEADER = "0100010002ffffffff00010001780555496e7438".hexbytes
  DATA   = "0100010002ffffffff00010101780555496e743807".hexbytes
  EMPTY  = "0100010002ffffffff000000".hexbytes

  def self.open(query_timeout = 5.seconds, &)
    server = TCPServer.new("127.0.0.1", 0)
    begin
      CrystalClick::Client.open(host: "127.0.0.1", port: server.local_address.port,
        io_timeout: 3.seconds, cleanup_timeout: 80.milliseconds, query_timeout: query_timeout) do |db|
        yield db, server
      end
    ensure
      server.close
    end
  end

  def self.answer(server, &)
    server.accept do |peer|
      peer.read_timeout = 2.seconds
      peer.write(HELLO)
      yield peer
    end
  end
end

module CrystalClick
  describe Client do
    it "refuses a parameter request on an old peer before dispatch" do
      NativePeer.open do |db, server|
        request = db.request("SELECT {x:UInt8}", params: {x: 7_u8})
        job = db.start(request) { fail "unexpected delivery" }
        NativePeer.answer(server) do |_peer|
          result = job.await
          result.error.should be_a(Native::ProtocolError)
          result.not_sent?.should be_true
          result.attempt?.should be_nil
        end
      end
    end

    it "stops typed delivery between rows within a block and charges just the completed prefix" do
      NativePeer.open do |db, server|
        entered = Channel(Nil).new
        gate = Channel(Nil).new
        rows = [] of UInt8
        job = db.start("SELECT 7 AS x", as: NativeByte) do |record|
          rows << record.x
          entered.close
          gate.receive?
        end
        NativePeer.answer(server) do |peer|
          peer.write("0100010002ffffffff00010301780555496e743807080905".hexbytes)
          select
          when entered.receive?
          when timeout(2.seconds) then fail "record delivery did not start"
          end
          job.cancel
          gate.close
          result = job.await
          result.stopped?.should be_true
          rows.should eq([7_u8])
          result.delivered_rows.should eq(1)
          result.delivered_bytes.should eq(1)
          result.boundary.end_of_stream?.should be_true
        end
      end
    end

    it "cancels before checkout without allocating a query ID or connecting" do
      client = Client.new(host: "127.0.0.1", port: 1)
      job = client.start("SELECT 1") { fail "unexpected delivery" }
      job.cancel
      job.cancel
      result = job.await
      result.stopped?.should be_true
      result.attempt?.should be_nil
      result.cancel_sent?.should be_false
      result.not_sent?.should be_true
      job.await.same?(result).should be_true
      job.snapshot.terminal?.should be_true
      client.close
    end

    it "rejects ambiguous configuration and keeps credentials out of inspection" do
      expect_raises(ArgumentError) { Client.new(password: "sentinel") }
      expect_raises(ArgumentError) { Client.new(ca_file: "test.pem") }
      expect_raises(ArgumentError) { Client.new(host: "user@host") }
      expect_raises(ArgumentError) { Client.new(query_timeout: Time::Span.zero) }
      Client.open(tls: true, password: "sentinel") do |db|
        db.inspect.should_not contain("sentinel")
        expect_raises(ArgumentError) { db.start("INSERT INTO t VALUES (1)") { } }
        expect_raises(ArgumentError) { db.start("SELECTED x") { } }
        db.close
        error = expect_raises(QueryError) { db.query("SELECT 1") { } }
        error.outcome.stop_reason.should eq(StopReason::ClientClosed)
        error.outcome.not_sent?.should be_true
      end
    end

    it "accumulates deltas before coalescing, tracks pressure, and freezes one outcome" do
      NativePeer.open do |db, server|
        gate = Channel(Nil).new
        entered = Channel(Nil).new
        job = db.start("SELECT 7 AS x") do |batch|
          batch[0][0].should eq(7_u8)
          entered.close
          gate.receive?
        end
        initial = job.snapshot
        initial.read_rows.should be_nil
        initial.estimated_rows.should be_nil
        initial.attempt?.should be_nil
        NativePeer.answer(server) do |peer|
          peer.write(NativePeer::HEADER)
          peer.write("030000000000030a03140000030f04500000".hexbytes)
          peer.write(NativePeer::DATA)
          peer.write(NativePeer::EMPTY)
          peer.write("0601020301040105".hexbytes)
          select
          when entered.receive?
          when timeout(2.seconds) then fail "consumer did not run"
          end
          snap = job.next_snapshot(after: initial.sequence, wait: 1.second)
          snap.skipped.should be > 0
          snap.read_rows.should eq(25_u64)
          snap.estimated_rows.should eq(100_u64)
          snap.read_bytes.should eq(7_u64)
          snap.delivered_rows.should eq(0)
          snap.consumer_busy?.should be_true
          snap.queued_bytes.should eq(0_u64)
          snap.terminal?.should be_false
          snap.attempt?.not_nil!.operation_id.should eq(job.operation_id)
          snap.progress_age.should_not be_nil
          job.next_snapshot(after: snap.sequence, wait: 1.millisecond).sequence.should eq(snap.sequence)
          waiters = Channel(QueryOutcome).new(2)
          2.times { spawn { waiters.send(job.await) } }
          gate.close
          result = waiters.receive
          waiters.receive.same?(result).should be_true
          result.succeeded?.should be_true
          result.boundary.end_of_stream?.should be_true
          result.profile.not_nil!.blocks.should eq(2)
          result.delivered_rows.should eq(1)
          result.delivered_bytes.should eq(1)
          result.snapshot.consumer_busy?.should be_false
          result.snapshot.queued_bytes.should eq(0_u64)
          job.cancel
          job.snapshot.should eq(result.snapshot)
          job.await.same?(result).should be_true
        end
      end
    end

    it "cancels a queued request and bounds a stalled handshake without dispatch" do
      NativePeer.open do |db, server|
        first = db.start("SELECT 1") { }
        server.accept do |_peer|
          queued = db.start("SELECT 2") { }
          Fiber.yield
          queued.snapshot.phase.acquiring?.should be_true
          queued.cancel
          queued.await.not_sent?.should be_true
          first.snapshot.terminal?.should be_false
          first.cancel
          result = first.await
          result.not_sent?.should be_true
          result.stopped?.should be_true
          result.snapshot.elapsed.should be < 2.seconds
        end
      end
    end

    it "ignores an expired cancellation on a second exchange over the same socket" do
      NativePeer.open do |db, server|
        first = db.start("SELECT 7") { }
        NativePeer.answer(server) do |peer|
          peer.write(NativePeer::DATA)
          peer.write_byte(5_u8)
          initial = first.await
          initial.succeeded?.should be_true
          second = db.start("SELECT 7") { }
          snap = second.snapshot
          until snap.attempt? || snap.terminal?
            snap = second.next_snapshot(after: snap.sequence, wait: 100.milliseconds)
          end
          snap.attempt?.not_nil!.query_id.should_not eq(initial.attempt?.not_nil!.query_id)
          first.cancel
          peer.write(NativePeer::DATA)
          peer.write_byte(5_u8)
          result = second.await
          result.reused?.should be_true
          result.succeeded?.should be_true
          result.delivered_rows.should eq(1)
          first.await.same?(initial).should be_true
        end
      end
    end

    it "retires a socket on deadline in a partial packet without sending an unsafe Cancel" do
      NativePeer.open(query_timeout: 150.milliseconds) do |db, server|
        job = db.start("SELECT 1") { fail "incomplete data" }
        NativePeer.answer(server) do |peer|
          peer.write(NativePeer::DATA[0...-1])
          result = job.await
          result.stop_reason.should eq(StopReason::Deadline)
          result.boundary.unknown?.should be_true
          result.cancel_sent?.should be_false
          result.snapshot.elapsed.should be < 2.seconds
          result.delivered_rows.should eq(0)
        end
      end
    end

    it "keeps a winning stop while a callback returns and a queued EOS arrives" do
      NativePeer.open do |db, server|
        entered = Channel(Nil).new
        gate = Channel(Nil).new
        job = db.start("SELECT 7") do
          entered.close
          gate.receive?
        end
        NativePeer.answer(server) do |peer|
          peer.write(NativePeer::DATA)
          peer.write(NativePeer::DATA)
          peer.write_byte(5_u8)
          select
          when entered.receive?
          when timeout(2.seconds) then fail "consumer did not run"
          end
          job.cancel
          db.close
          job.snapshot.stop_reason.should eq(StopReason::Cancelled)
          gate.close
          result = job.await
          result.cancel_sent?.should be_true
          result.boundary.end_of_stream?.should be_true
          result.delivered_rows.should eq(1)
          result.stopped?.should be_true
          job.await.same?(result).should be_true
        end
      end
    end

    it "fails after partial delivery on a changed schema or a missing terminal packet" do
      [true, false].each do |drift|
        NativePeer.open do |db, server|
          job = db.start("SELECT 7") { }
          NativePeer.answer(server) do |peer|
            peer.write(NativePeer::DATA)
            if drift
              changed = NativePeer::DATA.dup
              changed[13] = 'y'.ord.to_u8
              peer.write(changed)
              peer.write_byte(5_u8)
            else
              peer.close_write
            end
            outcome = job.await
            outcome.failed?.should be_true
            outcome.error.should be_a(Native::ProtocolError)
            outcome.delivered_rows.should eq(1)
            outcome.failure_phase.should eq(QueryPhase::Streaming)
            outcome.boundary.unknown?.should be_true unless drift
          end
        end
      end
    end

    it "preserves a consumer failure if cleanup stalls" do
      NativePeer.open do |db, server|
        failure = Exception.new("consumer stopped here")
        job = db.start("SELECT 7") { raise failure }
        NativePeer.answer(server) do |peer|
          peer.write(NativePeer::DATA)
          result = job.await
          result.failed?.should be_true
          result.error.same?(failure).should be_true
          result.inspect.should eq("CrystalClick::QueryOutcome(Failed, Unknown)")
          result.cancel_sent?.should be_true
          result.boundary.unknown?.should be_true
          result.delivered_rows.should eq(0)
          result.snapshot.elapsed.should be < 2.seconds
        end
      end
    end
  end

  describe QueryExecution do
    it "keeps a zero estimate unknown and rejects counter overflow atomically" do
      state = QueryExecution.new
      state.progress(Native::Progress.new(1_u64, UInt64::MAX, 0_u64, 0_u64, 0_u64))
      state.snapshot.estimated_rows.should be_nil
      expect_raises(OverflowError) { state.progress(Native::Progress.new(1_u64, 1_u64, 2_u64, 0_u64, 0_u64)) }
      state.snapshot.read_rows.should eq(1)
      state.snapshot.read_bytes.should eq(UInt64::MAX)
      state.snapshot.estimated_rows.should be_nil
    end
  end
end
