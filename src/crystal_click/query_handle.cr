module CrystalClick
  enum QueryPhase
    Queued
    Acquiring
    Sending
    AwaitingResponse
    Streaming
    Draining
    Succeeded
    Failed
    Stopped

    def terminal? : Bool
      succeeded? || failed? || stopped?
    end
  end

  enum StopReason
    Cancelled
    Deadline
    ConsumerBreak
    ClientClosed
  end

  # Evidence about the exchange, independent of the local delivery outcome.
  enum QueryBoundary
    NotSent
    Unknown
    EndOfStream
    ServerException
  end

  record AttemptRef, operation_id : String, query_id : String, index : Int32,
    host : String, port : Int32, tls : Bool, database : String, user : String,
    dispatched_at : Time, server : Native::ServerInfo,
    protocol_revision : UInt64 = Native::Protocol::REVISION

  # Input counters are optional Native progress deltas accumulated for this
  # attempt. Delivery counts completed batch or row callbacks.
  record QuerySnapshot, operation_id : String, sequence : UInt64, phase : QueryPhase,
    attempt : AttemptRef?, stop_reason : StopReason?, elapsed : Time::Span,
    checkout_duration : Time::Span?, since_dispatch : Time::Span?,
    progress_age : Time::Span?, read_rows : UInt64?, read_bytes : UInt64?,
    estimated_rows : UInt64?, written_rows : UInt64?, written_bytes : UInt64?,
    delivered_rows : UInt64, delivered_bytes : UInt64, consumer_busy : Bool,
    consumer_time : Time::Span, skipped : UInt64 do
    delegate terminal?, to: phase

    def attempt? : AttemptRef?
      attempt
    end

    def consumer_busy? : Bool
      consumer_busy
    end

    # Consumption is inline. No second queue can accumulate decoded data.
    def queued_bytes : UInt64
      0_u64
    end
  end

  class QueryOutcome
    getter snapshot : QuerySnapshot
    getter boundary : QueryBoundary
    getter? reused : Bool
    getter? cancel_sent : Bool
    getter error : Exception?
    getter failure_phase : QueryPhase?
    getter schema : Schema?
    getter profile : Native::ProfileInfo?
    getter totals : Batch?
    getter extremes : Batch?

    delegate phase, operation_id, attempt?, stop_reason, delivered_rows, delivered_bytes, to: snapshot
    delegate succeeded?, failed?, stopped?, to: phase
    delegate not_sent?, to: boundary

    # :nodoc:
    def initialize(@snapshot, @boundary, @reused, @cancel_sent, @error,
                   @failure_phase, @schema, @profile, @totals, @extremes)
    end

    def inspect(io : IO) : Nil
      io << "CrystalClick::QueryOutcome(" << phase << ", " << boundary << ")"
    end
  end

  class QueryError < Error
    getter outcome : QueryOutcome

    def initialize(@outcome)
      super("query #{@outcome.phase} (#{@outcome.operation_id})", cause: @outcome.error)
    end
  end

  # An observer and cancellation capability. No row or packet access.
  class QueryHandle
    # :nodoc:
    def initialize(@execution : QueryExecution)
    end

    delegate operation_id, snapshot, next_snapshot, await, to: @execution

    def cancel : Nil
      @execution.stop(StopReason::Cancelled)
    end

    def inspect(io : IO) : Nil
      io << "CrystalClick::QueryHandle(" << operation_id << ")"
    end
  end
end
