module CrystalClick
  class TLSError < Error
  end

  # A single Native lease. Only a completely consumed, successful exchange
  # returns to the idle slot. Query text is never retried.
  class Client
    private record Connection, tcp : TCPSocket, wire : Native::Protocol, server : Native::ServerInfo

    @slot = Channel(Nil).new(1)
    @shutdown = Channel(Nil).new
    @lock = Mutex.new
    @active : QueryExecution?
    @idle : Connection?
    @closed = false
    @port : Int32

    def initialize(*, @host : String = "localhost", port : Int32? = nil,
                   @user : String = "default", @password : String = "", @database : String = "default",
                   @tls : Bool = false, @ca_file : String? = nil,
                   @connect_timeout : Time::Span = 5.seconds, @io_timeout : Time::Span = 30.seconds,
                   @query_timeout : Time::Span = 60.seconds, @cleanup_timeout : Time::Span = 2.seconds,
                   @limits : Native::Limits = Native::Limits.new)
      @port = port || (@tls ? 9440 : 9000)
      raise ArgumentError.new("expected a hostname or IP address") if @host.empty? || @host.matches?(/[\s\x00-\x1f\x7f\/@?#]/)
      raise ArgumentError.new("invalid port") unless (1..65535).includes?(@port)
      raise ArgumentError.new("empty user") if @user.empty?
      raise ArgumentError.new("password requires TLS") unless @tls || @password.empty?
      raise ArgumentError.new("ca_file requires TLS") if @ca_file && !@tls
      {@connect_timeout, @io_timeout, @query_timeout, @cleanup_timeout}.each do |duration|
        raise ArgumentError.new("timeouts must be positive") unless duration > Time::Span.zero
      end
      @slot.send(nil)
    end

    def self.open(**options, &)
      client = new(**options)
      begin
        yield client
      ensure
        client.close
      end
    end

    def inspect(io : IO) : Nil
      io << "CrystalClick::Client(tls=" << @tls << ")"
    end

    alias Source = String | QueryRequest

    def request(sql : String, *, params : NamedTuple = NamedTuple.new) : QueryRequest
      QueryRequest.new(sql, params)
    end

    def start(sql : Source, &consumer : Batch ->) : QueryHandle
      state, request = prepare(sql)
      spawn { run(state, request) { |batch| consumer.call(batch) } }
      QueryHandle.new(state)
    end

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

    def query_columns(sql : Source, & : Batch ->) : QueryOutcome
      query(sql) { |batch| yield batch }
    end

    def query_rows(sql : Source, & : Row ->) : QueryOutcome
      state, request = prepare(sql)
      run(state, request) do |batch|
        state.each_row(batch) { |index| yield batch.row(index) }
      end
      result(state)
    end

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

    def close : Nil
      idle, active = @lock.synchronize do
        return if @closed
        @closed = true
        @shutdown.close
        conn = @idle
        @idle = nil
        {conn, @active}
      end
      active.try(&.stop(StopReason::ClientClosed))
      retire(idle)
    end

    private def prepare(sql : Source)
      # Raw SELECTs keep the original server-side grammar. Only explicit
      # requests opt into local placeholder validation.
      request = sql.is_a?(String) ? QueryRequest.new(sql, nil) : sql
      state = QueryExecution.new
      state.stop(StopReason::ClientClosed) if @lock.synchronize { @closed }
      {state, request}
    end

    private def run(state : QueryExecution, request : QueryRequest,
                    bind : Proc(Schema, Nil)? = nil, validate : Proc(Nil)? = nil,
                    *, explain : ExplainOptions? = nil, timeout : Time::Span = @query_timeout, & : Batch ->) : Nil
      revision = request.parameterized? ? Native::Protocol::PARAMETER_REVISION : Native::Protocol::REVISION
      with_lease(state, revision, timeout) do |connection, attempt|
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

    # Both exchanges share checkout, Hello, deadline and retirement. Only
    # a complete successful response can release a reusable socket.
    private def with_lease(state : QueryExecution, revision : UInt64, timeout : Time::Span,
                           & : Connection, AttemptRef ->) : Nil
      leased = false
      connection = nil
      spawn { state.watch(timeout, @cleanup_timeout) }
      begin
        return unless state.advance(QueryPhase::Acquiring)
        select
        when @slot.receive
          leased = true
        when state.stop_signal.receive?
          return
        when @shutdown.receive?
          state.stop(StopReason::ClientClosed)
          return
        end

        connection = @lock.synchronize do
          if @closed
            state.stop(StopReason::ClientClosed)
            return
          end
          @active = state
          conn = @idle
          @idle = nil
          conn
        end
        # The wire revision is fixed by Hello. Upgrade before dispatch and
        # keep the newer profile available to later ordinary queries.
        if connection && connection.wire.revision < revision
          retire(connection)
          connection = nil
        end
        if connection
          state.reused = true
          return unless state.attach(connection.tcp)
        else
          return if state.decided?
          connection = connect(state, revision, Math.min(timeout, @connect_timeout))
          return unless connection
        end

        attempt = AttemptRef.new(state.operation_id, UUID.random.to_s, 1,
          @host, @port, @tls, @database, @user, Time.utc, connection.server, connection.wire.revision)
        yield connection, attempt
      rescue ex
        state.fail(ex)
      ensure
        state.stop(StopReason::ConsumerBreak) unless state.decided?
        if leased
          @lock.synchronize do
            @active = nil
            if !@closed && state.successful?
              @idle = connection
              connection = nil
            end
          end
          retire(connection)
          @slot.send(nil)
        end
        state.finish
      end
    end

    private def receive(state : QueryExecution, wire : Native::Protocol,
                        bind : Proc(Schema, Nil)?, validate : Proc(Nil)?, & : Batch ->) : Nil
      at_boundary = true
      marker = false
      begin
        until state.decided?
          at_boundary = false
          packet = wire.read_packet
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

    private def connect(state : QueryExecution, revision : UInt64, budget : Time::Span) : Connection?
      timeout = budget.total_seconds
      tcp = TCPSocket.new(@host, @port, dns_timeout: timeout, connect_timeout: timeout)
      begin
        unless state.attach(tcp)
          tcp.close
          return nil
        end
        tcp.read_timeout = @io_timeout
        tcp.write_timeout = @io_timeout
        io = @tls ? secure(tcp) : tcp
        wire = Native::Protocol.new(io, @limits, revision)
        server = wire.handshake(@database, @user, @password)
        Connection.new(tcp, wire, server)
      rescue ex
        tcp.close
        raise ex
      end
    end

    private def secure(tcp : TCPSocket) : IO
      context = OpenSSL::SSL::Context::Client.new
      if ca = @ca_file
        context.ca_certificates = ca
      end
      OpenSSL::SSL::Socket::Client.new(tcp, context, sync_close: true, hostname: @host)
    rescue ex
      raise TLSError.new("Native TLS handshake failed", cause: ex)
    end

    private def retire(connection : Connection?) : Nil
      connection.try(&.tcp.close)
    rescue IO::Error
      # Never reuse a discarded socket, even if close itself fails.
    end
  end
end
