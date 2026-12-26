require "../../src/crystal-click/client"

include CrystalClick

private record RouteMarker, id : UInt64

def check(value, message)
  raise message unless value
end

def routed(first, second)
  [Endpoint.new("127.0.0.1", first), Endpoint.new("127.0.0.1", second)]
end

def check_routes(first, second, refused, telemetry)
  endpoints = routed(first, second)
  Client.open(endpoints: endpoints, pool_size: 2, telemetry: telemetry) do |db|
    endpoints.clear
    4.times do |i|
      expected = i.even? ? first : second
      value = 0_u64
      outcome = db.query_rows("SELECT id FROM route_marker") { |row| value = row.get(0, UInt64) }
      attempt = outcome.attempt?.not_nil!
      check(value == (i.even? ? 1 : 2) && attempt.port == expected && attempt.direct, "wrong replica")
      check(outcome.reused? == (i >= 2), "reuse on matching replica")
      db.inspector(attempt) do |observer|
        plan = observer.explain("SELECT id FROM route_marker")
        check(plan.status.present? && plan.diagnostic.try(&.port) == expected, "inspector scope")
      end
      begin
        db.inspector(attempt.copy_with(port: refused))
        raise "accepted foreign endpoint"
      rescue ArgumentError
      end
    end
    columns = [] of UInt64
    from_columns = db.query_columns("SELECT id FROM route_marker") do |batch|
      columns << batch["id"][0].as(UInt64)
    end
    records = [] of RouteMarker
    from_records = db.query("SELECT id FROM route_marker", as: RouteMarker) { |row| records << row }
    check(columns == [1_u64] && from_columns.attempt?.try(&.port) == first, "routed columns")
    check(records == [RouteMarker.new(2_u64)] && from_records.attempt?.try(&.port) == second, "routed records")
    check(from_columns.reused? && from_records.reused?, "routed mapping lost its lease")
    check(db.pool_stats.idle == 2, "two idle routes")
    entered = Channel(Nil).new(2)
    release = Channel(Nil).new
    active = Array.new(2) do
      db.start("SELECT id FROM route_marker") do
        entered.send(nil)
        release.receive?
      end
    end
    2.times { entered.receive }
    check(db.pool_stats.busy == 2 && db.pool_stats.idle == 0, "concurrent limit")
    queued = db.start("SELECT id FROM route_marker") { }
    until db.pool_stats.waiting == 1 || queued.snapshot.terminal?
      Fiber.yield
    end
    check(db.pool_stats.waiting == 1 && queued.snapshot.attempt?.nil?, "queued attempt")
    release.close
    active.each { |h| check(h.await.succeeded?, "parallel query") }
    check(queued.await.succeeded?, "queue recovery")
    check(queued.next_snapshot(after: 0_u64, wait: Time::Span.zero).skipped > 0, "coalescing")
    check(db.pool_stats.busy == 0 && db.pool_stats.idle == 2, "pool release")
  end
  Client.open(endpoints: routed(refused, second), connect_timeout: 1.second, routing: :ordered) do |db|
    outcome = db.query("SELECT id FROM route_marker") { |b| check(b[0][0] == 2, "fallback result") }
    check(outcome.attempt?.try(&.port) == second && db.pool_stats.failovers == 1, "pre-dispatch route")
    db.session do |s|
      2.times { check(s.scalar("SELECT id FROM route_marker", as: UInt64) == 2, "pinned fallback") }
    end
  end
  Client.open(endpoints: routed(refused, second), connect_timeout: 500.milliseconds, failover: false) do |db|
    result = db.start("SELECT 1") { raise "fallback" }.await
    check(result.not_sent? && result.failed? && db.pool_stats.failovers == 0, "failover disabled")
  end
  Client.open(endpoints: routed(first, second), user: "s6_missing") do |db|
    result = db.start("SELECT 1") { raise "login unexpectedly succeeded" }.await
    check(result.not_sent? && result.error.is_a?(ServerError) && db.pool_stats.failovers == 0, "auth retry")
  end
end

def check_session(first, second, telemetry)
  Client.open(endpoints: routed(first, second), routing: :ordered, telemetry: telemetry) do |db|
    db.session do |s|
      check(s.set(:max_threads, 2).succeeded?, "SET")
      check(s.scalar("SELECT toUInt64(getSetting('max_threads'))", as: UInt64) == 2, "session setting")
      batch = Batch.from_rows([{id: 17_u64}])
      check(s.create_temporary_table("s6_local", batch.schema).succeeded?, "CREATE temporary")
      check(s.insert("s6_local", batch, ack: :sync).confirmed?, "temporary insert")
      receipt = s.insert_rows("s6_local", [{id: 19_u64}], ack: :sync)
      check(receipt.confirmed? && receipt.query_id == receipt.attempt?.try(&.query_id), "receipt")
      request = db.request("SELECT id FROM s6_local WHERE id > {n:UInt64}", params: {n: 18_u64})
      check(s.scalar(request, as: UInt64) == 19, "parameters preserve session")
      ids = [] of UInt64
      rows = s.query_rows("SELECT id FROM s6_local ORDER BY id") { |row| ids << row.get(0, UInt64) }
      check(ids == [17_u64, 19_u64] && rows.reused?, "session rows")
      result = s.query("SELECT id FROM route_marker") { |b| check(b[0][0] == 1, "session route") }
      check(result.reused?, "session reconnected")
      begin
        s.query("SELECT id FROM s6_missing_table") { }
        raise "expected exception"
      rescue ex : QueryError
        check(ex.outcome.error.is_a?(ServerError), "server failure")
      end
      begin
        s.query("SELECT 1") { raise "reconnected" }
        raise "missing lost-session error"
      rescue ex : QueryError
        check(ex.outcome.error.is_a?(SessionLostError) && ex.outcome.not_sent?, "lost session")
      end
    end
    check(db.pool_stats.idle == 0 && db.pool_stats.busy == 0, "discard pinned socket")
    check(db.scalar("SELECT toUInt64(getSetting('max_threads'))", as: UInt64) == 4, "leaked setting")
    check(db.scalar("SELECT count() FROM system.tables WHERE name = 's6_local' AND is_temporary", as: UInt64) == 0,
      "leaked temporary table")
  end
end

def check_cloud(tls, https, ca, telemetry)
  service = Cloud.new(host: "localhost", native_port: tls, https_port: https, ca_file: ca, telemetry: telemetry)
  service.native(pool_size: 2) do |db|
    outcome = db.query("SELECT id FROM route_marker") { |b| check(b[0][0] == 1, "Cloud route") }
    ref = outcome.attempt?.not_nil!
    check(ref.tls && !ref.direct, "service endpoint identity")
    begin
      db.inspector(ref)
      raise "claimed physical node affinity"
    rescue ArgumentError
    end
  end
  check(service.https.query("SELECT id FROM route_marker") { |b| check(b[0][0] == 1, "HTTPS route") }.rows == 1, "HTTPS")
  Cloud.new(host: "localhost", native_port: tls, https_port: https).tap do |untrusted|
    untrusted.native do |db|
      outcome = db.start("SELECT 1") { raise "untrusted" }.await
      check(outcome.not_sent? && outcome.error.is_a?(TLSError), "untrusted service Native")
    end
    begin
      untrusted.https.query("SELECT 1") { }
      raise "untrusted HTTPS"
    rescue ex : HTTPError
      check(!ex.dispatched, "HTTPS handshake after dispatch")
    end
  end
  targets = [Endpoint.new("127.0.0.1", tls), Endpoint.new("localhost", tls)]
  Client.open(endpoints: targets, tls: true, ca_file: ca, routing: :ordered) do |db|
    outcome = db.start("SELECT 1") { raise "TLS fallback" }.await
    check(outcome.not_sent? && outcome.error.is_a?(TLSError) && db.pool_stats.failovers == 0, "hostname fallback")
  end
end

def check_fault(proxy, second)
  telemetry = Telemetry.new
  Client.open(endpoints: routed(proxy, second), routing: :ordered, telemetry: telemetry) do |db|
    receipt = db.insert_rows("s5_fault_after", [{s5_fault_value: 61_u64}], ack: :sync)
    check(receipt.unknown? && receipt.attempt?.try(&.port) == proxy, "uncertain routed INSERT")
    check(db.pool_stats.failovers == 0 && db.pool_stats.idle == 0, "routed INSERT retry")
    check(telemetry.snapshot.insert_count(:native, :unknown) == 1 && telemetry.snapshot.confirmed_insert_rows == 0,
      "unknown receipt metrics")
    puts receipt.query_id.not_nil!
  end
end

if ARGV[0] == "fault"
  check_fault(ARGV[1].to_i, ARGV[2].to_i)
else
  first, second, refused, tls, https = ARGV[1..5].map(&.to_i)
  gate = Channel(Nil).new
  telemetry = Telemetry.new(capacity: 1) do |span|
    gate.receive?
    raise "export unavailable"
  end
  begin
    check_routes(first, second, refused, telemetry)
    check_session(first, second, telemetry)
    check_cloud(tls, https, ARGV[6], telemetry)
    metrics = telemetry.snapshot
    check(metrics.diagnostics == 4 && metrics.coalesced > 0 && metrics.pool_queue_peak > 0, "observability")
    check(metrics.export_dropped > 0 && metrics.first_batch_count > 0 && metrics.attempts > 0, "export isolation")
    check(metrics.count(:insert, :native, :succeeded, :operation) == 2, "insert metrics")
    check(metrics.insert_count(:native, :confirmed) == 2 && metrics.confirmed_insert_rows == 2, "confirmed receipt metrics")
    check(metrics.count(:query, :http, :succeeded, :operation) == 1, "HTTP metrics")
    gate.close
    deadline = Time.instant
    while telemetry.snapshot.export_errors == 0 && deadline.elapsed < 2.seconds
      sleep 1.millisecond
    end
    check(telemetry.snapshot.export_errors > 0, "export failure accounting")
    puts "PASS dual replicas, queue, affinity, session, TLS/HTTPS, telemetry"
  ensure
    gate.close unless gate.closed?
    telemetry.close
  end
end
