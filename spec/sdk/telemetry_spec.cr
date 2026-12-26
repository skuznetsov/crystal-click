require "spec"
require "../../src/crystal-click/client"

module CrystalClick
  def self.telemetry_test_outcome(phase : QueryPhase, reason : StopReason? = nil, *, attempted = true)
    operation_id = UUID.random.to_s
    attempt = if attempted
                server = Native::ServerInfo.new("private-server", 1_u64, 2_u64, 3_u64,
                  "UTC", "private-display", 4_u64)
                AttemptRef.new(operation_id, UUID.random.to_s, 2, "private-host", 9000,
                  true, "private-database", "private-user", Time.utc, server)
              end
    snapshot = QuerySnapshot.new(operation_id, 4_u64, phase, attempt, reason,
      120.milliseconds, 20.milliseconds, attempted ? 100.milliseconds : nil,
      nil, nil, nil, nil, nil, nil, 3_u64, 70_u64, false, Time::Span.zero, 2_u64)
    QueryOutcome.new(snapshot, QueryBoundary::Unknown, false, false,
      Exception.new("private SQL and password"), nil, nil, nil, nil, nil)
  end

  describe Telemetry do
    it "distinguishes delivered groups from locally rejected input on both transports" do
      meter = Telemetry.new
      batch = Batch.from_rows([{id: 1_u64}])
      Client.open(telemetry: meter) do |db|
        db.insert("invalid name", batch, ack: :sync).not_sent?.should be_true
        db.insert_columns("events", [] of Column, ack: :sync).not_sent?.should be_true
        db.insert_rows("events", [] of NamedTuple(id: UInt64), ack: :sync).not_sent?.should be_true
      end
      HTTPClient.new(telemetry: meter).insert("bad name", batch, ack: :sync).not_sent?.should be_true
      first = meter.snapshot
      first.insert_count(:native, :not_sent).should eq(3)
      first.insert_count(:http, :not_sent).should eq(1)
      first.attempts.should eq(0)
      meter.receipt(:native, InsertReceipt.new(:rejected, :sync, 10_i64, 1))
      meter.receipt(:native, InsertReceipt.new(:confirmed, :sync, 11_i64, 2))
      meter.receipt(:http, InsertReceipt.new(:unknown, :sync, 12_i64, 1))
      first.confirmed_insert_rows.should eq(0)
      meter.snapshot.confirmed_insert_rows.should eq(11)
      meter.snapshot.insert_count(:native, :rejected).should eq(1)
      meter.snapshot.insert_count(:http, :unknown).should eq(1)
    end

    it "records bounded metrics without exporting or retaining request details" do
      telemetry = Telemetry.new
      telemetry.checkout(12.milliseconds, timed_out: true, queued: 4)
      telemetry.pool_queue(3)
      telemetry.pool_queue(0)
      state = QueryExecution.new
      state.fail(Exception.new("secret SQL and credentials"))
      state.finish
      telemetry.record(state.await)
      telemetry.record(Telemetry::Kind::Insert, Telemetry::Transport::Http,
        Telemetry::Status::Succeeded, 25.milliseconds, rows: 7_u64, bytes: 42_u64,
        first_batch: 4.milliseconds, coalesced: 2_u64)
      stats = telemetry.snapshot
      stats.operations.should eq(2)
      stats.failures.should eq(1)
      stats.rows.should eq(7)
      stats.bytes.should eq(42)
      stats.coalesced.should eq(2)
      stats.first_batch_count.should eq(1)
      stats.pool_checkouts.should eq(1)
      stats.pool_timeouts.should eq(1)
      stats.pool_queue_depth.should eq(0)
      stats.pool_queue_peak.should eq(4)
      stats.count(Telemetry::Kind::Insert, Telemetry::Transport::Http,
        Telemetry::Status::Succeeded, Telemetry::Scope::Operation).should eq(1)
      stats.inspect.should_not contain("secret")
      telemetry.close
    end

    it "exports sanitized immutable spans and includes IDs only when opted in" do
      spans = Channel(Telemetry::Span).new(2)
      operation_id = UUID.random.to_s
      query_id = UUID.random.to_s
      telemetry = Telemetry.new { |span| spans.send(span) }
      telemetry.record(Telemetry::Kind::Query, Telemetry::Transport::Native,
        Telemetry::Status::Cancelled, 10.milliseconds, scope: Telemetry::Scope::Attempt,
        operation_id: operation_id, query_id: query_id, attempt_index: 1)
      span = spans.receive
      span.operation_id.should be_nil
      span.query_id.should be_nil
      span.attempt_index.should eq(1)
      span.inspect.should_not contain(query_id)
      telemetry.close

      authorized = Telemetry.new(include_query_ids: true) { |value| spans.send(value) }
      authorized.record(Telemetry::Kind::Query, Telemetry::Transport::Native,
        Telemetry::Status::Succeeded, 1.millisecond, operation_id: operation_id, query_id: query_id)
      span = spans.receive
      span.operation_id.should eq(operation_id)
      span.query_id.should eq(query_id)
      authorized.record(Telemetry::Kind::Query, Telemetry::Transport::Native,
        Telemetry::Status::Succeeded, 1.millisecond, query_id: "SELECT secret")
      spans.receive.query_id.should be_nil
      authorized.close
    end

    it "never waits for a blocked exporter and bounds pending spans" do
      started = Channel(Nil).new
      release = Channel(Nil).new
      telemetry = Telemetry.new(capacity: 1) do |_|
        started.send(nil)
        release.receive
      end
      telemetry.record(Telemetry::Kind::Query, Telemetry::Transport::Native,
        Telemetry::Status::Succeeded, 1.millisecond)
      select
      when started.receive
      when timeout(2.seconds)
        fail "exporter did not start"
      end
      2.times do
        telemetry.record(Telemetry::Kind::Query, Telemetry::Transport::Native,
          Telemetry::Status::Succeeded, 1.millisecond)
      end
      telemetry.snapshot.operations.should eq(3)
      telemetry.snapshot.export_dropped.should eq(1)
      telemetry.close
      release.send(nil)
    end

    it "contains exporter exceptions and remains usable after shutdown" do
      called = Channel(Nil).new(1)
      telemetry = Telemetry.new { |_| called.send(nil); raise "export failed" }
      telemetry.record(Telemetry::Kind::Query, Telemetry::Transport::Http,
        Telemetry::Status::Failed, 1.millisecond)
      select
      when called.receive
      when timeout(2.seconds)
        fail "exporter did not run"
      end
      deadline = Time.instant + 2.seconds
      while telemetry.snapshot.export_errors != 1 && Time.instant < deadline
        sleep 1.millisecond
      end
      telemetry.snapshot.export_errors.should eq(1)
      telemetry.close
      telemetry.close
      telemetry.record(Telemetry::Kind::Query, Telemetry::Transport::Http,
        Telemetry::Status::Succeeded, 1.millisecond)
      telemetry.snapshot.operations.should eq(2)
      telemetry.snapshot.export_dropped.should eq(1)
    end

    it "separates operation and attempt timings and never exports server details or errors" do
      spans = Channel(Telemetry::Span).new(4)
      telemetry = Telemetry.new(include_query_ids: true) { |span| spans.send(span) }
      outcome = CrystalClick.telemetry_test_outcome(QueryPhase::Failed)
      telemetry.record(outcome, kind: Telemetry::Kind::Diagnostic, first_batch: 45.milliseconds)
      operation = spans.receive
      attempt = spans.receive
      operation.scope.should eq(Telemetry::Scope::Diagnostic)
      operation.status.should eq(Telemetry::Status::Failed)
      operation.duration.should eq(120.milliseconds)
      operation.checkout_wait.should eq(20.milliseconds)
      operation.first_batch.should eq(45.milliseconds)
      operation.operation_id.should eq(outcome.operation_id)
      operation.query_id.should eq(outcome.attempt?.not_nil!.query_id)
      attempt.scope.should eq(Telemetry::Scope::Attempt)
      attempt.duration.should eq(100.milliseconds)
      attempt.first_batch.should eq(25.milliseconds)
      attempt.checkout_wait.should be_nil
      attempt.attempt_index.should eq(2)
      {operation.inspect, attempt.inspect}.each do |value|
        value.should_not contain("private")
      end
      stats = telemetry.snapshot
      stats.operations.should eq(1)
      stats.attempts.should eq(1)
      stats.diagnostics.should eq(1)
      stats.failures.should eq(1)
      stats.rows.should eq(3)
      stats.bytes.should eq(70)
      stats.total_seconds.should be_close(0.12, 0.0001)
      stats.first_batch_seconds.should be_close(0.045, 0.0001)
      stats.count(Telemetry::Kind::Diagnostic, Telemetry::Transport::Native,
        Telemetry::Status::Failed, Telemetry::Scope::Attempt).should eq(1)
      telemetry.close
    end

    it "maps cancellation, deadlines and other stops without inventing attempts" do
      telemetry = Telemetry.new
      [StopReason::Cancelled, StopReason::Deadline, StopReason::ConsumerBreak,
       StopReason::ClientClosed].each do |reason|
        telemetry.record(CrystalClick.telemetry_test_outcome(QueryPhase::Stopped, reason, attempted: false))
      end
      stats = telemetry.snapshot
      stats.operations.should eq(4)
      stats.attempts.should eq(0)
      stats.cancellations.should eq(1)
      stats.deadlines.should eq(1)
      stats.count(Telemetry::Kind::Query, Telemetry::Transport::Native,
        Telemetry::Status::Stopped, Telemetry::Scope::Operation).should eq(2)
      telemetry.close
    end

    it "maps success and omits an attempt latency that predates dispatch" do
      spans = Channel(Telemetry::Span).new(2)
      telemetry = Telemetry.new { |span| spans.send(span) }
      telemetry.record(CrystalClick.telemetry_test_outcome(QueryPhase::Succeeded),
        first_batch: 10.milliseconds)
      spans.receive.status.should eq(Telemetry::Status::Succeeded)
      attempt = spans.receive
      attempt.scope.should eq(Telemetry::Scope::Attempt)
      attempt.first_batch.should be_nil
      telemetry.close
    end

    it "detaches snapshots, saturates counters, and bounds labels and negative measurements" do
      telemetry = Telemetry.new
      telemetry.pool_queue(-2)
      telemetry.checkout(-1.millisecond, rejected: true, queued: 3)
      telemetry.pool_queue(2)
      telemetry.updates_coalesced(2_u64)
      telemetry.record(Telemetry::Kind::Query, Telemetry::Transport::Native,
        Telemetry::Status::Succeeded, -1.millisecond, first_batch: -2.milliseconds,
        rows: UInt64::MAX, bytes: UInt64::MAX)
      old = telemetry.snapshot
      telemetry.record(Telemetry::Kind::Query, Telemetry::Transport::Native,
        Telemetry::Status::Succeeded, 1.millisecond, rows: 1_u64, bytes: 1_u64)
      stats = telemetry.snapshot
      old.operations.should eq(1)
      stats.operations.should eq(2)
      stats.rows.should eq(UInt64::MAX)
      stats.bytes.should eq(UInt64::MAX)
      stats.coalesced.should eq(2)
      stats.pool_rejections.should eq(1)
      stats.pool_wait_seconds.should eq(0.0)
      stats.pool_queue_depth.should eq(2)
      stats.pool_queue_peak.should eq(3)
      stats.first_batch_seconds.should eq(0.0)
      stats.count(Telemetry::Kind::Insert, Telemetry::Transport::Native,
        Telemetry::Status::Failed, Telemetry::Scope::Attempt).should eq(0)
      telemetry.close
      expect_raises(ArgumentError) { Telemetry.new(capacity: 0) }
      expect_raises(ArgumentError) { Telemetry.new(capacity: 65_537) { |_| } }
    end

    it "isolates exporters that block their system thread" do
      started = Channel(Nil).new(1)
      finished = Channel(Nil).new(1)
      release = Atomic(Bool).new(false)
      telemetry = Telemetry.new(capacity: 1) do |_|
        started.send(nil)
        deadline = Time.instant + 3.seconds
        until release.get || Time.instant >= deadline
          Thread.sleep(1.millisecond)
        end
        finished.send(nil)
      end
      begin
        telemetry.record(Telemetry::Kind::Query, Telemetry::Transport::Native,
          Telemetry::Status::Succeeded, 1.millisecond)
        select
        when started.receive
        when timeout(2.seconds)
          fail "exporter did not start"
        end
        telemetry.record(Telemetry::Kind::Query, Telemetry::Transport::Native,
          Telemetry::Status::Succeeded, 1.millisecond)
        select
        when finished.receive
          fail "exporter blocked the query scheduler"
        else
        end
        telemetry.snapshot.operations.should eq(2)
      ensure
        telemetry.close
        release.set(true)
      end
    end

    it "continues exporting after a callback raises" do
      received = Channel(Telemetry::Span).new(1)
      calls = Atomic(Int32).new(0)
      telemetry = Telemetry.new(capacity: 2) do |span|
        raise "failure" if calls.add(1) == 0
        received.send(span)
      end
      2.times do
        telemetry.record(Telemetry::Kind::Query, Telemetry::Transport::Native,
          Telemetry::Status::Succeeded, 1.millisecond)
      end
      select
      when received.receive
      when timeout(2.seconds)
        fail "exporter did not recover"
      end
      telemetry.snapshot.export_errors.should eq(1)
      telemetry.close
    end

    it "discards queued spans on close without waiting for the active exporter" do
      started = Channel(Nil).new(1)
      release = Channel(Nil).new(1)
      telemetry = Telemetry.new(capacity: 1) do |_|
        started.send(nil)
        release.receive
      end
      begin
        telemetry.record(Telemetry::Kind::Query, Telemetry::Transport::Native,
          Telemetry::Status::Succeeded, 1.millisecond)
        select
        when started.receive
        when timeout(2.seconds)
          fail "exporter did not start"
        end
        telemetry.record(Telemetry::Kind::Query, Telemetry::Transport::Native,
          Telemetry::Status::Succeeded, 1.millisecond)
        telemetry.close
        release.send(nil)
        deadline = Time.instant + 2.seconds
        while telemetry.snapshot.export_dropped == 0 && Time.instant < deadline
          sleep 1.millisecond
        end
        telemetry.snapshot.export_dropped.should eq(1)
      ensure
        telemetry.close
        select
        when release.send(nil)
        else
        end
      end
    end

    it "normalizes invalid enum values to a fixed label set" do
      received = Channel(Telemetry::Span).new(1)
      telemetry = Telemetry.new { |span| received.send(span) }
      telemetry.record(Telemetry::Kind.new(99), Telemetry::Transport.new(99),
        Telemetry::Status.new(99), 1.millisecond, scope: Telemetry::Scope.new(99))
      span = received.receive
      span.kind.should eq(Telemetry::Kind::Query)
      span.transport.should eq(Telemetry::Transport::Native)
      span.status.should eq(Telemetry::Status::Failed)
      span.scope.should eq(Telemetry::Scope::Operation)
      telemetry.snapshot.count(span.kind, span.transport, span.status, span.scope).should eq(1)
      telemetry.close
    end
  end
end
