require "spec"
require "../../src/crystal-click/client"

module CrystalClick
  describe "Native pool" do
    it "limits leases and queued waiters and stops admission on close" do
      Client.open(pool_size: 1, max_waiters: 1, checkout_timeout: 2.seconds) do |db|
        db.session do |_session|
          db.pool_stats.busy.should eq(1)
          first = db.start("SELECT 1") { fail "unreachable" }
          until db.pool_stats.waiting == 1 || first.snapshot.terminal?
            Fiber.yield
          end
          db.pool_stats.waiting.should eq(1)
          first.inspect.should eq("CrystalClick::QueryHandle(#{first.operation_id})")
          first.snapshot.attempt?.should be_nil
          rejected = db.start("SELECT 2") { }.await
          rejected.not_sent?.should be_true
          rejected.error.should be_a(PoolFullError)
          first.cancel
          first.await.not_sent?.should be_true
          db.pool_stats.waiting.should eq(0)
          another = db.start("SELECT 3") { }
          until db.pool_stats.waiting == 1 || another.snapshot.terminal?
            Fiber.yield
          end
          db.close
          another.await.stop_reason.should eq(StopReason::ClientClosed)
        end
        db.pool_stats.busy.should eq(0)
        db.pool_stats.closed?.should be_true
      end
    end

    it "times out before dispatch and releases the slot on a block exception" do
      metrics = Telemetry.new
      Client.open(checkout_timeout: 15.milliseconds, telemetry: metrics) do |db|
        expect_raises(Exception, "session exit") do
          db.session do |_session|
            receipt = db.insert_rows("events", [{id: 1_u64}], ack: :sync)
            receipt.not_sent?.should be_true
            receipt.error.should be_a(CheckoutTimeoutError)
            receipt.attempt?.should be_nil
            receipt.query_id.should be_nil
            metrics.snapshot.pool_timeouts.should eq(1)
            raise "session exit"
          end
        end
        db.pool_stats.busy.should eq(0)
        db.pool_stats.waiting.should eq(0)
      end
    end

    it "validates the deployment before allocating a socket" do
      expect_raises(ArgumentError) { Client.new(pool_size: 0) }
      expect_raises(ArgumentError) { Client.new(max_waiters: -1) }
      expect_raises(ArgumentError) { Client.new(checkout_timeout: Time::Span.zero) }
      expect_raises(ArgumentError) { Client.new(endpoints: [] of Endpoint) }
      expect_raises(ArgumentError) { Client.new(endpoints: [Endpoint.new("a", 1)], host: "b") }
      expect_raises(ArgumentError) { Client.new(endpoints: [Endpoint.new("a", 1)] * 2) }
      expect_raises(ArgumentError) { Client.new(host: "demo.clickhouse.cloud") }
      expect_raises(ArgumentError) { Client.new(host: "DEMO.CLICKHOUSE.CLOUD.") }
      expect_raises(ArgumentError) { Endpoint.new("a@b", 1) }
      expect_raises(ArgumentError) { Endpoint.new("a", 0) }
      expect_raises(ArgumentError) { Client.new(host: "localhost", port: 0) }
    end

    it "admits queued fibers in FIFO order and updates pressure counters" do
      metrics = Telemetry.new
      Client.open(pool_size: 1, max_waiters: 3, telemetry: metrics) do |db|
        order = Channel(Int32).new(3)
        db.session do
          3.times do |index|
            spawn do
              db.session { order.send(index) }
            end
            started = Time.instant
            until db.pool_stats.waiting == index + 1
              raise "waiter admission stalled" if started.elapsed > 2.seconds
              Fiber.yield
            end
          end
          expect_raises(PoolFullError) { db.session { fail "overflow" } }
        end
        3.times do |i|
          select
          when next_index = order.receive
            next_index.should eq(i)
          when timeout(2.seconds)
            fail "missed handoff"
          end
        end
        metrics.snapshot.pool_queue_peak.should eq(3)
        metrics.snapshot.pool_queue_depth.should eq(0)
        metrics.snapshot.pool_rejections.should eq(1)
        metrics.snapshot.pool_checkouts.should eq(5)
      end
    end

    it "does not let a session escape the block or change its owning fiber" do
      Client.open do |db|
        escaped = db.session do |session|
          error = Channel(Exception?).new
          spawn do
            error.send(session.insert_rows("events", [{id: 1_u64}], ack: :sync).error)
          end
          error.receive.should be_a(SessionLostError)
          session
        end
        outcome = expect_raises(QueryError) { escaped.query("SELECT 1") { } }.outcome
        outcome.not_sent?.should be_true
        outcome.stop_reason.should eq(StopReason::ClientClosed)
        db.close
        expect_raises(SessionLostError) { db.session { } }
        expect_raises(Error, "client closed") { db.inspector }
      end
    end

    it "restricts session commands before checkout" do
      Client.open do |db|
        db.session do |session|
          expect_raises(ArgumentError) { session.set(:readonly, 0) }
          expect_raises(ArgumentError) { session.set(:max_threads, -1) }
          schema = Batch.from_rows([{id: 1_u64}]).schema
          ["db.name", "x`", "name (x UInt8)", "x; SELECT 1", ""].each do |name|
            expect_raises(ArgumentError) { session.create_temporary_table(name, schema) }
          end
          duplicate = Schema.new([Column.uint64("id", [1_u64])] * 2)
          expect_raises(ArgumentError) { session.create_temporary_table("events", duplicate) }
          expect_raises(ArgumentError) { session.create_temporary_table("events", Schema.new([] of Column)) }
          expect_raises(ArgumentError) { session.query("SET max_threads = 8") { } }
        end
        expect_raises(SessionLostError) { db.session_command(SessionCommand.setting(:max_block_size, 1)) }
      end
    end

    it "does not fail over on a malformed Hello" do
      server = TCPServer.new("127.0.0.1", 0)
      spawn do
        socket = server.accept
        socket.write_byte(77_u8)
        socket.flush
        socket.close
      end
      endpoint = Endpoint.new("127.0.0.1", server.local_address.port)
      Client.open(endpoints: [endpoint, Endpoint.new("localhost", 1)], query_timeout: 2.seconds) do |db|
        result = db.start("SELECT 1") { fail "unexpected row" }.await
        result.failed?.should be_true
        result.not_sent?.should be_true
        result.attempt?.should be_nil
        db.pool_stats.failovers.should eq(0)
      end
    ensure
      server.try(&.close)
    end

    it "requires direct, unambiguous identity for diagnostics" do
      a = Endpoint.new("private-a", 9000)
      b = Endpoint.new("private-b", 9000)
      a.inspect.should_not contain("private")
      a.cloud?.should be_false
      Endpoint.new("east.clickhouse.cloud.", 9440).cloud?.should be_true
      Client.open(endpoints: [a, b]) do |db|
        expect_raises(ArgumentError, "AttemptRef") { db.inspector }
        expect_raises(ArgumentError, "AttemptRef") { db.explain("SELECT 1") }
      end
      Client.open(proxied: true) do |db|
        expect_raises(ArgumentError, "direct endpoint") { db.inspector }
      end
    end

    it "keeps the service profile TLS-only and rejects malformed service names" do
      ["", ".host", "invalid..tld", "-host", "host-", "a/b", "a:b", "https://service", "127.0.0.1",
       "x@service", "a" * 64 + ".cloud"].each do |host|
        expect_raises(ArgumentError) { Cloud.new(host: host) }
      end
      expect_raises(ArgumentError) { Cloud.new(host: "service", native_port: -1) }
      expect_raises(ArgumentError) { Cloud.new(host: "service", https_port: 65536) }
      expect_raises(ArgumentError) { Cloud.new(host: "service", user: "") }
      expect_raises(ArgumentError) { Cloud.new(host: "service", password: "x\n") }
      service = Cloud.new(host: "private.clickhouse.cloud", user: "private", password: "private")
      service.inspect.should_not contain("private")
      service.https.inspect.should contain("tls=true")
      client = service.native(pool_size: 3)
      client.inspect.should contain("tls=true")
      client.pool_stats.capacity.should eq(3)
      client.close
      scoped = service.native { |db| db }
      scoped.pool_stats.closed?.should be_true
    end
  end
end
