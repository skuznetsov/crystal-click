module CrystalClick
  # One trusted Native destination. All endpoints of a client share the same
  # database, credentials, TLS policy and CA. Choose equivalent replicas.
  # The selected endpoint is recorded in `AttemptRef` on dispatch.
  struct Endpoint
    def_equals_and_hash @host, @port

    # DNS name or IP address without a scheme, port or credentials.
    getter host : String
    # Native TCP port. Choose a TLS listener if the client uses TLS.
    getter port : Int32

    # Creates an endpoint without opening a socket.
    def initialize(@host : String, @port : Int32)
      raise ArgumentError.new("expected a hostname or IP address") if @host.empty? || @host.matches?(/[\s\x00-\x1f\x7f\/@?#]/)
      raise ArgumentError.new("invalid port") unless (1..65535).includes?(@port)
    end

    # True for the managed service DNS suffix, including an absolute DNS name.
    def cloud? : Bool
      name = host.downcase.rstrip('.')
      name == "clickhouse.cloud" || name.ends_with?(".clickhouse.cloud")
    end

    # Avoid including endpoint names in diagnostic dumps.
    def inspect(io : IO) : Nil
      io << "CrystalClick::Endpoint(port=" << port << ")"
    end
  end

  # Determines the first destination for a new checkout. An eligible TCP
  # establishment failure may advance to the next configured endpoint once.
  enum Routing
    # Start each checkout at the next endpoint, wrapping at the end.
    RoundRobin
    # Start each checkout at the first endpoint, preserving configuration order.
    Ordered
  end

  # The pool has no free lease and its waiting queue is full. No SQL was sent.
  class PoolFullError < Error
  end

  # The checkout deadline expired before a lease was available.
  class CheckoutTimeoutError < Error
  end

  # A snapshot of the Native pool. `busy` includes connections being opened
  # and pinned sessions, even before their first query. `idle` counts sockets.
  # `waiting` counts queued operations. Counters are cumulative per client.
  record PoolStats, capacity : Int32, busy : Int32, idle : Int32, waiting : Int32,
    failovers : UInt64, closed : Bool do
    # A closed pool rejects new checkouts, even while earlier owners unwind.
    def closed? : Bool
      closed
    end
  end

  module Native
    # :nodoc:
    record Connection, tcp : TCPSocket, wire : Protocol, server : ServerInfo, endpoint : Endpoint do
      def retire : Nil
        tcp.close
      rescue IO::Error
        # Never reuse a discarded socket, even if close itself fails.
      end
    end

    # :nodoc:
    record Lease, index : Int32, connection : Connection?

    # :nodoc:
    # A FIFO of owners, not a FIFO of sockets. Prefer idle sockets on the
    # selected route. An unmatched socket is retired before opening another.
    class Pool
      @lock = Mutex.new
      @changed = Channel(Nil).new
      @waiting = [] of QueryExecution
      @active = {} of QueryExecution => Client?
      @idle = [] of Connection
      @next = 0
      @failovers = 0_u64
      @closed = false

      def initialize(@capacity : Int32, @max_waiters : Int32, @timeout : Time::Span,
                     @endpoints : Array(Endpoint), @routing : Routing, @telemetry : Telemetry?)
        raise ArgumentError.new("pool_size must be positive") unless @capacity > 0
        raise ArgumentError.new("max_waiters must be nonnegative") if @max_waiters < 0
        raise ArgumentError.new("checkout_timeout must be positive") unless @timeout > Time::Span.zero
        raise ArgumentError.new("unknown routing policy") unless @routing.round_robin? || @routing.ordered?
      end

      def stats : PoolStats
        @lock.synchronize { PoolStats.new(@capacity, @active.size, @idle.size, @waiting.size, @failovers, @closed) }
      end

      def closed? : Bool
        @lock.synchronize { @closed }
      end

      def failover : Nil
        @lock.synchronize { @failovers &+= 1 }
      end

      private def notify : Nil
        @changed.close
        @changed = Channel(Nil).new
      end

      private def take(state : QueryExecution) : Lease
        index = @next
        @next = (@next + 1) % @endpoints.size if @routing.round_robin?
        @active[state] = nil
        # Consume at most one socket from the idle budget of capacity - busy.
        idle_index = @idle.index { |conn| conn.endpoint == @endpoints[index] }
        connection = if idle_index
                       @idle.delete_at(idle_index)
                     elsif @active.size + @idle.size > @capacity
                       @idle.shift
                     end
        notify unless @waiting.empty?
        Lease.new(index, connection)
      end

      def checkout(state : QueryExecution) : Lease?
        started = Time.instant
        queued = false
        expired = false
        rejected = false
        depth = 0
        begin
          loop do
            signal = @lock.synchronize do
              if @closed
                state.stop(StopReason::ClientClosed)
                return nil
              end
              return nil if state.decided?
              if queued && started.elapsed >= @timeout
                expired = true
                raise CheckoutTimeoutError.new("Native pool checkout timed out")
              end
              if @active.size < @capacity && (@waiting.empty? || @waiting.first.same?(state))
                if queued
                  @waiting.shift
                  queued = false
                  @telemetry.try(&.pool_queue(@waiting.size))
                end
                return take(state)
              end
              unless queued
                if @waiting.size >= @max_waiters
                  rejected = true
                  raise PoolFullError.new("Native pool waiting queue is full")
                end
                @waiting << state
                queued = true
                depth = @waiting.size
                @telemetry.try(&.pool_queue(depth))
              end
              @changed
            end
            select
            when signal.receive?
            when state.stop_signal.receive?
            when timeout(Math.max(Time::Span.zero, @timeout - started.elapsed))
            end
          end
        ensure
          if queued
            @lock.synchronize do
              @waiting.delete(state)
              @telemetry.try(&.pool_queue(@waiting.size))
              notify
            end
          end
          @telemetry.try(&.checkout(started.elapsed, timed_out: expired, rejected: rejected, queued: depth))
        end
      end

      def pin(state : QueryExecution, client : Client) : Nil
        @lock.synchronize do
          raise SessionLostError.new("client closed before session admission") if @closed
          @active[state] = client
        end
      end

      def release(state : QueryExecution, reusable : Connection?) : Nil
        @lock.synchronize do
          @active.delete(state)
          if reusable && !@closed
            @idle << reusable
            reusable = nil
          end
          notify unless @waiting.empty?
        end
        reusable.try(&.retire)
      end

      def close : Nil
        idle, active = @lock.synchronize do
          return if @closed
          @closed = true
          notify
          sockets = @idle
          @idle = [] of Connection
          {sockets, @active.dup}
        end
        idle.each(&.retire)
        active.each do |state, child|
          state.stop(StopReason::ClientClosed)
          child.try(&.close)
        end
      end
    end
  end
end
