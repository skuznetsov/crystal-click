require "./deadline_dialer"

module CrystalClick
  # A Native TLS handshake failed before a query was dispatched.
  class TLSError < Error
  end

  # A bounded Native TCP/TLS pool shared by fibers. Only clean EndOfStream
  # exchanges return their connection. No dispatched SQL is retried.
  #
  # ```
  # require "crystal-click/client"
  #
  # CrystalClick::Client.open(pool_size: 4, checkout_timeout: 2.seconds) do |db|
  #   puts db.scalar("SELECT count() FROM numbers(10)", as: UInt64)
  #   p db.pool_stats
  # end
  # ```
  #
  # Use `session` for temporary tables and settings. For a load balancer or
  # Cloud service set `proxied: true` to disable node-local inspection.
  class Client
    private alias Connection = Native::Connection
    @pool : Native::Pool
    @endpoints : Array(Endpoint)
    @session_owner : Fiber?
    @session_started = false

    # Supply one host/port or a nonempty list of trusted, equivalent replicas.
    # Defaults to localhost on 9000, or 9440 with TLS. The same credentials and
    # trust policy apply to every replica. Passwords require TLS.
    #
    # `pool_size` bounds active plus idle connections. `max_waiters: 0` rejects
    # contention immediately. The checkout deadline defaults to `query_timeout`,
    # which also covers time spent in the queue. Round-robin advances once per
    # admission. Ordered routing always starts with the first endpoint.
    # `connect_timeout` bounds DNS, TCP addresses and route failover together
    # within the query deadline. A stalled OS lookup occupies one of eight
    # shared slots until it returns. Plain IP literals bypass DNS. Only DNS
    # or TCP dial failures permit failover. TLS, Hello and dispatch errors
    # are terminal. A closed client cannot be reopened.
    #
    # `limits` bounds encoded bytes and expanded buffers independently per
    # Native block. Budget separately for batches retained by the caller.
    def initialize(*, host : String? = nil, port : Int32? = nil, endpoints : Array(Endpoint)? = nil,
                   pool_size : Int32 = 1, max_waiters : Int32 = 128, checkout_timeout : Time::Span? = nil,
                   routing : Routing = :round_robin, @failover : Bool = true,
                   @proxied : Bool = false, @telemetry : Telemetry? = nil,
                   @user : String = "default", @password : String = "", @database : String = "default",
                   @tls : Bool = false, @ca_file : String? = nil,
                   @connect_timeout : Time::Span = 5.seconds, @io_timeout : Time::Span = 30.seconds,
                   @query_timeout : Time::Span = 60.seconds, @cleanup_timeout : Time::Span = 2.seconds,
                   @limits : Native::Limits = Native::Limits.new)
      raise ArgumentError.new("choose host/port or endpoints") if endpoints && (host || port)
      @endpoints = endpoints.try(&.dup) || [Endpoint.new(host || "localhost", port || (@tls ? 9440 : 9000))]
      raise ArgumentError.new("expected distinct endpoints") if @endpoints.empty? || @endpoints.uniq.size != @endpoints.size
      if @endpoints.any?(&.cloud?)
        raise ArgumentError.new("Cloud endpoints require TLS") unless @tls
        @proxied = true
      end
      raise ArgumentError.new("empty user") if @user.empty?
      raise ArgumentError.new("password requires TLS") unless @tls || @password.empty?
      raise ArgumentError.new("ca_file requires TLS") if @ca_file && !@tls
      {@connect_timeout, @io_timeout, @query_timeout, @cleanup_timeout}.each do |duration|
        raise ArgumentError.new("timeouts must be positive") unless duration > Time::Span.zero
      end
      @pool = Native::Pool.new(pool_size, max_waiters, checkout_timeout || @query_timeout, @endpoints, routing, @telemetry)
    end

    # Yields a client and always closes the pool, including on exceptions.
    def self.open(*, routing : Routing = :round_robin, **options, &)
      client = new(**options, routing: routing)
      begin
        yield client
      ensure
        client.close
      end
    end

    # Prints the transport policy without credentials or endpoint details.
    def inspect(io : IO) : Nil
      io << "CrystalClick::Client(tls=" << @tls << ")"
    end

    # A single SELECT or a prevalidated request with typed parameters.
    alias Source = String | QueryRequest

    # Validates placeholders and builds a reusable parameterized SELECT.
    def request(sql : String, *, params : NamedTuple = NamedTuple.new) : QueryRequest
      QueryRequest.new(sql, params)
    end

    # Streams owned batches on a fiber. Await the handle for the terminal outcome.
    def start(sql : Source, &consumer : Batch ->) : QueryHandle
      state, request = prepare(sql)
      spawn { run(state, request) { |batch| consumer.call(batch) } }
      QueryHandle.new(state)
    end

    # Streams mapped records asynchronously. Mapping failures retire the connection.
    def start(sql : Source, *, as type : T.class, &consumer : T ->) : QueryHandle forall T
      state, request = prepare(sql)
      spawn { records(state, request, type) { |record| consumer.call(record) } }
      QueryHandle.new(state)
    end

    # A nonlocal break unwinds the exchange and retires the lease.
    def query(sql : Source, & : Batch ->) : QueryOutcome
      state, request = prepare(sql)
      run(state, request) { |batch| yield batch }
      result(state)
    end

    # Yields owned columnar batches and returns the final outcome.
    def query_columns(sql : Source, & : Batch ->) : QueryOutcome
      query(sql) { |batch| yield batch }
    end

    # Visits rows synchronously. A later failure can follow a delivered prefix.
    def query_rows(sql : Source, & : Row ->) : QueryOutcome
      state, request = prepare(sql)
      run(state, request) do |batch|
        state.each_row(batch) { |index| yield batch.row(index) }
      end
      result(state)
    end

    # Maps each row to the requested type and checks even an empty result header.
    def query(sql : Source, *, as type : T.class, & : T ->) : QueryOutcome forall T
      state, request = prepare(sql)
      records(state, request, type) { |record| yield record }
      result(state)
    end

    private def records(state, request, type : T.class, & : T ->) : Nil forall T
      mapper = nil.as(RecordMapper(T)?)
      bind = ->(schema : Schema) do
        mapper = RecordMapper(T).new(schema)
        nil
      end
      run(state, request, bind) do |batch|
        bound = mapper.not_nil!
        state.each_row(batch) { |index| yield bound.read_unchecked(batch, index) }
      end
    end

    # Check the header even for empty results and require exactly one row
    # across all blocks. A legitimate Nullable value can itself be nil.
    def scalar(sql : Source, *, as type : T.class) : T forall T
      state, request = prepare(sql)
      seen = false
      value = nil
      bind = ->(schema : Schema) do
        raise MappingError.new("scalar expects one column") unless schema.size == 1
        Mapping.check(schema[0], type)
      end
      validate = -> do
        raise MappingError.new("scalar expects one row") unless seen
        nil
      end
      run(state, request, bind, validate) do |batch|
        raise MappingError.new("scalar expects one row") if seen || batch.row_count != 1
        value = Mapping.read_unchecked(batch[0], 0, type)
        seen = true
      end
      result(state)
      value.as(T)
    end

    private def result(state : QueryExecution) : QueryOutcome
      outcome = state.await
      raise QueryError.new(outcome) unless outcome.succeeded?
      outcome
    end

    # Stops admission and requests cancellation of active operations, including
    # pinned sessions. Safe to call repeatedly. Await handles for final outcomes.
    def close : Nil
      @pool.close
    end

    # Reads current occupancy and the cumulative number of route changes.
    def pool_stats : PoolStats
      @pool.stats
    end

    private def prepare(sql : Source)
      # Raw SELECTs keep the original server-side grammar. Only explicit
      # requests opt into local placeholder validation.
      request = sql.is_a?(String) ? QueryRequest.new(sql, nil) : sql
      state = QueryExecution.new(@telemetry)
      state.stop(StopReason::ClientClosed) if @pool.closed?
      {state, request}
    end

    private def run(state : QueryExecution, request : QueryRequest,
                    bind : Proc(Schema, Nil)? = nil, validate : Proc(Nil)? = nil,
                    *, explain : ExplainOptions? = nil, timeout : Time::Span = @query_timeout,
                    diagnostic : Bool = false, & : Batch ->) : Nil
      revision = request.parameterized? ? Native::Protocol::PARAMETER_REVISION : Native::Protocol::REVISION
      kind = (diagnostic || explain) ? Telemetry::Kind::Diagnostic : Telemetry::Kind::Query
      with_lease(state, revision, timeout, kind: kind) do |connection, attempt|
        wire = connection.wire
        settings = Native::DiagnosticSettings::None
        sql = request.sql
        if explain
          sql = explain.prefix + sql
          settings = explain.settings
        elsif capture = request.capture
          settings = capture.for_dispatch(attempt)
        end
        return unless state.dispatch(attempt)
        wire.send_query(sql, attempt.query_id, @user, request.parameters, settings)
        state.advance(QueryPhase::AwaitingResponse)
        receive(state, wire, bind, validate) { |batch| yield batch }
      end
    end

    # A pinned connection negotiates the parameter profile from its first
    # Hello. Upgrading by reconnecting would silently lose server-side state.
    private def with_lease(state : QueryExecution, revision : UInt64, timeout : Time::Span,
                           *, kind : Telemetry::Kind = Telemetry::Kind::Query, & : Connection, AttemptRef ->) : Nil
      lease = nil
      connection = nil
      state.start_deadline(timeout)
      spawn { state.watch(timeout, @cleanup_timeout) }
      begin
        return unless state.advance(QueryPhase::Acquiring)
        owner = @session_owner
        raise SessionLostError.new("session belongs to another fiber") if owner && !owner.same?(Fiber.current)
        lease = @pool.checkout(state)
        return unless lease
        connection = lease.connection
        revision = Native::Protocol::PARAMETER_REVISION if owner
        if connection && (connection.wire.revision < revision || (!owner && connection.endpoint != @endpoints[lease.index]))
          connection.retire
          connection = nil
        end
        if connection
          state.reused = true
          return unless state.attach(connection.tcp)
        else
          return if state.decided?
          if owner
            raise SessionLostError.new("pinned Native connection was lost") if @session_started
            @session_started = true
          end
          state.expire_if_due
          return if state.decided?
          connection = connect(state, lease.index, revision, Math.min(state.remaining, @connect_timeout))
          return unless connection
        end
        target = connection.endpoint
        attempt = AttemptRef.new(state.operation_id, UUID.random.to_s, 1,
          target.host, target.port, @tls, @database, @user, Time.utc, connection.server, connection.wire.revision, direct: !@proxied)
        yield connection, attempt
      rescue ex
        state.expire_if_due
        state.fail(ex)
      ensure
        state.stop(StopReason::ConsumerBreak) unless state.decided?
        if lease
          unless state.successful?
            connection.try(&.retire)
            connection = nil
          end
          @pool.release(state, connection)
        end
        state.finish(kind)
      end
    end

    private def receive(state : QueryExecution, wire : Native::Protocol,
                        bind : Proc(Schema, Nil)?, validate : Proc(Nil)?, & : Batch ->) : Nil
      at_boundary = true
      marker = false
      begin
        until state.decided?
          at_boundary = false
          packet = wire.read_packet(state.schema)
          at_boundary = true
          case packet
          when Native::Data
            if batch = packet.batch
              raise Native::ProtocolError.new("data after final marker") if marker
              first = state.schema.nil?
              state.observe_schema(batch.schema)
              bind.try(&.call(batch.schema)) if first
              if batch.row_count > 0 && state.begin_delivery
                completed = false
                begin
                  yield batch
                  completed = true
                rescue ex
                  state.fail(ex)
                ensure
                  state.end_delivery(batch, completed)
                end
              end
            else
              marker = true
            end
          when Native::Progress
            state.progress(packet)
          when Native::ProfileInfo
            state.profile = packet
          when Native::Totals
            state.totals = packet.batch
          when Native::Extremes
            state.extremes = packet.batch
          when Native::EndOfStream
            state.boundary = QueryBoundary::EndOfStream
            raise Native::ProtocolError.new("SELECT without result schema") unless state.schema
            validate.try(&.call)
            state.succeed
            return
          end
          Fiber.yield
        end
      rescue ex : ServerError
        state.boundary = QueryBoundary::ServerException
        state.fail(ex)
      rescue ex
        state.fail(ex)
      ensure
        state.stop(StopReason::ConsumerBreak) unless state.decided?
        if at_boundary && state.boundary.unknown?
          cancel_and_drain(state, wire)
        end
      end
    end

    # Only the reader writes Cancel, between complete packets. The watchdog
    # bounds silent peers and partial frames by interrupting the raw socket.
    private def cancel_and_drain(state : QueryExecution, wire : Native::Protocol) : Nil
      wire.cancel
      state.cancel_sent = true
      loop do
        case packet = wire.read_packet
        when Native::EndOfStream
          state.boundary = QueryBoundary::EndOfStream
          return
        when Native::Progress
          state.progress(packet)
        end
        Fiber.yield
      end
    rescue ServerError
      state.boundary = QueryBoundary::ServerException
    rescue
      # Preserve the original decision. An unknown boundary always retires.
    end

    private def connect(state : QueryExecution, index : Int32, revision : UInt64, budget : Time::Span) : Connection?
      started = Time.instant
      @endpoints.size.times do |offset|
        return if state.decided?
        endpoint = @endpoints[(index + offset) % @endpoints.size]
        remaining = (budget - started.elapsed).total_seconds
        raise IO::TimeoutError.new("Native connection deadline exceeded") unless remaining > 0
        # A blackholed first address must not consume every replica's budget.
        dial = @failover ? remaining / (@endpoints.size - offset) : remaining
        tcp = begin
          DeadlineDialer.new.dial(endpoint.host, endpoint.port, dial.seconds, state.stop_signal)
        rescue ex : IO::Error | Socket::Error
          raise ex unless @failover && offset + 1 < @endpoints.size && !state.decided?
          @pool.failover
          next
        end
        begin
          unless state.attach(tcp)
            tcp.close
            return nil
          end
          tcp.read_timeout = @io_timeout
          tcp.write_timeout = @io_timeout
          io = @tls ? secure(tcp, endpoint.host) : tcp
          # Receive into append-only SDK storage instead of a reusable IO
          # read buffer. TLS still owns its record and decryption buffers.
          io.read_buffering = false if io.is_a?(IO::Buffered)
          wire = Native::Protocol.new(Native::ReceiveSlabs.new(io), @limits, revision)
          server = wire.handshake(@database, @user, @password)
          return Connection.new(tcp, wire, server, endpoint)
        rescue ex
          tcp.close
          raise ex
        end
      end
      nil
    end

    private def secure(tcp : TCPSocket, host : String) : IO
      context = OpenSSL::SSL::Context::Client.new
      if ca = @ca_file
        context.ca_certificates = ca
      end
      OpenSSL::SSL::Socket::Client.new(tcp, context, sync_close: true, hostname: host)
    rescue ex
      raise TLSError.new("Native TLS handshake failed", cause: ex)
    end
  end
end
