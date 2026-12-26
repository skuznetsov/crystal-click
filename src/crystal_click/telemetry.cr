module CrystalClick
  # Local, bounded metrics and optional asynchronous span export.
  #
  # Metrics are available without an exporter. With a block, each completed
  # operation, attempt or diagnostic also offers an immutable, sanitized span
  # to a bounded queue. A dedicated execution context calls the exporter.
  # A full queue drops the span and leaves the data path free to continue.
  # Exporter exceptions are counted and never escape into the query.
  #
  # ```
  # telemetry = CrystalClick::Telemetry.new(capacity: 128) do |span|
  #   puts "#{span.kind} #{span.status} #{span.duration.total_seconds}s"
  # end
  # db = CrystalClick::Client.new(telemetry: telemetry)
  # # Run queries using db.
  # metrics = telemetry.snapshot
  # puts metrics.operations
  # db.close
  # telemetry.close
  # ```
  #
  # Spans contain no SQL, parameters, credentials, endpoint names or errors.
  # Query and operation IDs are omitted unless `include_query_ids` is enabled.
  # Only canonical UUIDs are included. Use that option only for an authorized
  # exporter. Metrics have fixed enum labels and retain no spans.
  #
  # Call `close` when the telemetry instance is no longer needed. It does not
  # wait for the exporter. An exporter that blocks indefinitely retains its
  # dedicated execution context until it returns.
  class Telemetry
    # The bounded set of operation categories used as metric labels.
    enum Kind
      # A query that returns data.
      Query
      # A write operation.
      Insert
      # An explicitly requested diagnostic operation.
      Diagnostic
    end

    # The transport used for an operation or attempt.
    enum Transport
      # ClickHouse Native protocol.
      Native
      # ClickHouse HTTP protocol.
      Http
    end

    # The local terminal outcome. This does not establish server termination.
    enum Status
      # The client received and delivered a complete response.
      Succeeded
      # The client encountered an error.
      Failed
      # The caller requested cancellation.
      Cancelled
      # The local deadline expired.
      Deadline
      # Another local stop reason ended the operation.
      Stopped
    end

    # Identifies which lifetime a span measures.
    enum Scope
      # The entire application operation, including checkout.
      Operation
      # One dispatched attempt. Attempts do not add to operation totals.
      Attempt
      # An explicit diagnostic operation.
      Diagnostic
    end

    # An immutable export record containing only bounded labels and counters.
    # Durations use the client's monotonic clock. A missing first batch or
    # checkout duration means that the measurement was unavailable.
    struct Span
      # The category of operation.
      getter kind : Kind
      # The protocol used.
      getter transport : Transport
      # The local terminal status.
      getter status : Status
      # The lifetime measured by this span.
      getter scope : Scope
      # Elapsed client time for the measured lifetime.
      getter duration : Time::Span
      # Native acquisition time through dispatch, including connect and Hello.
      # Use `Metrics#pool_wait_seconds` for time in the pool alone.
      getter checkout_wait : Time::Span?
      # Time from the beginning of this lifetime to the first delivered batch.
      getter first_batch : Time::Span?
      # Rows delivered to the application.
      getter rows : UInt64
      # Payload bytes delivered to the application.
      getter bytes : UInt64
      # Number of coalesced updates reported for this lifetime.
      getter coalesced : UInt64
      # The local operation UUID, when ID export is enabled.
      getter operation_id : String?
      # The query UUID, when ID export is enabled and an attempt exists.
      getter query_id : String?
      # The attempt number, when supplied.
      getter attempt_index : Int32?

      # Creates a span. Use `Telemetry#record` to sanitize data before export.
      def initialize(@kind, @transport, @status, @scope, @duration,
                     @checkout_wait, @first_batch, @rows, @bytes, @coalesced,
                     @operation_id, @query_id, @attempt_index)
      end
    end

    # A detached snapshot of cumulative metrics since construction.
    #
    # Counts saturate at `UInt64::MAX`. Operation totals exclude attempts to
    # avoid double counting. Time totals are measured in seconds and include
    # only operation and diagnostic scopes. Pool and exporter metrics are
    # tracked separately. No IDs or request data are retained.
    class Metrics
      # Number of completed operations, including diagnostics.
      getter operations : UInt64
      # Number of recorded attempts.
      getter attempts : UInt64
      # Number of completed diagnostic operations.
      getter diagnostics : UInt64
      # Number of failed operations.
      getter failures : UInt64
      # Number of caller cancellations.
      getter cancellations : UInt64
      # Number of operations stopped by a deadline.
      getter deadlines : UInt64
      # Total delivered rows across operations.
      getter rows : UInt64
      # Total delivered payload bytes across operations.
      getter bytes : UInt64
      # Missed sequence numbers summed over observer reads. Two observers
      # can each report the same gap.
      getter coalesced : UInt64
      # Sum of operation durations in seconds. Concurrent operations overlap.
      getter total_seconds : Float64
      # Number of operations with a first-batch measurement.
      getter first_batch_count : UInt64
      # Sum of first-batch latencies in seconds.
      getter first_batch_seconds : Float64
      # Number of completed checkout attempts, including rejected requests.
      getter pool_checkouts : UInt64
      # Number of checkout attempts that timed out.
      getter pool_timeouts : UInt64
      # Number of checkout attempts rejected by the pool.
      getter pool_rejections : UInt64
      # Sum of checkout wait time in seconds.
      getter pool_wait_seconds : Float64
      # Most recently reported number of queued checkouts.
      getter pool_queue_depth : Int32
      # Highest observed queue depth.
      getter pool_queue_peak : Int32
      # Number of spans dropped due to a full or closed export queue.
      getter export_dropped : UInt64
      # Number of exporter calls that raised an exception.
      getter export_errors : UInt64

      # Number of requested input rows in confirmed INSERT groups across
      # transports. Server-side transformations can alter stored row counts.
      getter confirmed_insert_rows : UInt64

      # Counts delivery receipts separately from local operation status.
      # Use `metrics.insert_count(:native, :unknown)` to alert on writes
      # that need reconciliation. Each buffered group counts once.
      def insert_count(transport : Transport, status : InsertStatus) : UInt64
        @receipts[{transport, status}]? || 0_u64
      end

      # Creates a snapshot. Applications normally use `Telemetry#snapshot`.
      def initialize(@operations, @attempts, @diagnostics, @failures, @cancellations,
                     @deadlines, @rows, @bytes, @coalesced, @total_seconds,
                     @first_batch_count, @first_batch_seconds, @pool_checkouts,
                     @pool_timeouts, @pool_rejections, @pool_wait_seconds,
                     @pool_queue_depth, @pool_queue_peak, @export_dropped,
                     @export_errors, @counts : Hash(Tuple(Kind, Transport, Status, Scope), UInt64),
                     @confirmed_insert_rows, @receipts : Hash(Tuple(Transport, InsertStatus), UInt64))
      end

      # Returns the count for one combination of bounded labels.
      #
      # ```
      # n = metrics.count(CrystalClick::Telemetry::Kind::Query,
      #   CrystalClick::Telemetry::Transport::Native,
      #   CrystalClick::Telemetry::Status::Failed,
      #   CrystalClick::Telemetry::Scope::Operation)
      # ```
      def count(kind : Kind, transport : Transport, status : Status, scope : Scope) : UInt64
        @counts[{kind, transport, status, scope}]? || 0_u64
      end
    end

    @lock = Mutex.new
    @queue : Channel(Span)? = nil
    @closed = false
    @counts = {} of Tuple(Kind, Transport, Status, Scope) => UInt64
    @receipts = {} of Tuple(Transport, InsertStatus) => UInt64
    @confirmed_insert_rows = 0_u64
    @operations = 0_u64
    @attempts = 0_u64
    @diagnostics = 0_u64
    @failures = 0_u64
    @cancellations = 0_u64
    @deadlines = 0_u64
    @rows = 0_u64
    @bytes = 0_u64
    @coalesced = 0_u64
    @total_seconds = 0.0
    @first_batch_count = 0_u64
    @first_batch_seconds = 0.0
    @pool_checkouts = 0_u64
    @pool_timeouts = 0_u64
    @pool_rejections = 0_u64
    @pool_wait_seconds = 0.0
    @pool_queue_depth = 0
    @pool_queue_peak = 0
    @export_dropped = 0_u64
    @export_errors = 0_u64

    # Creates metrics without starting an exporter. Capacity must be between
    # 1 and 65,536 and applies only when a block is supplied.
    #
    # ```
    # telemetry = CrystalClick::Telemetry.new
    # metrics = telemetry.snapshot
    # ```
    def initialize(*, @capacity : Int32 = 256, @include_query_ids : Bool = false)
      raise ArgumentError.new("invalid telemetry capacity") unless 1 <= @capacity <= 65_536
    end

    # Creates metrics and calls the block for exported spans on a dedicated
    # execution context. The block can block or raise without delaying the
    # query. A full queue drops spans and increments `export_dropped`.
    #
    # Enable `include_query_ids` only when the exporter is authorized to
    # receive identifiers. Call `close` to release the exporter after its
    # current callback returns.
    #
    # ```
    # telemetry = CrystalClick::Telemetry.new(capacity: 64) do |span|
    #   puts span.status
    # end
    # telemetry.close
    # ```
    def initialize(*, @capacity : Int32 = 256, @include_query_ids : Bool = false, &exporter : Span ->)
      raise ArgumentError.new("invalid telemetry capacity") unless 1 <= @capacity <= 65_536
      queue = Channel(Span).new(@capacity)
      @queue = queue
      # A separate execution context also protects the data path from an
      # exporter that blocks its system thread or performs CPU-heavy work.
      Fiber::ExecutionContext::Isolated.new("crystal-click-telemetry") do
        export_loop(queue, exporter)
      end
    end

    # Records a sanitized span and updates metrics. Only operation and
    # diagnostic scopes contribute to top-level totals. Attempt spans have
    # their own count and never add rows or time to those totals.
    #
    # Times are client elapsed durations. Supply the first-batch latency from
    # the start of the selected scope, or leave it nil when no batch arrived.
    # Rows and bytes describe delivered payload. IDs are exported only when
    # explicitly enabled and only if they have UUID syntax.
    #
    # ```
    # telemetry.record(CrystalClick::Telemetry::Kind::Query,
    #   CrystalClick::Telemetry::Transport::Http,
    #   CrystalClick::Telemetry::Status::Succeeded, 25.milliseconds,
    #   first_batch: 5.milliseconds, rows: 10_u64, bytes: 80_u64)
    # ```
    def record(kind : Kind, transport : Transport, status : Status, duration : Time::Span, *,
               scope : Scope = Scope::Operation, checkout_wait : Time::Span? = nil,
               first_batch : Time::Span? = nil, rows : UInt64 = 0_u64, bytes : UInt64 = 0_u64,
               coalesced : UInt64 = 0_u64, operation_id : String? = nil,
               query_id : String? = nil, attempt_index : Int32? = nil) : Nil
      # Crystal permits constructing an enum with an arbitrary numeric value.
      # Normalize it before using it as a metric label or exporting it.
      kind = Kind.from_value?(kind.value) || Kind::Query
      transport = Transport.from_value?(transport.value) || Transport::Native
      status = Status.from_value?(status.value) || Status::Failed
      scope = Scope.from_value?(scope.value) || Scope::Operation
      duration = nonnegative(duration)
      checkout_wait = checkout_wait.try { |v| nonnegative(v) }
      first_batch = first_batch.try { |v| nonnegative(v) }
      span = Span.new(kind, transport, status, scope, duration, checkout_wait, first_batch,
        rows, bytes, coalesced, @include_query_ids ? safe_id(operation_id) : nil,
        @include_query_ids ? safe_id(query_id) : nil, attempt_index)
      @lock.synchronize do
        key = {kind, transport, status, scope}
        @counts[key] = add(@counts[key]? || 0_u64, 1_u64)
        if scope.attempt?
          @attempts = add(@attempts, 1_u64)
        else
          @operations = add(@operations, 1_u64)
          @diagnostics = add(@diagnostics, 1_u64) if scope.diagnostic? || kind.diagnostic?
          @failures = add(@failures, 1_u64) if status.failed?
          @cancellations = add(@cancellations, 1_u64) if status.cancelled?
          @deadlines = add(@deadlines, 1_u64) if status.deadline?
          @rows = add(@rows, rows)
          @bytes = add(@bytes, bytes)
          @coalesced = add(@coalesced, coalesced)
          @total_seconds += duration.total_seconds
          if first_batch
            @first_batch_count = add(@first_batch_count, 1_u64)
            @first_batch_seconds += first_batch.total_seconds
          end
        end
        if queue = @queue
          if @closed
            @export_dropped = add(@export_dropped, 1_u64)
          else
            select
            when queue.send(span)
            else
              @export_dropped = add(@export_dropped, 1_u64)
            end
          end
        end
      end
    end

    # Records a terminal Native outcome without retaining its exception,
    # schema, server details, request or parameter values. If an attempt exists,
    # records its span separately from the operation or diagnostic span.
    # `first_batch` measures time from operation start to the first batch.
    #
    # ```
    # telemetry.record(outcome, kind: CrystalClick::Telemetry::Kind::Diagnostic)
    # ```
    def record(outcome : QueryOutcome, kind : Kind = Kind::Query, *, first_batch : Time::Span? = nil) : Nil
      snapshot = outcome.snapshot
      status = if outcome.succeeded?
                 Status::Succeeded
               elsif outcome.failed?
                 Status::Failed
               else
                 case outcome.stop_reason
                 when StopReason::Cancelled then Status::Cancelled
                 when StopReason::Deadline  then Status::Deadline
                 else                            Status::Stopped
                 end
               end
      attempt = snapshot.attempt?
      scope = kind.diagnostic? ? Scope::Diagnostic : Scope::Operation
      record(kind, Transport::Native, status, snapshot.elapsed, scope: scope,
        checkout_wait: snapshot.checkout_duration, first_batch: first_batch,
        rows: snapshot.delivered_rows, bytes: snapshot.delivered_bytes,
        coalesced: snapshot.skipped, operation_id: snapshot.operation_id,
        query_id: attempt.try(&.query_id))
      if attempt
        elapsed = snapshot.since_dispatch || snapshot.elapsed
        before_dispatch = snapshot.elapsed - elapsed
        attempt_first = first_batch.try { |v| v >= before_dispatch ? v - before_dispatch : nil }
        record(kind, Transport::Native, status, elapsed, scope: Scope::Attempt,
          first_batch: attempt_first, rows: snapshot.delivered_rows, bytes: snapshot.delivered_bytes,
          operation_id: snapshot.operation_id, query_id: attempt.query_id, attempt_index: attempt.index)
      end
    end

    # :nodoc:
    # Called once by the terminal receipt owner. Never retain a receipt,
    # exception, table name, or ID. Do not infer delivery from local success.
    def receipt(transport : Transport, receipt : InsertReceipt) : Nil
      return unless Transport.from_value?(transport.value) && InsertStatus.from_value?(receipt.status.value)
      @lock.synchronize do
        key = {transport, receipt.status}
        @receipts[key] = add(@receipts[key]? || 0_u64, 1_u64)
        if receipt.confirmed? && receipt.rows > 0
          @confirmed_insert_rows = add(@confirmed_insert_rows, receipt.rows.to_u64)
        end
      end
    end

    # Records one completed checkout, including timeouts and rejected requests.
    # `queued` is the observed number of waiters at that point and contributes
    # to the high-water mark. A negative wait is treated as zero.
    def checkout(wait : Time::Span, *, timed_out : Bool = false, rejected : Bool = false, queued : Int32 = 0) : Nil
      @lock.synchronize do
        @pool_checkouts = add(@pool_checkouts, 1_u64)
        @pool_timeouts = add(@pool_timeouts, 1_u64) if timed_out
        @pool_rejections = add(@pool_rejections, 1_u64) if rejected
        @pool_wait_seconds += nonnegative(wait).total_seconds
        @pool_queue_peak = Math.max(@pool_queue_peak, queued)
      end
    end

    # Updates the live pool queue depth and its high-water mark. Negative
    # values are treated as zero. Report the new depth whenever it changes.
    def pool_queue(depth : Int32) : Nil
      @lock.synchronize do
        @pool_queue_depth = Math.max(0, depth)
        @pool_queue_peak = Math.max(@pool_queue_peak, @pool_queue_depth)
      end
    end

    # Adds the number of observer updates coalesced since the previous report.
    # Use this for live updates or pass a count to the primitive `record`
    # method. Reporting the same updates through both methods counts them twice.
    def updates_coalesced(count : UInt64 = 1_u64) : Nil
      @lock.synchronize { @coalesced = add(@coalesced, count) }
    end

    # Returns a consistent, detached copy of the cumulative metrics. Later
    # records do not change the returned snapshot.
    #
    # ```
    # metrics = telemetry.snapshot
    # puts "Failures: #{metrics.failures}, dropped spans: #{metrics.export_dropped}"
    # ```
    def snapshot : Metrics
      @lock.synchronize do
        Metrics.new(@operations, @attempts, @diagnostics, @failures, @cancellations,
          @deadlines, @rows, @bytes, @coalesced, @total_seconds, @first_batch_count,
          @first_batch_seconds, @pool_checkouts, @pool_timeouts, @pool_rejections,
          @pool_wait_seconds, @pool_queue_depth, @pool_queue_peak, @export_dropped,
          @export_errors, @counts.dup, @confirmed_insert_rows, @receipts.dup)
      end
    end

    # Stops accepting spans without waiting for the exporter. Metrics continue
    # to accumulate. Pending spans are discarded by the worker after close.
    # Calling this method more than once is safe.
    def close : Nil
      @lock.synchronize do
        return if @closed
        @closed = true
        @queue.try(&.close)
      end
    end

    private def export_loop(queue : Channel(Span), exporter : Proc(Span, Nil)) : Nil
      while span = queue.receive?
        send = @lock.synchronize do
          if @closed
            @export_dropped = add(@export_dropped, 1_u64)
            false
          else
            true
          end
        end
        next unless send
        begin
          exporter.call(span)
        rescue
          @lock.synchronize { @export_errors = add(@export_errors, 1_u64) }
        end
      end
    end

    private def safe_id(value : String?) : String?
      return nil unless value && value.bytesize == 36
      value if /\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/.matches?(value)
    end

    private def nonnegative(value : Time::Span) : Time::Span
      value < Time::Span.zero ? Time::Span.zero : value
    end

    private def add(a : UInt64, b : UInt64) : UInt64
      UInt64::MAX - a < b ? UInt64::MAX : a + b
    end
  end
end
