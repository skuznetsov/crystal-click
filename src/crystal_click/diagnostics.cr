module CrystalClick
  enum DiagnosticStatus
    Running
    Cancelling
    NotObserved
    Present
    Missing
    Unavailable
    Denied
    TimedOut
    Ambiguous
    Truncated
    RawOnly

    def self.failure(outcome : QueryOutcome) : DiagnosticStatus
      error = outcome.error
      return TimedOut if outcome.stop_reason.try(&.deadline?) || error.is_a?(IO::TimeoutError)
      return Truncated if error.is_a?(Native::LimitError)
      if error.is_a?(ServerError)
        case error.code
        when 497, 516, 164 then return Denied
        when 159, 209      then return TimedOut
        end
      end
      Unavailable
    end
  end

  record InspectionScope, host : String, port : Int32, tls : Bool, database : String, user : String do
    def matches?(attempt : AttemptRef) : Bool
      host == attempt.host && port == attempt.port && tls == attempt.tls &&
        database == attempt.database && user == attempt.user
    end

    def inspect(io : IO) : Nil
      io << "CrystalClick::InspectionScope(tls=" << tls << ")"
    end
  end

  # One independent observation. A diagnostic ID belongs to the lookup,
  # never to the original query. Node coverage is local to this endpoint.
  class Diagnostic(T)
    getter source : Symbol
    getter status : DiagnosticStatus
    getter scope : InspectionScope
    getter target_id : String?
    getter diagnostic : AttemptRef?
    getter value : T?
    getter node : String?
    getter server_code : Int32?
    getter observed_at = Time.utc
    @observed = Time.instant

    def initialize(@source, @status, @scope, @target_id = nil, @diagnostic = nil,
                   @value = nil, @node = nil, @server_code = nil)
    end

    def age : Time::Span
      Time.instant - @observed
    end

    def covered_nodes : Array(String)
      (name = @node) ? [name] : [] of String
    end

    # Auxiliary tables have no authenticated user column. Their association
    # is conditional on a unique ID and the records visible at lookup time.
    def correlation_only? : Bool
      source.in?(:processors_profile_log, :query_metric_log)
    end

    # A single endpoint has no complete topology or list of missing replicas.
    def missing_nodes : Array(String)?
      nil
    end

    def partial? : Bool
      true
    end

    # :nodoc:
    def project(type : U.class, status : DiagnosticStatus = @status, value : U? = nil, node = @node) : Diagnostic(U) forall U
      Diagnostic(U).new(@source, status, @scope, @target_id, @diagnostic, value, node, @server_code)
    end

    def inspect(io : IO) : Nil
      io << "CrystalClick::Diagnostic(" << source << ", " << status << ")"
    end
  end

  class Client
    # A dedicated single-slot client with the same authentication and TLS.
    # Creating an Inspector does not open a socket.
    def inspector(*, timeout : Time::Span = 3.seconds) : Inspector
      raise ArgumentError.new("invalid diagnostic timeout") unless Time::Span.zero < timeout <= 30.seconds
      raise Error.new("client closed") if @lock.synchronize { @closed }
      limits = Native::Limits.new(max_columns: 64, max_rows: 8192, max_name_bytes: 4096,
        max_array_elements: 131_072, max_block_bytes: 4_i64 * 1024 * 1024)
      db = Client.new(host: @host, port: @port, tls: @tls, ca_file: @ca_file, database: @database,
        user: @user, password: @password, io_timeout: timeout, query_timeout: timeout,
        connect_timeout: Math.min(timeout, @connect_timeout), cleanup_timeout: 100.milliseconds, limits: limits)
      Inspector.new(db, InspectionScope.new(@host, @port, @tls, @database, @user), timeout)
    end

    def inspector(*, timeout : Time::Span = 3.seconds, &)
      observer = inspector(timeout: timeout)
      begin
        yield observer
      ensure
        observer.close
      end
    end

    # :nodoc:
    # Bound the entire reply as well as individual blocks. SQL LIMIT alone
    # does not bound a server response or the size of a nested value.
    def diagnostic_rows(request : QueryRequest, type : T.class, limit : Int32,
                        timeout : Time::Span, cancel : Channel(Nil)? = nil) : Tuple(Array(T), QueryOutcome) forall T
      rows = [] of T
      bytes = 4_i64 * 1024 * 1024
      mapper = nil.as(RecordMapper(T)?)
      bind = ->(schema : Schema) do
        mapper = RecordMapper(T).new(schema)
        nil
      end
      state, _ = prepare(request)
      if cancel
        if cancel.closed?
          state.stop(StopReason::Cancelled)
        else
          spawn do
            select
            when cancel.receive? then state.stop(StopReason::Cancelled)
            when state.done.receive?
            end
          end
        end
      end
      run(state, request, bind, timeout: timeout) do |batch|
        batch.each_column { |column| bytes -= column.payload_bytes }
        if bytes < 0 || batch.row_count > limit - rows.size
          raise Native::LimitError.new("diagnostic result limit exceeded")
        end
        bound = mapper.not_nil!
        state.each_row(batch) { |i| rows << bound.read_unchecked(batch, i) }
      end
      {rows, result(state)}
    end
  end
end
