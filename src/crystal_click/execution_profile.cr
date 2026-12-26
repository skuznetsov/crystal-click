module CrystalClick
  # Independent evidence for one coordinator attempt. Check each diagnostic
  # status before reading its value. Auxiliary counters are correlated by
  # ID and time and can be missing even when the query finished.
  record ExecutionProfile, history : History, recorded_plan : Diagnostic(PlanArtifact),
    processors : Diagnostic(ProcessorProfile), metrics : Diagnostic(Array(MetricSample)) do
    # Return a terminal event only for unambiguous history. A start alone,
    # missing logs or contradictory timestamps leave the outcome unknown.
    def terminal : HistoryEvent?
      history.value.try(&.find(&.terminal?)) if history.status.present?
    end

    # Render only the history status. Omit plan text, IDs and account data.
    def inspect(io : IO) : Nil
      io << "CrystalClick::ExecutionProfile(" << history.status << ")"
    end
  end

  class Inspector
    private record Recorded, node : String, artifact : String
    private record Collision, conflicts : UInt64
    # ClickHouse stamps processor rows during teardown, after QueryFinish.
    # Apply the same bounded allowance to the ID collision check.
    private PROCESSOR_GRACE_US = 1_000_000_i64
    private SAMPLE_LIMIT       =          4096
    private PLAN_LIMIT         =     1_048_576

    # Re-read only existing evidence. No application SQL is obtained from logs.
    def profile(ref : AttemptRef | String, *, dispatched_at : Time? = nil) : ExecutionProfile
      subject = target(ref, dispatched_at)
      deadline = Time.instant + @timeout
      history = history_for(subject, deadline)
      event = history.value.try(&.find(&.terminal?)) if history.status.present?
      status = history.status.present? ? DiagnosticStatus::Missing : history.status
      plan = Diagnostic(PlanArtifact).new(:recorded_plan, status, @scope, subject.id)
      processors = Diagnostic(ProcessorProfile).new(:processors_profile_log, status, @scope, subject.id)
      metrics = Diagnostic(Array(MetricSample)).new(:query_metric_log, status, @scope, subject.id)
      if event
        server = history.diagnostic.not_nil!.server
        plan = recorded_plan(subject, event, deadline, server)
        guard = check_attribution(subject, event, deadline, server)
        if guard.status.present?
          processors = processor_samples(subject.id, event, deadline, server)
          metrics = metric_samples(subject.id, event, deadline, server)
        else
          processors = Diagnostic(ProcessorProfile).new(:processors_profile_log, guard.status, @scope, subject.id,
            guard.diagnostic, server_code: guard.server_code)
          metrics = Diagnostic(Array(MetricSample)).new(:query_metric_log, guard.status, @scope, subject.id,
            guard.diagnostic, server_code: guard.server_code)
        end
      end
      ExecutionProfile.new(history, plan, processors, metrics)
    end

    private def recorded_plan(subject, event, deadline, server) : Diagnostic(PlanArtifact)
      status = plan_column(subject.id, deadline, server)
      return Diagnostic(PlanArtifact).new(:recorded_plan, status, @scope, subject.id) unless status.present?
      params = {qid: subject.id, start: event.start_us, finish: event.event_us, event: event.event}
      request = QueryRequest.new(<<-SQL, params)
        SELECT CAST(hostname AS String) AS node, substring(toJSONString(query_plan), 1, #{PLAN_LIMIT + 1}) AS artifact
        FROM system.query_log WHERE query_id = {qid:String} AND hostname = FQDN() AND #{OWNER}
          AND query_start_time_microseconds = fromUnixTimestamp64Micro({start:Int64})
          AND event_time_microseconds = fromUnixTimestamp64Micro({finish:Int64})
          AND toString(type) = {event:String} LIMIT 2
        SQL
      result = fetch(:recorded_plan, request, Recorded, 2, subject.id, deadline, server)
      return result.project(PlanArtifact) unless result.status.present?
      rows = result.value.not_nil!
      return result.project(PlanArtifact, :ambiguous) if rows.size != 1 || rows.first.node != event.node
      raw = rows.first.artifact
      return result.project(PlanArtifact, :missing) if raw.empty? || raw == "{}" || raw == "null"
      truncated = raw.bytesize > PLAN_LIMIT
      artifact = PlanArtifact.new(:recorded, :json, truncated ? raw.byte_slice(0, PLAN_LIMIT) : raw, truncated)
      result.project(PlanArtifact, artifact.status, artifact, event.node)
    end

    # Neither auxiliary log carries the authenticated user. Require a unique
    # visible coordinator terminal first. Reject other visible attempts whose
    # timestamps overlap, without selecting any other user's data.
    private def check_attribution(subject, event, deadline, server)
      request = QueryRequest.new(<<-SQL, {qid: subject.id, start: event.start_us, finish: event.event_us + PROCESSOR_GRACE_US})
        SELECT count() AS conflicts FROM system.query_log
        WHERE query_id = {qid:String} AND hostname = FQDN()
          AND event_time_microseconds >= fromUnixTimestamp64Micro({start:Int64})
          AND query_start_time_microseconds <= fromUnixTimestamp64Micro({finish:Int64})
          AND NOT (#{OWNER} AND query_start_time_microseconds = fromUnixTimestamp64Micro({start:Int64}))
        SQL
      result = fetch(:attribution, request, Collision, 1, subject.id, deadline, server)
      if result.status.present? && result.value.not_nil!.first.conflicts > 0
        return result.project(Array(Collision), :ambiguous)
      end
      result
    end

    private def processor_samples(id, event, deadline, server) : Diagnostic(ProcessorProfile)
      request = ProcessorProfile.processor_request(id, event.start_us, event.event_us + PROCESSOR_GRACE_US + 1, SAMPLE_LIMIT.to_u64 + 1)
      result = fetch(:processors_profile_log, request, ProcessorSample, SAMPLE_LIMIT + 1, id, deadline, server)
      return result.project(ProcessorProfile) unless result.status.present?
      rows = result.value.not_nil!
      return result.project(ProcessorProfile, :ambiguous) unless rows.all? { |row| row.node == event.node && row.query_id == id }
      # Multiple teardown timestamps may belong to distinct uses of an ID.
      return result.project(ProcessorProfile, :ambiguous) unless rows.all? { |row| row.event_us == rows.first.event_us }
      truncated = rows.size > SAMPLE_LIMIT
      rows.pop if truncated
      begin
        profile = ProcessorProfile.new(rows)
      rescue ArgumentError
        return result.project(ProcessorProfile, :truncated)
      end
      status = if truncated
                 DiagnosticStatus::Truncated
               elsif profile.duplicates.empty?
                 DiagnosticStatus::Present
               else
                 DiagnosticStatus::Ambiguous
               end
      result.project(ProcessorProfile, status, profile, event.node)
    end

    private def metric_samples(id, event, deadline, server) : Diagnostic(Array(MetricSample))
      request = ProcessorProfile.metric_request(id, event.start_us, event.event_us + 1, SAMPLE_LIMIT.to_u64 + 1)
      result = fetch(:query_metric_log, request, MetricSample, SAMPLE_LIMIT + 1, id, deadline, server)
      return result unless result.status.present?
      rows = result.value.not_nil!
      return result.project(Array(MetricSample), :ambiguous) unless rows.all? { |row| row.node == event.node && row.query_id == id }
      truncated = rows.size > SAMPLE_LIMIT
      rows.pop if truncated
      status = truncated ? DiagnosticStatus::Truncated : DiagnosticStatus::Present
      result.project(Array(MetricSample), status, rows, event.node)
    end
  end
end
