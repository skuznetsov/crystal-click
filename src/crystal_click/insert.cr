module CrystalClick
  enum InsertAck
    Sync
  end

  enum InsertStatus
    NotSent
    Rejected
    Confirmed
    Unknown
  end

  # One group, one query, at most one dispatch. Rows and blocks describe the
  # requested group. Only Confirmed attests to a successful terminal response.
  class InsertReceipt
    getter status : InsertStatus
    getter ack : InsertAck
    getter rows : Int64
    getter blocks : Int32
    getter outcome : QueryOutcome?
    getter error : Exception?
    delegate confirmed?, rejected?, unknown?, not_sent?, to: status

    # :nodoc:
    def initialize(@status, @ack, @rows, @blocks, @outcome = nil, @error = nil)
    end

    # :nodoc:
    def self.not_sent(ack : InsertAck, error : Exception, rows : Int64 = 0_i64, blocks : Int32 = 0) : self
      new(:not_sent, ack, rows, blocks, error: error)
    end

    def attempt? : AttemptRef?
      @outcome.try(&.attempt?)
    end

    def inspect(io : IO) : Nil
      io << "CrystalClick::InsertReceipt(" << @status << ", " << @ack << ", rows=" << @rows << ", blocks=" << @blocks << ")"
    end
  end

  # :nodoc:
  # Deliberately accept identifiers only. INSERT SELECT, inline input,
  # RETURNING and user-provided SETTINGS cannot enter this exchange.
  struct InsertStatement
    getter sql : String

    def self.quote_table(table : String) : String
      raise ArgumentError.new("invalid insert table") if table.bytesize > QueryRequest::MAX_BYTES
      parts = table.split('.', 3)
      raise ArgumentError.new("expected table or database.table") unless parts.size.in?(1, 2)
      parts.each { |part| validate_name(part) }
      parts.join(".") { |part| "`#{part}`" }
    end

    def self.validate_name(name : String) : Nil
      raise ArgumentError.new("invalid insert identifier") unless name.matches?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
    end

    def self.validate_batch(batch : Batch) : Nil
      raise ArgumentError.new("empty insert batch") if batch.row_count == 0
      names = Set(String).new
      batch.each_column do |col|
        validate_name(col.name)
        raise ArgumentError.new("duplicate insert column") unless names.add?(col.name)
      end
    end

    def initialize(table : String, batch : Batch)
      quoted = self.class.quote_table(table)
      self.class.validate_batch(batch)
      @sql = String.build do |io|
        io << "INSERT INTO " << quoted << " ("
        batch.column_count.times do |i|
          col = batch[i]
          io << ',' unless i.zero?
          io << '`' << col.name << '`'
          raise ArgumentError.new("insert query too long") if io.bytesize > QueryRequest::MAX_BYTES - 8
        end
        io << ") VALUES"
      end
    end
  end

  class Client
    def insert(table : String, batch : Batch, *, ack : InsertAck) : InsertReceipt
      insert_batches(table, [batch], ack: ack)
    end

    def insert_columns(table : String, columns : Array(Column), *, ack : InsertAck) : InsertReceipt
      batch = begin
        Batch.new(columns)
      rescue ex
        return InsertReceipt.not_sent(ack, ex)
      end
      insert(table, batch, ack: ack)
    end

    # :nodoc:
    # Reserve the larger (54459) Native block layout even before checkout.
    def insert_block_bytes(batch : Batch) : Int64
      InsertStatement.validate_batch(batch)
      Native::Writer.block_bytes(batch, @limits, custom_serialization: true)
    end

    # Each group is a single attempt with one final acknowledgement. Retain
    # the ordered batch references even if the caller later changes its array.
    def insert_batches(table : String, batches : Array(Batch), *, ack : InsertAck) : InsertReceipt
      group = batches.dup
      rows = group.sum(0_i64) { |batch| batch.row_count.to_i64 }
      begin
        raise ArgumentError.new("unsupported acknowledgement policy") unless ack.sync?
        raise ArgumentError.new("empty insert group") if group.empty?
        statement = InsertStatement.new(table, group.first)
        schema = group.first.schema
        group.each do |batch|
          raise ArgumentError.new("insert schema changed") unless batch.schema == schema
          raise ArgumentError.new("empty insert batch") if batch.row_count == 0
          Native::Writer.block_bytes(batch, @limits, custom_serialization: true)
        end
      rescue ex
        return InsertReceipt.not_sent(ack, ex, rows, group.size)
      end

      state = QueryExecution.new
      exchange = Native::InsertExchange.new(state, group)
      with_lease(state, Native::Protocol::REVISION, @query_timeout) do |connection, attempt|
        exchange.run(connection.wire, connection.tcp, attempt, statement)
      end
      outcome = state.await
      status = if outcome.not_sent?
                 InsertStatus::NotSent
               elsif outcome.boundary.end_of_stream?
                 InsertStatus::Confirmed
               elsif exchange.refused?
                 InsertStatus::Rejected
               else
                 InsertStatus::Unknown
               end
      InsertReceipt.new(status, ack, rows, group.size, outcome, exchange.server_error || outcome.error)
    end
  end
end
