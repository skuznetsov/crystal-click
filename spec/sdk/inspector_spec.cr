require "spec"
require "../../src/crystal-click/client"

module CrystalClick
  describe Inspector do
    it "requires scope before lookup and refuses foreign attempts without connecting" do
      db = Client.new(host: "127.0.0.1", port: 1)
      db.inspector do |inspector|
        inspector.observe("unscoped").status.ambiguous?.should be_true
        inspector.profile("unscoped").history.status.ambiguous?.should be_true
        server = Native::ServerInfo.new("ClickHouse", 26_u64, 9_u64, 54459_u64, "UTC", "node", 1_u64)
        other = AttemptRef.new("op", "id", 1, "127.0.0.1", 1, false, "default", "other", Time.utc, server)
        inspector.observe(other).status.ambiguous?.should be_true
        inspector.profile(other).history.status.ambiguous?.should be_true
        inspector.observe("known", dispatched_at: Time.utc).status.unavailable?.should be_true
      end
      db.close
    end

    it "rejects unsupported planning before dispatch without scanning string literals as SQL" do
      db = Client.new(host: "127.0.0.1", port: 1)
      expect_raises(ArgumentError) { db.explain("SELECT 1", kind: :analyze) }
      expect_raises(ArgumentError) { db.explain("SELECT 1", kind: :pipeline, format: :json) }
      expect_raises(ArgumentError) { db.explain("SELECT 1; SELECT 2") }
      expect_raises(ArgumentError) { db.explain("SELECT 1 INTO /* gap */ OUTFILE '/tmp/example'") }
      expect_raises(ArgumentError) { db.explain("SELECT * FROM session_table", requires_session: true) }
      q = db.request("SELECT '; OUTFILE' AS x, {v:String} /* ; */", params: {v: "secret"})
      result = db.explain(q, kind: :plan, format: :json)
      result.status.unavailable?.should be_true
      result.inspect.should_not contain("secret")
      db.close
    end

    it "keeps missing estimates and evidence age separate from local delivery" do
      sample = LiveQuery.new("node", 1_i64, 1.5, 100_u64, 1024_u64, 0_u64,
        0_u64, 0_u64, 1024_i64, 2048_i64, 0_u8)
      sample.estimated_rows.should be_nil
      sample.copy_with(total_rows_approx: 50_u64).estimated_rows.should eq(50)
      scope = InspectionScope.new("endpoint", 9000, false, "default", "user")
      result = Observation.new(:processes, :running, scope, "qid", value: sample, node: sample.node)
      result.age.should be >= Time::Span.zero
      result.covered_nodes.should eq(["node"])
      result.missing_nodes.should be_nil
      result.partial?.should be_true
      result.correlation_only?.should be_false
      result.inspect.should_not contain("qid")
    end

    it "retains distinct terminal phases and refuses conflicting history" do
      start = HistoryEvent.new("coordinator", "QueryStart", 12_i64, 12_i64,
        0_u64, 0_u64, 0_u64, 0_u64, 0_u64, 0_u64, 0_u64, 0_u64, 0, [] of Tuple(String, UInt64))
      start.terminal?.should be_false
      finish = start.copy_with(event: "QueryFinish", event_us: 17_i64)
      before = start.copy_with(event: "ExceptionBeforeStart")
      during = finish.copy_with(event: "ExceptionWhileProcessing")
      before.terminal?.should be_true
      during.terminal?.should be_true
      HistoryEvent.classify([before]).present?.should be_true
      HistoryEvent.classify([start, during]).present?.should be_true
      HistoryEvent.classify([start, finish]).present?.should be_true
      HistoryEvent.classify([] of HistoryEvent).missing?.should be_true
      [start, finish, during, finish.copy_with(node: "other"), finish.copy_with(start_us: 13_i64)].each do |extra|
        HistoryEvent.classify([start, finish, extra]).ambiguous?.should be_true
      end
      HistoryEvent.classify([start, finish.copy_with(node: "other")]).ambiguous?.should be_true
      HistoryEvent.classify([start, finish.copy_with(start_us: 13_i64)]).ambiguous?.should be_true
    end

    it "matches phase order by event time, preserving conflicting evidence in either input order" do
      start = HistoryEvent.new("private-node", "QueryStart", 12_i64, 20_i64,
        0_u64, 0_u64, 0_u64, 0_u64, 0_u64, 0_u64, 0_u64, 0_u64, 0, [] of Tuple(String, UInt64))
      finish = start.copy_with(event: "QueryFinish", event_us: 25_i64)
      before = start.copy_with(event: "ExceptionBeforeStart", event_us: 26_i64)
      scope = InspectionScope.new("private-host", 9000, false, "private-db", "private-user")
      [finish, before, start].each { |row| HistoryEvent.classify([row]).present?.should be_true }
      [finish, finish.copy_with(event_us: 20_i64), finish.copy_with(event: "ExceptionWhileProcessing")].each do |row|
        HistoryEvent.classify([start, row]).present?.should be_true
        HistoryEvent.classify([row, start]).present?.should be_true
      end
      [before, finish.copy_with(event_us: 15_i64), finish.copy_with(event: "ExceptionWhileProcessing", event_us: 15_i64),
       finish.copy_with(event: "Unknown"), finish.copy_with(event_us: 11_i64)].each do |row|
        [[start, row], [row, start]].each do |events|
          status = HistoryEvent.classify(events)
          status.ambiguous?.should be_true
          history = History.new(:query_log, status, scope, "private-id", value: events)
          profile = ExecutionProfile.new(history, Diagnostic(PlanArtifact).new(:recorded_plan, status, scope),
            Diagnostic(ProcessorProfile).new(:processors_profile_log, status, scope),
            Diagnostic(Array(MetricSample)).new(:query_metric_log, status, scope))
          profile.history.value.should eq(events)
          profile.terminal.should be_nil
          profile.inspect.should eq("CrystalClick::ExecutionProfile(Ambiguous)")
        end
      end
    end

    it "keeps diagnostic endpoint and target data out of inspection output" do
      Client.open(host: "private-host", database: "private-db", user: "private-user") do |client|
        client.inspector do |inspector|
          inspector.inspect.should eq("CrystalClick::Inspector")
          inspector.scope.inspect.should eq("CrystalClick::InspectionScope(tls=false)")
          capture = Capture.new(inspector.scope, nil, Native::DiagnosticSettings::LogQueries,
            {:metrics => DiagnosticStatus::Denied})
          capture.inspect.should eq("CrystalClick::Capture(LogQueries)")
        end
      end
    end

    it "does not reuse a capture on a different server, endpoint or user" do
      scope = InspectionScope.new("host", 9000, false, "db", "user")
      server = Native::ServerInfo.new("ClickHouse", 26_u64, 11_u64, 54459_u64, "UTC", "a", 1_u64)
      ref = AttemptRef.new("op", "qid", 1, "host", 9000, false, "db", "user", Time.utc, server)
      flags = Native::DiagnosticSettings::LogQueries | Native::DiagnosticSettings::LogQueryPlans
      capture = Capture.new(scope, server, flags, {} of Symbol => DiagnosticStatus)
      capture.for_dispatch(ref).should eq(flags)
      [ref.copy_with(user: "other"), ref.copy_with(port: 9440), ref.copy_with(database: "other"),
       ref.copy_with(server: server.copy_with(minor: 9_u64)), ref.copy_with(server: server.copy_with(display_name: "b"))].each do |other|
        expect_raises(CaptureError) { capture.for_dispatch(other) }
      end
      capture.settings.clear
      capture.settings.should eq([{"log_queries", "1"}, {"log_query_plans", "1"}])
    end

    it "distinguishes required preflight, declared gaps and conflicting settings" do
      Client.open(host: "127.0.0.1", port: 1) do |db|
        db.inspector do |inspector|
          request = db.request("SELECT {x:String}", params: {x: "private"})
          expect_raises(CaptureError) { inspector.capture(request, plan: :required) }
          copy = inspector.capture(request, plan: :best_effort)
          request.capture.should be_nil
          copy.parameters.should eq(request.parameters)
          copy.capture.not_nil!.settings.should be_empty
          copy.capture.not_nil!.gaps[:plan].unavailable?.should be_true
          expect_raises(ArgumentError) { inspector.capture("SELECT 1 SETTINGS log_queries=0", plan: :required) }
          expect_raises(ArgumentError) { inspector.explain("SELECT 1 SETTINGS use_query_condition_cache=1", indexes: true) }
          expect_raises(ArgumentError) { inspector.explain(request, kind: :pipeline, indexes: true) }
          expect_raises(ArgumentError) { inspector.explain(request, max_bytes: 0) }
        end
      end
    end

    it "bounds failed diagnostics against a silent peer without a successful observation" do
      server = TCPServer.new("127.0.0.1", 0)
      begin
        Client.open(host: "127.0.0.1", port: server.local_address.port) do |db|
          db.inspector(timeout: 100.milliseconds) do |inspector|
            started = Time.instant
            result = inspector.observe("silent", dispatched_at: Time.utc)
            result.status.timed_out?.should be_true
            result.value.should be_nil
            (Time.instant - started).should be < 2.seconds
          end
        end
      ensure
        server.close
      end
    end

    it "interrupts a watch in a blocked diagnostic without yielding a late sample" do
      server = TCPServer.new("127.0.0.1", 0)
      begin
        Client.open(host: "127.0.0.1", port: server.local_address.port) do |db|
          db.inspector do |inspector|
            stop = Channel(Nil).new
            ended = Channel(Bool).new
            spawn do
              called = false
              log = inspector.watch("waiting", dispatched_at: Time.utc, cancel: stop) { called = true }
              ended.send(!called && log.nil?)
            end
            server.accept do |peer|
              peer.read_timeout = 1.second
              peer.read_byte.should_not be_nil
              stop.close
              select
              when result = ended.receive then result.should be_true
              when timeout(1.second) then fail "diagnostic did not stop"
              end
            end
          end
        end
      ensure
        server.close
      end
    end

    it "keeps raw-only, incomplete and recorded artifacts distinct and redacted" do
      raw = %({"sensitive":"literal"})
      newer = PlanArtifact.new(:recorded, :json, %({"Version":4294967296}), false)
      newer.status.raw_only?.should be_true
      unknown = PlanArtifact.new(:plan, :json, raw, false)
      unknown.status.raw_only?.should be_true
      unknown.raw.should eq(raw)
      unknown.inspect.should_not contain("literal")
      partial = PlanArtifact.new(:recorded, :json, raw, true)
      partial.status.truncated?.should be_true
      partial.graph.should be_nil
      dot = PlanArtifact.new(:pipeline, :dot, "digraph {a -> b}", false)
      dot.status.present?.should be_true
      dot.graph.should be_nil
    end
  end
end
