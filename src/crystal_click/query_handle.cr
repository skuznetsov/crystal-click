module CrystalClick
  # Local operation phase. Only Succeeded, Failed and Stopped are terminal.
  enum QueryPhase
    # Waiting for the execution owner to acquire a connection.
    Queued
    # Checking out or establishing a connection.
    Acquiring
    # Dispatch has begun on the selected connection.
    Sending
    # The request was sent and the client is waiting for data.
    AwaitingResponse
    # The client is reading or delivering result blocks.
    Streaming
    # The operation is finishing cleanup before publishing its outcome.
    Draining
    Succeeded
    Failed
    Stopped

    # True after the local operation has succeeded, failed or stopped.
    def terminal? : Bool
      succeeded? || failed? || stopped?
    end
  end

  # Local reason for stopping. Server execution can outlive a local stop.
  enum StopReason
    Cancelled
    Deadline
    ConsumerBreak
    ClientClosed
  end

  # Evidence about the exchange, independent of the local delivery outcome.
  enum QueryBoundary
    # No dispatch began.
    NotSent
    # Dispatch began but no terminal server packet was observed.
    Unknown
    # A Native end-of-stream packet was observed.
    EndOfStream
    # A Native server exception was observed.
    ServerException
  end

  # Immutable identity of one dispatched Native query. The operation ID
  # exists before checkout. The query ID appears only at dispatch. `host` and
  # `port` identify the route taken. When `direct` is false, that destination
  # cannot establish coordinator affinity. Keep user and host details private.
  record AttemptRef, operation_id : String, query_id : String, index : Int32,
    host : String, port : Int32, tls : Bool, database : String, user : String,
    dispatched_at : Time, server : Native::ServerInfo,
    protocol_revision : UInt64 = Native::Protocol::REVISION, direct : Bool = true

  # A point-in-time local snapshot. Sequence numbers increase when state is
  # published. Input counters are optional accumulated Native progress deltas
  # for this attempt. Delivery counts completed batch or row callbacks.
  # Consumer time includes time spent in the callback.
  record QuerySnapshot, operation_id : String, sequence : UInt64, phase : QueryPhase,
    attempt : AttemptRef?, stop_reason : StopReason?, elapsed : Time::Span,
    checkout_duration : Time::Span?, since_dispatch : Time::Span?,
    progress_age : Time::Span?, read_rows : UInt64?, read_bytes : UInt64?,
    estimated_rows : UInt64?, written_rows : UInt64?, written_bytes : UInt64?,
    delivered_rows : UInt64, delivered_bytes : UInt64, consumer_busy : Bool,
    consumer_time : Time::Span, skipped : UInt64 do
    delegate terminal?, to: phase

    # The dispatched attempt, or nil while no query has been dispatched.
    def attempt? : AttemptRef?
      attempt
    end

    # True while the application callback is processing delivered data.
    def consumer_busy? : Bool
      consumer_busy
    end

    # Consumption is inline. No second queue can accumulate decoded data.
    def queued_bytes : UInt64
      0_u64
    end
  end

  # Final local result of a Native operation. `boundary` describes the last
  # server evidence independently of delivery. For example, a callback can
  # fail after earlier rows reached the application. Use `delivered_rows` to
  # account for that prefix, even when `succeeded?` is false.
  class QueryOutcome
    # Final counters, durations, stop reason and attempt identity.
    getter snapshot : QuerySnapshot
    # Strongest protocol boundary observed during work and cleanup.
    getter boundary : QueryBoundary
    # True when the lease used a previously successful connection.
    getter? reused : Bool
    # True only after flushing a Native Cancel packet.
    getter? cancel_sent : Bool
    # Cause of a failure. May contain server details or application data.
    getter error : Exception?
    # Phase at which the first failure was recorded, if any.
    getter failure_phase : QueryPhase?
    # Validated result header, including on empty results when available.
    getter schema : Schema?
    # Final Native ProfileInfo packet, if the server sent one.
    getter profile : Native::ProfileInfo?
    # Optional totals block, separate from ordinary delivery.
    getter totals : Batch?
    # Optional extremes block, separate from ordinary delivery.
    getter extremes : Batch?

    delegate phase, operation_id, attempt?, stop_reason, delivered_rows, delivered_bytes, to: snapshot
    delegate succeeded?, failed?, stopped?, to: phase
    delegate not_sent?, to: boundary

    # :nodoc:
    def initialize(@snapshot, @boundary, @reused, @cancel_sent, @error,
                   @failure_phase, @schema, @profile, @totals, @extremes)
    end

    # Show the terminal phase and connection boundary without identifiers or error text.
    def inspect(io : IO) : Nil
      io << "CrystalClick::QueryOutcome(" << phase << ", " << boundary << ")"
    end
  end

  # A synchronous Native query failed or stopped. Inspect `outcome` for details.
  class QueryError < Error
    getter outcome : QueryOutcome

    # Wrap the terminal outcome, retaining its underlying error as the cause.
    def initialize(@outcome)
      super("query #{@outcome.phase} (#{@outcome.operation_id})", cause: @outcome.error)
    end
  end

  # Observes an asynchronous query without consuming its rows or packets.
  #
  # ```
  # handle = db.start("SELECT count() FROM numbers(100000)") { |batch| p batch.row_count }
  # current = handle.snapshot
  # until current.terminal?
  #   current = handle.next_snapshot(after: current.sequence, wait: 250.milliseconds)
  #   p current.read_rows
  # end
  # outcome = handle.await
  # ```
  #
  # A slow observer can skip updates. `skipped` counts the missed sequence
  # numbers for that read. `await` waits for cleanup and returns the same
  # terminal outcome to every waiter.
  class QueryHandle
    # :nodoc:
    def initialize(@execution : QueryExecution)
    end

    # Stable local UUID, available even while waiting for a lease.
    def operation_id : String
      @execution.operation_id
    end

    # Read the latest immutable state without network traffic or blocking on IO.
    def snapshot : QuerySnapshot
      @execution.snapshot
    end

    # Wait up to `wait` for a sequence greater than `after`. The sequence can
    # stay unchanged on timeout. `skipped` counts gaps for this observation.
    def next_snapshot(*, after : UInt64, wait : Time::Span) : QuerySnapshot
      @execution.next_snapshot(after: after, wait: wait)
    end

    # Wait for cleanup and read the terminal result, including stop or failure.
    # Repeated calls return the same outcome. Check `QueryOutcome#succeeded?`.
    def await : QueryOutcome
      @execution.await
    end

    # Requests cancellation once. Await the outcome to learn what was observed.
    def cancel : Nil
      @execution.stop(StopReason::Cancelled)
    end

    # Show the local UUID without SQL, connection or server data.
    def inspect(io : IO) : Nil
      io << "CrystalClick::QueryHandle(" << operation_id << ")"
    end
  end
end
