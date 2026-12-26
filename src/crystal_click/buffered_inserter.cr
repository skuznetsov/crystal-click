module CrystalClick
  # Admission was attempted after the buffered inserter began closing.
  class BufferedInsertClosedError < Error
  end

  # The admission deadline elapsed before a group could accept the batch.
  # No batch was admitted by that call.
  class BufferedInsertTimeoutError < Error
  end

  # One indivisible batch exceeds the configured row or encoded-byte limit.
  class BufferedInsertLimitError < Error
  end

  # All batches in a group share the same terminal receipt. Keeping a ticket
  # retains only the receipt and its notification, not the submitted batches.
  class BufferedInsertTicket
    @lock = Mutex.new
    @done = Channel(Nil).new
    @receipt : InsertReceipt?

    private def initialize
    end

    # :nodoc:
    # Only the group keeps the completion capability.
    def self.pending : Tuple(BufferedInsertTicket, Proc(InsertReceipt, Nil))
      ticket = new
      {ticket, ->(receipt : InsertReceipt) { ticket.resolve(receipt) }}
    end

    # Read the shared group receipt without waiting. Returns nil while pending.
    def receipt? : InsertReceipt?
      @lock.synchronize { @receipt }
    end

    # Wait for the group to finish. All admissions in a group share one receipt.
    def await : InsertReceipt
      @done.receive?
      @lock.synchronize { @receipt.not_nil! }
    end

    protected def resolve(receipt : InsertReceipt) : Nil
      @lock.synchronize do
        raise "insert ticket resolved twice" if @receipt
        @receipt = receipt
        @done.close
      end
    end
  end

  # Counts cover work admitted before the flush or close barrier.
  record BufferedInsertDrain, remaining_groups : Int32, remaining_batches : Int32,
    remaining_rows : Int64, timed_out : Bool do
    # True when the barrier returned before all previously admitted groups
    # finished. Outstanding work continues in the background.
    def timed_out? : Bool
      timed_out
    end
  end

  # Bounded group builder and single background writer. The pending-group
  # bound includes the group being written, queued groups, and the open group.
  class BufferedInserter
    private class Group
      getter sequence : Int64
      getter started = Time.instant
      getter batches = [] of Batch
      getter ticket : BufferedInsertTicket
      @resolve : Proc(InsertReceipt, Nil)
      property rows = 0_i64
      property bytes = 0_i64

      def initialize(@sequence : Int64)
        @ticket, @resolve = BufferedInsertTicket.pending
      end

      def resolve(receipt : InsertReceipt) : Nil
        @resolve.call(receipt)
      end

      def add(batch : Batch, charge : Int64) : Nil
        @batches << batch
        @rows += batch.row_count
        @bytes += charge
      end
    end

    @lock = Mutex.new
    @changed = Channel(Nil).new
    @forming : Group?
    @ready = [] of Group
    @active : Group?
    @schema : Schema?
    @last_sequence = 0_i64
    @completed = 0_i64
    @closing = false
    @charge : Proc(Batch, Int64)
    @writer : Proc(Array(Batch), InsertReceipt)

    # Create a single background writer for the table. Only synchronous
    # acknowledgement is accepted. Limits apply to each group and to the
    # number of pending groups, including the active and forming groups.
    def initialize(client : Client, table : String, *, ack : InsertAck,
                   max_rows : Int32 = 100_000, max_bytes : Int64 = 16_i64 * 1024 * 1024,
                   max_age : Time::Span = 1.second, max_pending_groups : Int32 = 4)
      initialize(table, ack: ack, max_rows: max_rows, max_bytes: max_bytes,
        max_age: max_age, max_pending_groups: max_pending_groups,
        charge: ->(batch : Batch) { client.insert_block_bytes(batch) }) do |batches|
        client.insert_batches(table, batches, ack: ack)
      end
    end

    # :nodoc:
    # The injected charge and writer allow deterministic tests without a server.
    def initialize(table : String, *, @ack : InsertAck, @max_rows : Int32,
                   @max_bytes : Int64, @max_age : Time::Span, @max_pending_groups : Int32,
                   @charge : Proc(Batch, Int64), &writer : Array(Batch) -> InsertReceipt)
      InsertStatement.quote_table(table)
      raise ArgumentError.new("buffered inserts require synchronous acknowledgement") unless @ack.sync?
      raise ArgumentError.new("max_rows must be positive") unless @max_rows > 0
      raise ArgumentError.new("max_bytes must be positive") unless @max_bytes > 0
      raise ArgumentError.new("max_age must be positive") unless @max_age > Time::Span.zero
      raise ArgumentError.new("max_pending_groups must be positive") unless @max_pending_groups > 0
      @writer = writer
      spawn { work }
    end

    # Omit the target table and queued payloads from diagnostic output.
    def inspect(io : IO) : Nil
      io << "CrystalClick::BufferedInserter"
    end

    # A batch is indivisible. Charge Native headers including the 54459 flags.
    # Admission can wait for capacity and never implies dispatch.
    def enqueue(batch : Batch, *, timeout : Time::Span = 30.seconds) : BufferedInsertTicket
      check_timeout(timeout)
      charge = @charge.call(batch)
      raise ArgumentError.new("insert batch must contain rows") if batch.row_count <= 0
      raise BufferedInsertLimitError.new("batch exceeds buffered insert limits") if batch.row_count > @max_rows || charge > @max_bytes
      raise ArgumentError.new("invalid insert block byte charge") if charge <= 0
      deadline = Time.instant + timeout
      waited = false

      loop do
        signal = nil.as(Channel(Nil)?)
        ticket = @lock.synchronize do
          raise BufferedInsertClosedError.new("buffered inserter is closed") if @closing
          if schema = @schema
            raise ArgumentError.new("buffered insert schema changed") unless schema == batch.schema
          end
          if waited && Time.instant >= deadline
            raise BufferedInsertTimeoutError.new("buffered insert admission timed out")
          end
          if group = @forming
            if group.started.elapsed >= @max_age ||
               batch.row_count.to_i64 > @max_rows.to_i64 - group.rows ||
               charge > @max_bytes - group.bytes
              seal
            end
          end
          group = @forming
          if !group && pending_count < @max_pending_groups
            @last_sequence += 1
            group = Group.new(@last_sequence)
            @forming = group
          end
          if group
            @schema ||= batch.schema
            group.add(batch, charge)
            seal if group.rows == @max_rows || group.bytes == @max_bytes
            notify
            group.ticket
          else
            signal = @changed
            nil
          end
        end
        return ticket if ticket
        waited = true
        wait_for_change(signal.not_nil!, deadline)
      end
    end

    # Seal the open group and wait for all work admitted before this call.
    def flush(*, timeout : Time::Span = 30.seconds) : BufferedInsertDrain
      check_timeout(timeout)
      target = @lock.synchronize do
        seal
        @last_sequence
      end
      drain(target, timeout)
    end

    # Stop admission immediately. A timeout leaves the writer running and a
    # subsequent close or flush can join the same work.
    def close(*, timeout : Time::Span = 30.seconds) : BufferedInsertDrain
      check_timeout(timeout)
      target = @lock.synchronize do
        @closing = true
        seal
        notify
        @last_sequence
      end
      drain(target, timeout)
    end

    private def check_timeout(timeout : Time::Span) : Nil
      raise ArgumentError.new("timeout must be nonnegative") if timeout < Time::Span.zero
    end

    # All helpers below that touch the queue run under @lock.
    private def pending_count : Int32
      @ready.size + (@active ? 1 : 0) + (@forming ? 1 : 0)
    end

    private def notify : Nil
      @changed.close
      @changed = Channel(Nil).new
    end

    private def seal : Nil
      if group = @forming
        @ready << group
        @forming = nil
        notify
      end
    end

    private def wait_for_change(signal : Channel(Nil), deadline : Time::Instant) : Nil
      remaining = deadline - Time.instant
      raise BufferedInsertTimeoutError.new("buffered insert admission timed out") if remaining <= Time::Span.zero
      select
      when signal.receive?
      when timeout(remaining)
        raise BufferedInsertTimeoutError.new("buffered insert admission timed out")
      end
    end

    private def drain(target : Int64, timeout : Time::Span) : BufferedInsertDrain
      deadline = Time.instant + timeout
      loop do
        signal = nil.as(Channel(Nil)?)
        result = @lock.synchronize do
          if @completed >= target || Time.instant >= deadline
            groups = 0
            batches = 0
            rows = 0_i64
            {@active, @forming}.each do |group|
              next unless group && group.sequence <= target
              groups += 1
              batches += group.batches.size
              rows += group.rows
            end
            @ready.each do |group|
              next if group.sequence > target
              groups += 1
              batches += group.batches.size
              rows += group.rows
            end
            BufferedInsertDrain.new(groups, batches, rows, @completed < target)
          else
            signal = @changed
            nil
          end
        end
        return result if result
        remaining = deadline - Time.instant
        if remaining > Time::Span.zero
          select
          when signal.not_nil!.receive?
          when timeout(remaining)
          end
        end
      end
    end

    private def work : Nil
      loop do
        group = nil.as(Group?)
        signal = nil.as(Channel(Nil)?)
        delay = nil.as(Time::Span?)
        finished = false
        @lock.synchronize do
          if forming = @forming
            seal if forming.started.elapsed >= @max_age
          end
          if !@ready.empty?
            group = @ready.shift
            @active = group
            notify
          elsif @closing && !@forming
            finished = true
          else
            signal = @changed
            delay = @forming.try { |forming| @max_age - forming.started.elapsed }
          end
        end
        return if finished
        if current = group
          receipt = begin
            @writer.call(current.batches)
          rescue ex
            # A writer that raises may already have dispatched data.
            InsertReceipt.new(InsertStatus::Unknown, @ack, current.rows, current.batches.size, error: ex)
          end
          current.resolve(receipt)
          @lock.synchronize do
            @active = nil
            @completed = current.sequence
            notify
          end
        elsif changed = signal
          if duration = delay
            if duration > Time::Span.zero
              select
              when changed.receive?
              when timeout(duration)
              end
            end
          else
            changed.receive?
          end
        end
      end
    end
  end

  class Client
    # Groups pending batches by rows, encoded bytes and age. The producer
    # queue is bounded by `max_pending_groups`. Drain with `close` before
    # closing this client and inspect the receipt of each distinct ticket.
    def inserter(table : String, *, ack : InsertAck, max_rows : Int32 = 100_000,
                 max_bytes : Int64 = 16_i64 * 1024 * 1024, max_age : Time::Span = 1.second,
                 max_pending_groups : Int32 = 4) : BufferedInserter
      BufferedInserter.new(self, table, ack: ack, max_rows: max_rows, max_bytes: max_bytes,
        max_age: max_age, max_pending_groups: max_pending_groups)
    end
  end
end
