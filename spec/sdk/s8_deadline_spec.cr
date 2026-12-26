require "spec"
require "../../src/crystal-click/client"

module CrystalClick
  def self.await_dns_signal(signal : Channel(Nil)) : Nil
    select
    when signal.receive
    when timeout(2.seconds) then raise "DNS test peer did not signal"
    end
  end

  describe DeadlineDialer do
    it "tries the next address when a connected peer is unavailable" do
      server = TCPServer.new("127.0.0.1", 0)
      port = server.local_address.port
      refused = nil
      begin
        # Check that IPv6 loopback is available and its port is unused.
        refused = Socket.tcp(Socket::Family::INET6)
        refused.bind(Socket::IPAddress.new("::1", port))
        refused.close
      rescue ex : IO::Error
        pending!("IPv6 loopback is unavailable: #{ex.message}")
      end
      addresses = Socket::Addrinfo.tcp("::1", port, Socket::Family::INET6) +
                  Socket::Addrinfo.tcp("127.0.0.1", port, Socket::Family::INET)
      resolver = ->(_host : String, _port : Int32) { addresses }
      socket = DeadlineDialer.new(resolver: resolver).dial("test.invalid", port, 1.second)
      socket.remote_address.should eq(Socket::IPAddress.new("127.0.0.1", port))
      server.accept.close
    ensure
      socket.try(&.close)
      refused.try(&.close)
      server.try(&.close)
    end

    it "bounds a delayed resolver without dispatching and recovers its slot" do
      server = TCPServer.new("127.0.0.1", 0)
      port = server.local_address.port
      addresses = Socket::Addrinfo.tcp("127.0.0.1", port)
      entered = Channel(Nil).new(1)
      release = Channel(Nil).new(1)
      calls = Atomic(Int32).new(0)
      resolver = ->(_host : String, _port : Int32) do
        entered.send(nil)
        release.receive
        addresses
      end
      connector = ->(address : Socket::Addrinfo, _budget : Time::Span) do
        calls.add(1)
        raise "unexpected connect after deadline"
      end
      dialer = DeadlineDialer.new(resolver: resolver, connector: connector)
      started = Time.instant
      expect_raises(IO::TimeoutError) { dialer.dial("test.invalid", port, 40.milliseconds) }
      (Time.instant - started).should be < 1.second
      CrystalClick.await_dns_signal(entered)
      calls.get.should eq(0)
      DeadlineDialer.resolver_count.should eq(1)
      release.send(nil)
      until DeadlineDialer.resolver_count == 0
        raise "resolver did not recover" if started.elapsed > 2.seconds
        sleep 1.millisecond
      end
      socket = DeadlineDialer.new.dial("127.0.0.1", port, 1.second)
      accepted = server.accept
      socket.close
      accepted.close
    ensure
      server.try(&.close)
    end

    it "shares one budget between delayed addresses" do
      addresses = Socket::Addrinfo.tcp("127.0.0.1", 1)
      addresses = addresses + addresses
      calls = Atomic(Int32).new(0)
      resolver = ->(_host : String, _port : Int32) { addresses }
      budgets = [] of Time::Span
      connector = ->(_address : Socket::Addrinfo, budget : Time::Span) do
        budgets << budget
        calls.add(1)
        sleep budget
        raise IO::TimeoutError.new("injected address timeout")
      end
      started = Time.instant
      expect_raises(IO::TimeoutError) do
        DeadlineDialer.new(resolver: resolver, connector: connector).dial("test.invalid", 1, 80.milliseconds)
      end
      calls.get.should eq(2)
      budgets.first.should be <= 40.milliseconds
      budgets.sum.should be <= 81.milliseconds
      started.elapsed.should be < 250.milliseconds
    end

    it "stops waiting for resolution when cancellation is signalled" do
      release = Channel(Nil).new(1)
      stop = Channel(Nil).new
      resolver = ->(_host : String, _port : Int32) do
        release.receive
        [] of Socket::Addrinfo
      end
      spawn { sleep 20.milliseconds; stop.close }
      started = Time.instant
      expect_raises(IO::TimeoutError) do
        DeadlineDialer.new(resolver: resolver).dial("test.invalid", 1, 2.seconds, stop)
      end
      started.elapsed.should be < 1.second
    ensure
      release.try(&.send(nil))
      until DeadlineDialer.resolver_count == 0
        raise "cancelled resolver did not exit" if started && started.elapsed > 3.seconds
        sleep 1.millisecond
      end
    end

    it "bounds concurrent resolvers and lets numeric successors bypass saturated DNS" do
      server = TCPServer.new("127.0.0.1", 0)
      port = server.local_address.port
      entered = Channel(Nil).new(DeadlineDialer::RESOLVER_LIMIT)
      release = Channel(Nil).new
      finished = Channel(Nil).new(DeadlineDialer::RESOLVER_LIMIT)
      resolver = ->(_host : String, _port : Int32) do
        entered.send(nil)
        release.receive?
        [] of Socket::Addrinfo
      end
      DeadlineDialer::RESOLVER_LIMIT.times do
        spawn do
          begin
            DeadlineDialer.new(resolver: resolver).dial("test.invalid", port, 100.milliseconds).close
          rescue IO::TimeoutError
          ensure
            finished.send(nil)
          end
        end
      end
      DeadlineDialer::RESOLVER_LIMIT.times { CrystalClick.await_dns_signal(entered) }
      DeadlineDialer.resolver_count.should eq(DeadlineDialer::RESOLVER_LIMIT)
      expect_raises(IO::TimeoutError) do
        DeadlineDialer.new(resolver: resolver).dial("test.invalid", port, 25.milliseconds)
      end
      socket = DeadlineDialer.new.dial("127.0.0.1", port, 1.second)
      accepted = server.accept
      socket.close
      accepted.close
      DeadlineDialer::RESOLVER_LIMIT.times { CrystalClick.await_dns_signal(finished) }
      # The callers have timed out, but their blocked OS lookups still own
      # all slots. Neither transport may dispatch while waiting for one.
      DeadlineDialer.resolver_count.should eq(DeadlineDialer::RESOLVER_LIMIT)
      http = HTTPClient.new(host: "localhost", port: port, query_timeout: 35.milliseconds)
      receipt = http.insert("events", Batch.from_rows([{id: 1_u64}]), ack: :sync)
      receipt.not_sent?.should be_true
      receipt.query_id.should be_nil
      error = receipt.error.as(HTTPError)
      error.dispatched.should be_false
      error.phase.should eq(:deadline)
      Client.open(host: "localhost", port: port, pool_size: 1, query_timeout: 35.milliseconds) do |db|
        job = db.start("SELECT 1") { fail "dispatch during DNS saturation" }
        result = job.await
        result.stop_reason.should eq(StopReason::Deadline)
        result.attempt?.should be_nil
        result.not_sent?.should be_true
        job.await.same?(result).should be_true
        db.pool_stats.busy.should eq(0)
      end
      release.close
      started = Time.instant
      until DeadlineDialer.resolver_count == 0
        raise "resolver slots did not recover" if started.elapsed > 2.seconds
        sleep 1.millisecond
      end
    ensure
      release.try(&.close)
      server.try(&.close)
    end

    it "rejects a dispatch whose deadline passed before the watchdog ran" do
      server = Native::ServerInfo.new("test", 1_u64, 0_u64, 1_u64, "UTC", "test", 0_u64)
      attempt = AttemptRef.new("op", "query", 1, "127.0.0.1", 1, false, "db", "user", Time.utc, server)
      state = QueryExecution.new
      state.start_deadline(Time::Span.zero)
      state.dispatch(attempt).should be_false
      state.finish
      outcome = state.await
      outcome.not_sent?.should be_true
      outcome.stop_reason.should eq(StopReason::Deadline)
      outcome.attempt?.should be_nil
      live = QueryExecution.new
      live.start_deadline(1.second)
      live.dispatch(attempt).should be_true
      live.stop(StopReason::Cancelled)
      live.finish
      live.await.attempt?.should eq(attempt)
    end

    it "recovers the Native pool after a deadline and serves a successor through DNS" do
      server = TCPServer.new("127.0.0.1", 0)
      Client.open(host: "localhost", port: server.local_address.port, pool_size: 1,
        query_timeout: 500.milliseconds, cleanup_timeout: 30.milliseconds) do |client|
        first = client.start("SELECT 1") { fail "unexpected row" }
        server.accept do |_peer|
          result = first.await
          result.stop_reason.should eq(StopReason::Deadline)
          result.not_sent?.should be_true
          result.attempt?.should be_nil
          first.await.same?(result).should be_true
        end
        client.pool_stats.busy.should eq(0)
        client.pool_stats.idle.should eq(0)
        second = client.start("SELECT 7 AS x") { |batch| batch[0][0].should eq(7_u8) }
        server.accept do |peer|
          peer.write("0002434801029da90303555443047365727603".hexbytes)
          peer.write("0100010002ffffffff00010101780555496e74380705".hexbytes)
          peer.flush
          result = second.await
          result.succeeded?.should be_true
          result.delivered_rows.should eq(1)
        end
        client.pool_stats.busy.should eq(0)
      end
    ensure
      server.try(&.close)
    end
  end
end
