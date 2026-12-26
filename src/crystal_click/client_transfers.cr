module CrystalClick
  # A lazy one-shot Native SELECT. Construction never dispatches SQL. The first
  # call to `each` or `Transfer.run` owns the query until completion or early
  # exit. A slow sink holds the read lease and counts toward query_timeout.
  # Prefer a separate client for INSERTs when streaming between servers.
  class QuerySource < BatchSource
    # Terminal query evidence, including after early exit. Nil before execution
    # or if request preparation failed. Retain the report for sink evidence.
    getter outcome : QueryOutcome?

    # :nodoc:
    getter client : Client

    # Capture trusted SQL or an immutable request with bound parameters.
    def initialize(@client : Client, @sql : Client::Source)
    end

    # The first delivered schema or the terminal header on an empty result.
    def schema : Schema?
      @schema || @outcome.try(&.schema)
    end

    @schema : Schema?

    protected def produce(& : Batch, BatchPosition -> Nil) : Nil
      rows = 0_u64
      observe = ->(outcome : QueryOutcome) do
        @outcome = outcome
        nil
      end
      @client.execute_source(@sql, observe) do |batch|
        @schema ||= batch.schema
        yield batch, BatchPosition.new(rows)
        rows += batch.row_count.to_u64
      end
    end
  end

  class Client
    # :nodoc:
    # A nonlocal break bypasses the normal query return. Read the frozen
    # outcome in ensure after with_lease has retired or released the connection.
    def execute_source(sql : Source, observe : Proc(QueryOutcome, Nil), & : Batch ->) : Nil
      state, request = prepare(sql)
      begin
        run(state, request) { |batch| yield batch }
        result(state)
      ensure
        observe.call(state.await)
      end
    end
  end

  # A transfer receipt retaining the complete original synchronous acknowledgement.
  # Use `insert` for attempt identity and protocol details. A query ID alone
  # cannot confirm application or authorize replay.
  class InsertBatchReceipt < BatchReceipt
    # The original acknowledgement, requested row count and attempt details.
    getter insert : InsertReceipt

    # Preserve the original status, query ID and cause without reinterpreting
    # an unknown outcome as a refusal.
    def initialize(@insert : InsertReceipt)
      status = case @insert.status
               in .not_sent?  then BatchStatus::NotSent
               in .rejected?  then BatchStatus::Rejected
               in .confirmed? then BatchStatus::Confirmed
               in .unknown?   then BatchStatus::Unknown
               end
      super(status, @insert.query_id, @insert.error)
    end
  end

  # Send one synchronous INSERT per nonempty batch over Native or HTTP.
  # Each receipt stands on its own. The first failure stops `Transfer.run`.
  # Acknowledged earlier groups are never automatically repeated or undone.
  class InsertSink < BatchSink
    # Bind a table or database.table. Supply a schema to reject incompatible
    # sources locally. The Native server sample is still checked per INSERT.
    def initialize(@client : Client | HTTPClient, @table : String, *, @ack : InsertAck, @schema : Schema? = nil)
      InsertStatement.quote_table(@table)
      raise ArgumentError.new("expected a synchronous INSERT") unless @ack.sync?
    end

    # An explicit input contract or the first submitted batch's ordered schema.
    def schema : Schema?
      @schema
    end

    # :nodoc:
    def check_source(source : BatchSource) : Nil
      if source.is_a?(QuerySource) && source.client.same?(@client) && source.client.pool_stats.capacity < 2
        raise TransferError.new("a streaming SELECT and INSERT need separate clients or two leases")
      end
    end

    # Retain server receipts even for rejected and uncertain writes. Direct
    # callers must inspect each receipt before presenting another batch.
    def accept(batch : Batch) : InsertBatchReceipt
      if @schema && batch.schema != @schema
        error = TransferError.new("insert sink schema mismatch")
        return InsertBatchReceipt.new(InsertReceipt.not_sent(@ack, error, batch.row_count.to_i64, 1))
      end
      @schema ||= batch.schema
      InsertBatchReceipt.new(@client.insert(@table, batch, ack: @ack))
    end
  end
end
