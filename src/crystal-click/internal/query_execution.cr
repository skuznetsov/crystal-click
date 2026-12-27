module CrystalClick
  # :nodoc:
  # One owner drives the exchange. Observers share only the state behind
  # @lock. Closing a signal broadcasts without waiting for any observer.
  class QueryExecution
    getter operation_id = UUID.random.to_s
    getter stop_signal = Channel(Nil).new
    getter done = Channel(Nil).new
    @lock = Mutex.new
    @changed : Channel(Nil)?
    @sequence = 0_u64
    @phase = QueryPhase::Queued
    @decision : QueryPhase?
    @outcome : QueryOutcome?
    @reason : StopReason?
    @error : Exception?
    @failure_phase : QueryPhase?
    @attempt : AttemptRef?
    @socket : TCPSocket?
    @started = Time.instant
    @deadline : Time::Instant?
    @acquiring : Time::Instant?
    @dispatch : Time::Instant?
    @last_progress : Time::Instant?
    @progress : Native::Progress?
    @completed_prefix : Int32?
    @delivered_rows = 0_u64
    @delivered_bytes = 0_u64
    @busy_since : Time::Instant?
    @consumer_time = Time::Span.zero

    @first_batch : Time::Span?

    def initialize(@telemetry : Telemetry? = nil)
    end

    # Owner-only response fields. Published together at completion.
    property boundary = QueryBoundary::NotSent
    property reused = false
    property cancel_sent = false
    property profile : Native::ProfileInfo?
    property totals : Batch?
    property extremes : Batch?
    getter schema : Schema?

    def observe_schema(schema : Schema) : Nil
      if (previous = @schema) && previous != schema
        raise Native::ProtocolError.new("Native result schema changed")
      end
      @schema ||= schema
    end

    def snapshot : QuerySnapshot
      @lock.synchronize { @outcome.try(&.snapshot) || current }
    end

    def next_snapshot(*, after : UInt64, wait : Time::Span) : QuerySnapshot
      raise ArgumentError.new("negative wait") if wait < Time::Span.zero
      signal = @lock.synchronize do
        @changed ||= Channel(Nil).new if !@outcome && @sequence <= after && wait > Time::Span.zero
      end
      if signal
        select
        when signal.receive?
        when timeout(wait)
        end
      end
      result = snapshot
      missed = result.sequence > after ? result.sequence - after - 1 : 0_u64
      @telemetry.try(&.updates_coalesced(missed)) if missed > 0
      result.copy_with(skipped: missed)
    end

    def await : QueryOutcome
      @done.receive?
      @lock.synchronize { @outcome.not_nil! }
    end

    def advance(phase : QueryPhase) : Bool
      @lock.synchronize do
        return false if @decision
        @acquiring = Time.instant if phase.acquiring?
        publish(phase) unless phase == @phase
        true
      end
    end

    # Establish the same monotonic deadline for checkout, transport and dispatch.
    def start_deadline(timeout : Time::Span) : Nil
      @lock.synchronize { @deadline = @started + timeout }
    end

    def remaining : Time::Span
      @lock.synchronize { @deadline.try { |deadline| deadline - Time.instant } || Time::Span.zero }
    end

    def expire_if_due : Nil
      @lock.synchronize { expire_locked }
    end

    private def expire_locked : Nil
      if !@decision && (deadline = @deadline) && Time.instant >= deadline
        @decision = QueryPhase::Stopped
        @reason = StopReason::Deadline
        @stop_signal.close
        publish(QueryPhase::Draining)
      end
    end

    def dispatch(attempt : AttemptRef) : Bool
      @lock.synchronize do
        expire_locked
        return false if @decision
        @attempt = attempt
        @dispatch = Time.instant
        @boundary = QueryBoundary::Unknown
        publish(QueryPhase::Sending)
        true
      end
    end

    def progress(delta : Native::Progress) : Nil
      @lock.synchronize do
        if p = @progress
          delta = Native::Progress.new(p.rows + delta.rows, p.bytes + delta.bytes,
            p.total_rows + delta.total_rows, p.written_rows + delta.written_rows,
            p.written_bytes + delta.written_bytes)
        end
        @progress = delta
        @last_progress = Time.instant
        publish(@phase)
      end
    end

    def begin_delivery : Bool
      @lock.synchronize do
        return false if @decision
        @completed_prefix = nil
        @first_batch ||= @started.elapsed
        @busy_since = Time.instant
        publish(QueryPhase::Streaming)
        true
      end
    end

    # Owner-only. A row consumer can stop between two rows in one block.
    def each_row(batch : Batch, & : Int32 ->) : Nil
      @completed_prefix = 0
      batch.row_count.times do |index|
        break if decided?
        yield index
        @completed_prefix = index + 1
      end
    end

    def end_delivery(batch : Batch, completed : Bool) : Nil
      count = @completed_prefix || (completed ? batch.row_count : 0)
      bytes = 0_u64
      if count > 0
        batch.each_column do |col|
          bytes += (count == batch.row_count ? col.payload_bytes : col.prefix_bytes(count)).to_u64
        end
      end
      @lock.synchronize do
        @consumer_time += Time.instant - @busy_since.not_nil!
        @busy_since = nil
        @delivered_rows += count.to_u64
        @delivered_bytes += bytes
        publish(@phase)
      end
    end

    def stop(reason : StopReason) : Nil
      decide(QueryPhase::Stopped, reason: reason)
    end

    def fail(error : Exception) : Nil
      decide(QueryPhase::Failed, error: error)
    end

    def succeed : Nil
      decide(QueryPhase::Succeeded)
    end

    def decided? : Bool
      @lock.synchronize { !@decision.nil? }
    end

    def successful? : Bool
      @lock.synchronize { @decision == QueryPhase::Succeeded }
    end

    # The watchdog may close only the raw transport of a losing exchange.
    # It never touches SSL state or writes to the protocol.
    def attach(socket : TCPSocket) : Bool
      @lock.synchronize do
        return false if @decision
        @socket = socket
        true
      end
    end

    def watch(deadline : Time::Span, cleanup : Time::Span) : Nil
      remaining = deadline - (Time.instant - @started)
      select
      when @done.receive? then return
      when @stop_signal.receive?
      when timeout(Math.max(remaining, Time::Span.zero))
        stop(StopReason::Deadline)
      end
      select
      when @done.receive? then return
      when timeout(cleanup)
        socket = @lock.synchronize { @socket if @decision.try { |d| !d.succeeded? } }
        socket.try(&.close)
      end
    rescue IO::Error
      # The owner can retire the same transport concurrently.
    end

    def finish(kind : Telemetry::Kind = Telemetry::Kind::Query) : Nil
      outcome = @lock.synchronize do
        return if @outcome
        @socket = nil
        publish(@decision.not_nil!)
        @outcome = QueryOutcome.new(current, @boundary, @reused, @cancel_sent, @error,
          @failure_phase, @schema, @profile, @totals, @extremes)
      end
      begin
        @telemetry.try(&.record(outcome, kind, first_batch: @first_batch))
      ensure
        @done.close
      end
    end

    private def decide(phase : QueryPhase, reason : StopReason? = nil, error : Exception? = nil) : Nil
      @lock.synchronize do
        return if @decision
        @decision = phase
        @reason = reason
        @error = error
        @failure_phase = @phase if error
        @stop_signal.close unless phase.succeeded?
        publish(QueryPhase::Draining)
      end
    end

    private def publish(phase : QueryPhase) : Nil
      @phase = phase
      @sequence += 1
      @changed.try(&.close)
      @changed = nil
    end

    private def current : QuerySnapshot
      now = Time.instant
      p = @progress
      estimate = p.try(&.total_rows)
      busy = @busy_since
      QuerySnapshot.new(@operation_id, @sequence, @phase, @attempt, @reason,
        now - @started, @acquiring.try { |t| (@dispatch || now) - t }, @dispatch.try { |t| now - t },
        @last_progress.try { |t| now - t }, p.try(&.rows), p.try(&.bytes),
        estimate == 0 ? nil : estimate, p.try(&.written_rows), p.try(&.written_bytes),
        @delivered_rows, @delivered_bytes, !busy.nil?,
        @consumer_time + (busy ? now - busy : Time::Span.zero), 0_u64)
    end
  end
end
