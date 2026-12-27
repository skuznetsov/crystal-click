module CrystalClick
  # A point-in-time coordinator snapshot. Never add successive samples.
  record LiveQuery, node : String, observed_us : Int64, elapsed : Float64,
    read_rows : UInt64, read_bytes : UInt64, total_rows_approx : UInt64,
    written_rows : UInt64, written_bytes : UInt64, memory_usage : Int64,
    peak_memory_usage : Int64, is_cancelled : UInt8 do
    # Estimated total work, or nil while ClickHouse reports zero (unknown).
    # An estimate can change between samples and is not a delivery count.
    def estimated_rows : UInt64?
      total_rows_approx unless total_rows_approx.zero?
    end
  end

  # One local query-log entry. Times are Unix microseconds. The start time
  # groups events for a single coordinator. Counters belong to this event,
  # so do not add start and terminal samples from the same execution.
  record HistoryEvent, node : String, event : String, start_us : Int64, event_us : Int64,
    duration_ms : UInt64, read_rows : UInt64, read_bytes : UInt64, written_rows : UInt64,
    written_bytes : UInt64, result_rows : UInt64, result_bytes : UInt64, memory_usage : UInt64,
    exception_code : Int32, profile_events : Array(Tuple(String, UInt64)) do
    # True for a finish or an exception. Inspect the phase and exception
    # code before treating any terminal record as successful.
    def terminal? : Bool
      event.in?("QueryFinish", "ExceptionBeforeStart", "ExceptionWhileProcessing")
    end

    # Accept a lone start or terminal, or a start followed by one finish or
    # processing error. Compare timestamps independently of input order.
    # Tied microseconds are legal. A pre-start failure cannot have a start.
    # Return Ambiguous on conflict without sorting or discarding evidence.
    def self.classify(events : Array(HistoryEvent)) : DiagnosticStatus
      return DiagnosticStatus::Missing if events.empty?
      first = events.first
      start_us = nil.as(Int64?)
      terminal = nil.as(HistoryEvent?)
      events.each do |row|
        return DiagnosticStatus::Ambiguous if row.node != first.node || row.start_us != first.start_us || row.event_us < row.start_us
        if row.event == "QueryStart" && !start_us
          start_us = row.event_us
        elsif row.terminal? && !terminal
          terminal = row
        else
          return DiagnosticStatus::Ambiguous
        end
      end
      if start_us && terminal && (terminal.event == "ExceptionBeforeStart" || terminal.event_us < start_us)
        return DiagnosticStatus::Ambiguous
      end
      DiagnosticStatus::Present
    end
  end

  # One scoped processes lookup. Absence is inconclusive for short queries.
  alias Observation = Diagnostic(LiveQuery)

  # Query-log entries with their attribution status. Ambiguous entries are
  # retained for diagnosis and cannot establish a terminal outcome.
  alias History = Diagnostic(Array(HistoryEvent))

  # A separate connection for live observations, plans and historical evidence.
  # Create it with `Client#inspector`. For routed queries, pass the original
  # `AttemptRef` so diagnostics reach the same direct endpoint. Every probe
  # has its own budget and query ID. Missing evidence is inconclusive.
  class Inspector
    # The dispatch window matches query *starts*, including for long queries.
    private SKEW_US  = 10_000_000_i64
    private MIN_POLL = 200.milliseconds
    private OWNER    = "user = currentUser() AND initial_user = currentUser() AND is_initial_query = 1 " \
                       "AND initial_query_id = query_id AND current_database = currentDatabase()"
    private WINDOW = "query_id = {qid:String} AND hostname = FQDN() AND " \
                     "query_start_time_microseconds BETWEEN fromUnixTimestamp64Micro({lo:Int64}) " \
                     "AND fromUnixTimestamp64Micro({hi:Int64})"
    private record Target, id : String, time : Time?, server : Native::ServerInfo? do
      def params
        us = (time.not_nil!.to_unix_ns // 1000).to_i64
        {qid: id, lo: us - SKEW_US, hi: us + SKEW_US}
      end
    end

    # Endpoint, TLS, database and user used to match the target.
    getter scope : InspectionScope
    @closed = Channel(Nil).new
    @poll_lock = Mutex.new
    @next_poll = Time.instant

    # :nodoc:
    def initialize(@db : Client, @scope, @timeout : Time::Span)
    end

    # Stop watches and close the diagnostic connection. Data queries keep running.
    def close : Nil
      @closed.close
      @db.close
    end

    # Return a label without exposing the endpoint, account or query ID.
    def inspect(io : IO) : Nil
      io << "CrystalClick::Inspector"
    end

    private def target(ref : AttemptRef | String, dispatched_at : Time?) : Target
      if ref.is_a?(AttemptRef)
        valid = @scope.matches?(ref) && (!dispatched_at || dispatched_at == ref.dispatched_at)
        Target.new(ref.query_id, valid ? ref.dispatched_at : nil, ref.server)
      else
        Target.new(ref, dispatched_at, nil)
      end
    end

    private def fetch(source : Symbol, request : QueryRequest, type : T.class, limit : Int32,
                      id : String?, deadline, server : Native::ServerInfo? = nil,
                      cancel : Channel(Nil)? = nil) : Diagnostic(Array(T)) forall T
      budget = Math.min(deadline - Time.instant, @timeout)
      if budget <= Time::Span.zero
        return Diagnostic(Array(T)).new(source, :timed_out, @scope, id)
      end
      rows, outcome = @db.diagnostic_rows(request, type, limit, budget, cancel)
      diagnostic = outcome.attempt?
      if server && diagnostic.try(&.server) != server
        return Diagnostic(Array(T)).new(source, :ambiguous, @scope, id, diagnostic)
      end
      Diagnostic(Array(T)).new(source, rows.empty? ? DiagnosticStatus::Missing : DiagnosticStatus::Present,
        @scope, id, diagnostic, rows)
    rescue ex : QueryError
      failure = ex.outcome
      Diagnostic(Array(T)).new(source, DiagnosticStatus.failure(failure), @scope, id, failure.attempt?,
        server_code: failure.error.as?(ServerError).try(&.code))
    end

    # Read one sample from `system.processes`. Prefer a dispatched attempt.
    # For a raw query ID supply `dispatched_at` to disambiguate reused IDs.
    # Inspect the status before reading the value. Absence cannot prove success.
    def observe(ref : AttemptRef | String, *, dispatched_at : Time? = nil) : Observation
      observe_target(target(ref, dispatched_at), Time.instant + @timeout)
    end

    private def observe_target(subject : Target, deadline, cancel : Channel(Nil)? = nil) : Observation
      unless subject.time && 1 <= subject.id.bytesize <= 1024
        return Observation.new(:processes, :ambiguous, @scope, subject.id)
      end
      # Reserve a start time under the lock. No I/O or callbacks under it.
      delay = @poll_lock.synchronize do
        now = Time.instant
        slot = Math.max(@next_poll, now)
        return Observation.new(:processes, :timed_out, @scope, subject.id) if slot >= deadline
        @next_poll = slot + MIN_POLL
        slot - now
      end
      stop = cancel || @closed
      select
      when stop.receive?
        return Observation.new(:processes, :unavailable, @scope, subject.id)
      when @closed.receive?
        return Observation.new(:processes, :unavailable, @scope, subject.id)
      when timeout(delay)
      end
      request = QueryRequest.new(<<-SQL, subject.params)
        SELECT FQDN() AS node, toUnixTimestamp64Micro(now64(6)) AS observed_us,
               elapsed, read_rows, read_bytes, total_rows_approx, written_rows, written_bytes,
               memory_usage, peak_memory_usage, is_cancelled
        FROM system.processes WHERE query_id = {qid:String} AND #{OWNER}
          AND observed_us - toInt64(elapsed * 1000000) BETWEEN {lo:Int64} AND {hi:Int64}
        LIMIT 2
        SQL
      reply = fetch(:processes, request, LiveQuery, 2, subject.id, deadline, subject.server, cancel)
      return reply.project(LiveQuery, :not_observed) if reply.status.missing?
      return reply.project(LiveQuery) unless rows = reply.value
      return reply.project(LiveQuery, :ambiguous) unless rows.size == 1
      row = rows.first
      status = row.is_cancelled.zero? ? DiagnosticStatus::Running : DiagnosticStatus::Cancelling
      reply.project(LiveQuery, status, row, row.node)
    end

    # Fetch bounded `system.query_log` events for one coordinator and start
    # window. Supply `dispatched_at` with a raw ID. Logging can be delayed,
    # disabled or sampled. This method never flushes the server logs.
    def history(ref : AttemptRef | String, *, dispatched_at : Time? = nil) : History
      history_for(target(ref, dispatched_at), Time.instant + @timeout)
    end

    private def history_for(subject : Target, deadline, cancel : Channel(Nil)? = nil) : History
      unless subject.time && 1 <= subject.id.bytesize <= 1024
        return History.new(:query_log, :ambiguous, @scope, subject.id)
      end
      request = QueryRequest.new(<<-SQL, subject.params)
        SELECT CAST(hostname AS String) AS node, toString(type) AS event,
               toUnixTimestamp64Micro(query_start_time_microseconds) AS start_us,
               toUnixTimestamp64Micro(event_time_microseconds) AS event_us,
               query_duration_ms AS duration_ms, read_rows, read_bytes, written_rows,
               written_bytes, result_rows, result_bytes, memory_usage, exception_code,
               CAST(ProfileEvents, 'Map(String, UInt64)') AS profile_events
        FROM system.query_log WHERE #{WINDOW} AND #{OWNER}
        ORDER BY event_time_microseconds, type LIMIT 16
        SQL
      reply = fetch(:query_log, request, HistoryEvent, 16, subject.id, deadline, subject.server, cancel)
      return reply unless rows = reply.value
      reply.project(Array(HistoryEvent), HistoryEvent.classify(rows), rows, rows.first?.try(&.node))
    end

    # Explicit synchronous watch. Closing the inspector or the caller's
    # channel interrupts the wait. A missing process alone is inconclusive.
    def watch(ref : AttemptRef | String, *, dispatched_at : Time? = nil,
              timeout : Time::Span = 30.seconds, interval : Time::Span = 1.second,
              cancel : Channel(Nil)? = nil, & : Observation ->) : History?
      raise ArgumentError.new("invalid watch duration") unless timeout > Time::Span.zero && interval >= MIN_POLL
      subject = target(ref, dispatched_at)
      deadline = Time.instant + timeout
      stop = cancel || Channel(Nil).new
      pause = interval
      loop do
        return if stop.closed? || @closed.closed? || Time.instant >= deadline
        sample = observe_target(subject, deadline, stop)
        return if stop.closed? || @closed.closed?
        yield sample
        return if stop.closed? || @closed.closed? || Time.instant >= deadline
        case sample.status
        when .ambiguous?, .denied?, .timed_out?
          return
        when .not_observed?
          log = history_for(subject, deadline, stop)
          return if stop.closed? || @closed.closed?
          return log if log.status.ambiguous? || log.status.denied? || log.value.try(&.any?(&.terminal?))
        end
        remaining = deadline - Time.instant
        return if remaining <= Time::Span.zero
        select
        when stop.receive? then return
        when @closed.receive? then return
        when timeout(Math.min(remaining, pause * (1.0 + rand * 0.1)))
        end
        pause = sample.value ? interval : Math.min(pause * 2, Math.max(interval, 5.seconds))
      end
    end
  end
end
