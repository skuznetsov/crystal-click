module CrystalClick
  # The pinned connection has been discarded or the caller is outside the
  # owning fiber. Inspect `QueryError#outcome` or `InsertReceipt#error`.
  class SessionLostError < Error
  end

  # :nodoc:
  # Only SDK-generated statements may omit the SELECT readonly guard.
  struct SessionCommand
    getter sql : String

    private def initialize(@sql)
      raise ArgumentError.new("session command too long") if @sql.bytesize > QueryRequest::MAX_BYTES
    end

    def self.setting(name : Symbol, value : Int32) : self
      raise ArgumentError.new("unsupported session setting") unless name.in?(:max_threads, :max_block_size)
      raise ArgumentError.new("expected a positive session setting") unless value > 0
      new("SET #{name} = #{value}")
    end

    def self.temporary(name : String, schema : Schema) : self
      InsertStatement.validate_name(name)
      raise ArgumentError.new("empty temporary table schema") if schema.size.zero?
      names = Set(String).new
      sql = String.build do |io|
        io << "CREATE TEMPORARY TABLE `" << name << "` ("
        schema.size.times do |index|
          field = schema[index]
          InsertStatement.validate_name(field.name)
          raise ArgumentError.new("duplicate temporary column") unless names.add?(field.name)
          raise ArgumentError.new("unsupported temporary column") unless ColumnType.from_value?(field.type.value)
          io << ", " unless index.zero?
          io << '`' << field.name << "` " << field.type_name
          raise ArgumentError.new("temporary table definition too long") if io.bytesize >= QueryRequest::MAX_BYTES
        end
        io << ')'
      end
      new(sql)
    end
  end

  module Native
    class Protocol
      # :nodoc:
      def send_session_command(command : SessionCommand, attempt : AttemptRef) : Nil
        send_initial(command.sql, attempt.query_id, attempt.user, Array(Tuple(String, String)).new,
          DiagnosticSettings::None, insert: false, session: true)
      end
    end
  end

  # One physical Native connection, confined to the fiber and lifetime of a
  # `Client#session` block. Operations are synchronous. Never reconnects after
  # a failed exchange, even if another replica is healthy.
  #
  # ```
  # db.session do |s|
  #   batch = CrystalClick::Batch.from_rows([{id: 42_u64}])
  #   s.set(:max_threads, 2)
  #   s.create_temporary_table("picked", batch.schema)
  #   receipt = s.insert("picked", batch, ack: :sync)
  #   raise "unconfirmed" unless receipt.confirmed?
  #   puts s.scalar("SELECT id FROM picked", as: UInt64)
  # end
  # ```
  class Session
    # :nodoc:
    def initialize(@client : Client)
    end

    # Sets `:max_threads` or `:max_block_size` for this connection. Requires a
    # positive value and a server policy permitting that change.
    def set(name : Symbol, value : Int32) : QueryOutcome
      @client.session_command(SessionCommand.setting(name, value))
    end

    # Creates a session-local Memory table with validated identifiers and the
    # exact nominal types of a batch schema. The name must be unqualified.
    def create_temporary_table(name : String, schema : Schema) : QueryOutcome
      @client.session_command(SessionCommand.temporary(name, schema))
    end

    # Streams owned Native batches, preserving the connection only on success.
    def query(sql : Client::Source, & : Batch ->) : QueryOutcome
      @client.query(sql) { |batch| yield batch }
    end

    # Visits each row on the owning fiber, including rows from temporary tables.
    def query_rows(sql : Client::Source, & : Row ->) : QueryOutcome
      @client.query_rows(sql) { |row| yield row }
    end

    # Reads exactly one value with exact type checking. Use `Client#request` to
    # supply parameters without changing the pinned connection.
    def scalar(sql : Client::Source, *, as type : T.class) : T forall T
      @client.scalar(sql, as: type)
    end

    # Writes one batch on this connection. Check the receipt before continuing.
    def insert(table : String, batch : Batch, *, ack : InsertAck) : InsertReceipt
      @client.insert(table, batch, ack: ack)
    end

    # Maps records to a single batch on this connection. No retry on ambiguity.
    def insert_rows(table : String, rows : Array(T), *, ack : InsertAck) : InsertReceipt forall T
      @client.insert_rows(table, rows, ack: ack)
    end
  end

  class Client
    # Reserve one pool slot until the block exits. A fresh connection opens on
    # first use and is discarded on exit, so session state never crosses leases.
    # No asynchronous operations or background reconnects are allowed. Nested
    # checkouts from the parent count against the same bound.
    def session(&)
      state = QueryExecution.new
      lease = @pool.checkout(state) || raise SessionLostError.new("client closed")
      begin
        lease.connection.try(&.retire)
        child = Client.new(endpoints: @endpoints.rotate(lease.index), routing: :ordered,
          failover: @failover, proxied: @proxied, max_waiters: 0, telemetry: @telemetry,
          user: @user, password: @password, database: @database, tls: @tls, ca_file: @ca_file,
          connect_timeout: @connect_timeout, io_timeout: @io_timeout, query_timeout: @query_timeout,
          cleanup_timeout: @cleanup_timeout, limits: @limits)
        child.pin
        @pool.pin(state, child)
        yield Session.new(child)
      ensure
        child.try(&.close)
        @pool.release(state, nil)
      end
    end

    # :nodoc:
    protected def pin : Nil
      @session_owner = Fiber.current
    end

    # :nodoc:
    def session_command(command : SessionCommand) : QueryOutcome
      raise SessionLostError.new("session command outside a session") unless @session_owner
      state = QueryExecution.new(@telemetry)
      with_lease(state, Native::Protocol::PARAMETER_REVISION, @query_timeout) do |connection, attempt|
        next unless state.dispatch(attempt)
        connection.wire.send_session_command(command, attempt)
        state.advance(QueryPhase::AwaitingResponse)
        until state.decided?
          case packet = connection.wire.read_packet
          when Native::Progress
            state.progress(packet)
          when Native::ProfileInfo
            state.profile = packet
          when Native::Data
            raise Native::ProtocolError.new("unexpected session result") if packet.batch
          when Native::EndOfStream
            state.boundary = QueryBoundary::EndOfStream
            state.succeed
          else
            raise Native::ProtocolError.new("unexpected session packet")
          end
        end
      rescue ex : ServerError
        state.boundary = QueryBoundary::ServerException
        state.fail(ex)
      end
      result(state)
    end
  end
end
