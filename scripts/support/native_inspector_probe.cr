require "../../src/crystal-click/client"

include CrystalClick

private def check(condition, message)
  raise message unless condition
end

private def dispatch(job : QueryHandle) : AttemptRef
  snapshot = job.snapshot
  until snapshot.attempt? || snapshot.terminal?
    snapshot = job.next_snapshot(after: snapshot.sequence, wait: 1.second)
  end
  snapshot.attempt? || raise "no target dispatch: #{job.await.error.try(&.class)}"
end

# Dispatch is local. The coordinator may not have registered the query yet,
# or two live samples may fall in the same progress interval. Inspector
# already limits the polling rate. Never retry diagnostic errors.
private def wait_for_live(job : QueryHandle, previous_rows : UInt64? = nil, &) : Observation
  deadline = Time.instant + 1.second
  loop do
    sample = yield
    if sample.status.running?
      return sample if previous_rows.nil? || sample.value.not_nil!.read_rows > previous_rows
    elsif !sample.status.not_observed?
      return sample
    end
    return sample if job.snapshot.terminal? || Time.instant >= deadline
  end
end

private def history(inspector, ref, terminal)
  deadline = Time.instant + 8.seconds
  loop do
    log = inspector.history(ref)
    if log.status.present? && log.value.not_nil!.any? { |row| row.event == terminal }
      return log
    end
    raise "history #{log.status} (code #{log.server_code}) waiting for #{terminal}" if Time.instant >= deadline
    sleep 250.milliseconds
  end
end

private def denied(db, inspector)
  outcome = db.query("SELECT 42") { }
  ref = outcome.attempt?.not_nil!
  profile = inspector.profile(ref)
  check(profile.history.status.denied? && profile.history.server_code == 497, "expected denied history")
  check(profile.terminal.nil? && profile.processors.value.nil?, "denied attribution")
  check(db.scalar("SELECT 7", as: UInt8) == 7, "denial affected data connection")
end

private def reuse(inspector)
  at = Time.unix(ARGV[6].to_i64)
  same = inspector.profile(ARGV[4], dispatched_at: at)
  check(same.history.status.ambiguous? && same.terminal.nil? && same.history.value.not_nil!.size == 4,
    "reused query ID attributed to a single execution")
  mixed = inspector.profile(ARGV[5], dispatched_at: at)
  check(mixed.history.value.not_nil!.size == 2 && mixed.terminal.try(&.event) == "QueryFinish",
    "foreign history escaped authenticated scope")
  check(mixed.processors.status.ambiguous? && mixed.metrics.status.ambiguous?, "foreign samples mixed")
end

private def exercise(db, inspector, mode)
  anchor = db.query("SELECT 41") { }.attempt?.not_nil!
  # Wait for lazy creation of query_log. No SDK operation flushes logs.
  history(inspector, anchor, "QueryFinish")
  supported = db.scalar("SELECT count() FROM system.settings WHERE name = 'log_query_plans'", as: UInt64) == 1
  request = db.request("SELECT sum(number + sleepEachRow(0.04)) AS crystal_click_s4_#{mode} " \
                       "FROM numbers({n:UInt64}) SETTINGS max_threads=1, max_block_size=1", params: {n: 60_u64})
  if supported
    configured = inspector.capture(request, plan: :required, processors: :required, metrics: :required)
  else
    begin
      inspector.capture(request, plan: :required)
      raise "required capture passed without support"
    rescue CaptureError
    end
    configured = inspector.capture(request, plan: :best_effort, processors: :required, metrics: :required)
  end
  negotiation = configured.capture.not_nil!
  check(negotiation.flags.log_query_plans? == supported && negotiation.gaps.has_key?(:plan) != supported, "capture mismatch")
  check(request.capture.nil?, "capture mutated request")
  values = [] of UInt64
  job = db.start(configured) { |batch| values << batch.row(0).get(0, UInt64) }
  ref = dispatch(job)
  first = wait_for_live(job) { inspector.observe(ref) }
  unless first.status.running?
    raise "first observation #{first.status}, code #{first.server_code}, local #{job.snapshot.phase}"
  end
  check(job.snapshot.delivered_rows == 0 && first.diagnostic.not_nil!.query_id != ref.query_id, "observer queued behind target")
  puts "TARGET #{ref.query_id}"
  STDOUT.flush
  check(inspector.observe(ref.query_id, dispatched_at: ref.dispatched_at - 1.hour).status.not_observed?, "stale ID matched")
  second = wait_for_live(job, first.value.not_nil!.read_rows) { inspector.observe(ref.query_id, dispatched_at: ref.dispatched_at) }
  check(second.status.running? && second.value.not_nil!.read_rows > first.value.not_nil!.read_rows, "no live progress")
  check(second.covered_nodes.size == 1 && second.value.not_nil!.elapsed > 0, "missing coordinator")
  check(inspector.profile(ref).terminal.nil?, "premature terminal history")

  plan = db.explain(configured, kind: :plan, format: :json, indexes: true)
  check(plan.status.present?, "fresh plan #{plan.status} code #{plan.server_code}")
  artifact = plan.value.not_nil!
  check(artifact.capture_omitted? && artifact.overrides.size == 2 && artifact.graph.not_nil!.source == :fresh, "fresh plan context")
  pipeline = inspector.explain(request, kind: :pipeline, format: :dot)
  check(pipeline.status.present? && pipeline.value.not_nil!.raw.includes?("digraph"), "missing DOT pipeline")
  ids = [plan.diagnostic, pipeline.diagnostic, first.diagnostic, ref].map(&.not_nil!.query_id)
  check(ids.uniq.size == 4 && !job.snapshot.terminal?, "diagnostic identity or execution overlap")
  watched = inspector.watch(ref, interval: 250.milliseconds, timeout: 9.seconds) { |_sample| }
  check(watched.try(&.value).try(&.any?(&.terminal?)), "watch did not see logged termination")
  outcome = job.await
  check(outcome.succeeded? && values == [1770_u64], "unexpected aggregate result")
  check(inspector.observe(ref).status.not_observed?, "finished target reported live")
  deadline = Time.instant + 6.seconds
  loop do
    profile = inspector.profile(ref.query_id, dispatched_at: ref.dispatched_at)
    finish = profile.terminal.not_nil!
    check(finish.event == "QueryFinish" && finish.read_rows == 60 && finish.result_rows == 1, "unexpected summary")
    check(!finish.profile_events.empty?, "missing ProfileEvents")
    check(profile.history.value.not_nil!.map(&.event) == ["QueryStart", "QueryFinish"], "unexpected event sequence")
    if supported
      check(profile.recorded_plan.status.present?, "recorded plan #{profile.recorded_plan.status} #{profile.recorded_plan.server_code}")
      graph = profile.recorded_plan.value.not_nil!.graph.not_nil!
      check(graph.source == :recorded && graph.nodes.any?(&.statistics), "missing measured plan statistics")
      measured = graph.nodes.compact_map(&.statistics).any? do |statistics|
        io = statistics["IO"]?
        io && io["InputRows"]?.try(&.as_i64?) == 60 && io["OutputRows"]?.try(&.as_i64?) == 1
      end
      check(measured, "recorded plan lost aggregate input/output")
    else
      check(profile.recorded_plan.status.unavailable? && profile.recorded_plan.value.nil?, "invented recorded plan")
    end
    if profile.processors.status.present? && profile.metrics.status.present?
      check(profile.processors.correlation_only? && profile.metrics.correlation_only?, "unsafe auxiliary attribution")
      processors = profile.processors.value.not_nil!
      check(processors.processors.any? { |p| p.elapsed_us > 0 && p.query_id == ref.query_id }, "no measured work")
      check(processors.processors.any? { |p| !p.parent_ids.empty? }, "missing processor links")
      check(profile.metrics.value.not_nil!.any? { |m| m.query_id == ref.query_id && m.event_us >= finish.start_us && m.event_us <= finish.event_us }, "wrong metric scope")
      break
    end
    if Time.instant >= deadline
      raise "processors #{profile.processors.status} #{profile.processors.server_code}, metrics #{profile.metrics.status} #{profile.metrics.server_code}"
    end
    sleep 250.milliseconds
  end

  short = inspector.explain("SELECT 1", kind: :plan, format: :json, max_bytes: 16)
  check(short.status.truncated? && short.value.not_nil!.raw.bytesize <= 16 && short.value.not_nil!.graph.nil?, "partial plan exposed")
  check(inspector.explain("SELECT 1", kind: :pipeline).status.present?, "text pipeline")
  check(inspector.explain("SELECT 1").status.present?, "text plan")
  before = db.start("SELECT * FROM system.crystal_click_absent_s4") { }.await
  check(before.failed?, "expected unresolved table")
  history(inspector, before.attempt?.not_nil!, "ExceptionBeforeStart")
  hidden = db.query("SELECT 42 SETTINGS log_queries=0") { }.attempt?.not_nil!
  failure = db.start("SELECT throwIf(number=2) FROM numbers(4) SETTINGS max_threads=1, max_block_size=1") { }.await
  check(failure.failed?, "expected server error")
  history(inspector, failure.attempt?.not_nil!, "ExceptionWhileProcessing")
  check(inspector.profile(hidden).history.status.missing?, "unlogged target attributed")
  slow = db.start("SELECT sum(number + sleepEachRow(0.02)) FROM numbers(200) SETTINGS max_block_size=1") { }
  stopping = dispatch(slow)
  check(wait_for_live(slow) { inspector.observe(stopping) }.status.running?, "missed cancellable query")
  slow.cancel
  check(slow.await.stopped?, "inspection changed cancellation")
  check(db.scalar("SELECT 7", as: UInt8) == 7, "data lease after cancellation")
end

tcp, tls_port, ca, mode = ARGV
secure = mode == "tls"
Client.open(host: secure ? "localhost" : "127.0.0.1", port: (secure ? tls_port : tcp).to_i,
  user: mode == "denied" ? "restricted" : "default", tls: secure, ca_file: secure ? ca : nil) do |db|
  db.inspector do |inspector|
    case mode
    when "denied" then denied(db, inspector)
    when "reuse"  then reuse(inspector)
    else               exercise(db, inspector, mode)
    end
  end
end
puts "PASS #{mode}"
