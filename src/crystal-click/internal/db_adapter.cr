require "uri"

# Optional crystal-db driver for the Native client.
#
# Install crystal-db as an application dependency and require
# `"crystal-click/db"`. The base client remains independent of crystal-db.
#
# ```
# DB.open("crystalclick://localhost:9000/default?max_pool_size=4") do |db|
#   count = db.query_one("SELECT toUInt64(42)", as: Int64)
#   db.using_connection do |connection|
#     batch = CrystalClick::Batch.new([CrystalClick::Column.uint64("id", [count.to_u64])])
#     receipt = connection.as(CrystalClick::DBConnection).insert("events", batch, ack: :sync)
#     # Inspect receipt.status before deciding whether to retry.
#   end
# end
# ```
#
# Use `crystalclicks://` for verified TLS, with port 9440 by default.
# The plain scheme uses port 9000. Credentials supplied through a URI require
# TLS when a password is present. Do not log connection URIs or SQL.
#
# The driver accepts unprepared SELECT statements without arguments.
# Results are fully buffered and validated before a DB::ResultSet is returned.
# Integer values must fit Int64. Array and Map results, transactions, prepared
# statements, positional arguments and SQL exec are unsupported. Use the
# explicit S5 insert API for writes and inspect its receipt. The driver never
# retries a query after dispatch or maps failures to DB::ConnectionLost.
module CrystalClick
  # An operation or result type is outside the supported DB profile.
  class DBUnsupportedError < DB::Error
  end

  # A buffered result exceeded the adapter's row, cell or byte budget.
  class DBResultLimitError < DB::Error
  end

  # crystal-db owns the connection pool. Each connection owns one Client,
  # whose single Native lease is used only by this connection.
  class DBConnection < DB::Connection
    # Owns the supplied client until this connection is closed.
    def initialize(@client : Client)
      super(DB::Connection::Options.new(prepared_statements: false, prepared_statements_cache: false))
    end

    # Always rejects prepared statements before dispatch.
    def build_prepared_statement(query) : DB::Statement
      raise DBUnsupportedError.new("prepared statements are unsupported")
    end

    # Builds an unprepared statement; execution accepts SELECT only.
    def build_unprepared_statement(query) : DB::Statement
      DBStatement.new(self, query)
    end

    # Transactions are unsupported by this profile.
    def begin_transaction : DB::Transaction
      raise DBUnsupportedError.new("transactions are unsupported")
    end

    # Explicit S5 operation. Its receipt is returned unchanged, including
    # Unknown after a possible dispatch. crystal-db never retries this call.
    def insert(table : String, batch : Batch, *, ack : InsertAck) : InsertReceipt
      raise DB::Error.new("connection closed") if closed?
      @client.insert(table, batch, ack: ack)
    end

    # Execute one SELECT and return a bounded, validated result. Failures
    # retain the client QueryError and its outcome when applicable.
    def select(sql : String) : DBRows
      raise DB::Error.new("connection closed") if closed?
      request = QueryRequest.new(sql)
      rows = [] of Array(DB::Any)
      bytes = 0_i64
      outcome = @client.query(request) do |batch|
        batch.schema.size.times { |i| DBRows.check_type(batch.schema[i]) }
        if rows.size.to_i64 + batch.row_count > DBRows::MAX_ROWS ||
           (rows.size.to_i64 + batch.row_count) * batch.column_count > DBRows::MAX_CELLS
          raise DBResultLimitError.new("buffered result row or cell limit exceeded")
        end
        batch.each_column do |column|
          bytes += column.payload_bytes
          raise DBResultLimitError.new("buffered result byte limit exceeded") if bytes > DBRows::MAX_BYTES
        end
        batch.row_count.times do |row|
          values = Array(DB::Any).new(batch.column_count) do |column|
            DBRows.convert(batch[column][row])
          end
          rows << values
        end
      end
      schema = outcome.schema || raise DB::Error.new("result schema unavailable")
      schema.size.times { |i| DBRows.check_type(schema[i]) }
      DBRows.new(schema, rows)
    end

    protected def do_close
      @client.close
      super
    end
  end

  # A bounded, fully validated result. No rows are exposed until the Native
  # terminal boundary has been consumed successfully. Budgets account for
  # logical payload bytes, rows and cells, and do not bound process RSS.
  class DBRows
    # Maximum buffered rows, including across Native blocks.
    MAX_ROWS = 100_000_i64
    # Maximum buffered cells, counting nulls.
    MAX_CELLS = 1_000_000_i64
    # Maximum total Native column payload bytes.
    MAX_BYTES = 64 * 1024 * 1024_i64

    # Ordered result schema, including for empty results.
    getter schema : Schema
    # Detached rows in server order.
    getter rows : Array(Array(DB::Any))

    # Construct a result from validated rows.
    def initialize(@schema, @rows)
    end

    # Reject unsupported physical shapes before exposing rows.
    def self.check_type(field : Field) : Nil
      if field.type.offsets?
        raise DBUnsupportedError.new("array and map results are unsupported by this adapter")
      end
    end

    # Convert a supported scalar without silently narrowing integers.
    def self.convert(value) : DB::Any
      case value
      when Nil, Bool, String, Float32, Float64
        value
      when UInt8, UInt16, UInt32, UInt64, UInt128, Int8, Int16, Int32, Int64, Int128
        begin
          value.to_i64
        rescue OverflowError
          raise DBUnsupportedError.new("integer exceeds signed Int64 range")
        end
      else
        raise DBUnsupportedError.new("unsupported result value")
      end
    end
  end

  # Unprepared SELECT statement. SQL exec and bound arguments are rejected.
  class DBStatement < DB::Statement
    protected def perform_query(args : Enumerable) : DB::ResultSet
      args.each { raise DBUnsupportedError.new("statement parameters are unsupported") }
      DBResultSet.new(self, @connection.as(DBConnection).select(@command))
    end

    protected def perform_exec(args : Enumerable) : DB::ExecResult
      raise DBUnsupportedError.new("SQL exec is unsupported; use the explicit insert API")
    end

    # The default DB logger includes the SQL text and arguments.
    protected def emit_log(args : Enumerable) : Nil
    end
  end

  # Cursor over a successfully buffered result. Close it to release its DB lease.
  class DBResultSet < DB::ResultSet
    @row = -1
    @column = 0

    # Associates the cursor with the statement that owns the DB lease.
    def initialize(statement : DB::Statement, @result : DBRows)
      super(statement)
    end

    # Advance to the next row, resetting the column cursor.
    def move_next : Bool
      @row += 1
      @column = 0
      @row < @result.rows.size
    end

    # Number of ordered result fields.
    def column_count : Int32
      @result.schema.size
    end

    # Name of a result field by ordinal.
    def column_name(index : Int32) : String
      @result.schema[index].name
    end

    # Ordinal of the next unread column.
    def next_column_index : Int32
      @column
    end

    # Read the next scalar in the current row.
    def read : DB::Any
      raise DB::Error.new("no current result row") unless @row >= 0 && @row < @result.rows.size
      raise DB::Error.new("no remaining result column") unless @column < column_count
      value = @result.rows[@row][@column]
      @column += 1
      value
    end
  end

  # Builds one logical DB connection from fixed endpoint settings.
  class DBBuilder < DB::ConnectionBuilder
    # Store endpoint settings without opening a socket.
    def initialize(@host : String, @port : Int32?, @database : String, @user : String,
                   @password : String, @tls : Bool)
    end

    # Display only the transport mode, omitting credentials and endpoint details.
    def inspect(io : IO) : Nil
      io << "CrystalClick::DBBuilder(tls=" << @tls << ")"
    end

    # Construct a client owned by one DB connection.
    def build : DB::Connection
      DBConnection.new(Client.new(host: @host, port: @port, database: @database,
        user: @user, password: @password, tls: @tls))
    end
  end

  # Driver registered as `crystalclick` and `crystalclicks`.
  class DBDriver < DB::Driver
    # Force unprepared statements and reject attempts to enable preparation.
    def connection_options(params : HTTP::Params) : DB::Connection::Options
      if params["prepared_statements"]? == "true" || params["prepared_statements"]? == "1"
        raise DBUnsupportedError.new("prepared statements are unsupported")
      end
      DB::Connection::Options.new(prepared_statements: false, prepared_statements_cache: false)
    end

    # Bound the DB pool and disable its connection retry mechanism.
    def pool_options(params : HTTP::Params) : DB::Pool::Options
      options = super
      if options.retry_attempts != 0 && params.has_key?("retry_attempts")
        raise DBUnsupportedError.new("pool retries are unsupported")
      end
      maximum = params.has_key?("max_pool_size") ? options.max_pool_size : 4
      unless maximum > 0 && options.initial_pool_size >= 0 && options.initial_pool_size <= maximum &&
             options.max_idle_pool_size >= 0 && options.max_idle_pool_size <= maximum &&
             options.checkout_timeout.finite? && options.checkout_timeout > 0
        raise DBUnsupportedError.new("invalid bounded pool options")
      end
      options.copy_with(max_pool_size: maximum, retry_attempts: 0)
    end

    # Parse a Native endpoint URI. The secure scheme always enables TLS.
    def connection_builder(uri : URI) : DB::ConnectionBuilder
      tls = uri.scheme == "crystalclicks"
      raise DBUnsupportedError.new("unsupported URI scheme") unless tls || uri.scheme == "crystalclick"
      path = uri.path
      database = path && path != "" && path != "/" ? path.lchop('/') : "default"
      raise DBUnsupportedError.new("invalid database name") unless database.matches?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
      DBBuilder.new(uri.host || "localhost", uri.port, database, uri.user || "default",
        uri.password || "", tls)
    end
  end
end

DB.register_driver "crystalclick", CrystalClick::DBDriver
DB.register_driver "crystalclicks", CrystalClick::DBDriver
