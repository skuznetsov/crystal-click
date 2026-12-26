require "http/client"
require "uri"
require "json"

module CrystalClick
  # An HTTP transport or server failure. A dispatched request may have reached
  # the server even if no response was received. The query ID can be used for
  # an authorized investigation of the attempt.
  class HTTPError < Error
    # Unique ID assigned to this dispatch.
    getter query_id : String
    # Stage at which the exchange failed.
    getter phase : Symbol
    # HTTP status when one was received.
    getter status : Int32?
    # ClickHouse error code when supplied by the server.
    getter server_code : Int32?
    # True when the request may have been sent.
    getter dispatched : Bool

    # Construct an exchange error with its safe identity and optional cause.
    def initialize(@query_id : String, @phase : Symbol, @dispatched : Bool,
                   @status : Int32? = nil, *, @server_code : Int32? = nil, cause : Exception? = nil)
      super("HTTP query #{@query_id} failed in #{@phase}", cause: cause)
    end
  end

  # Identity and delivered row count of a successfully completed HTTP query.
  record HTTPResult, operation_id : String, query_id : String, rows : UInt64

  # A one-exchange-per-socket ClickHouse HTTP client. Responses are buffered
  # within explicit byte and block limits and validated before callbacks run.
  # HTTPS verifies the peer and hostname. Passwords require HTTPS.
  #
  # ```
  # client = CrystalClick::HTTPClient.new(host: "localhost")
  # result = client.query("SELECT toUInt64(number) AS n FROM numbers(3)") do |batch|
  #   puts batch["n"][0] if batch.row_count > 0
  # end
  # puts result.rows
  # ```
  class HTTPClient
    # A trusted SELECT or an explicit, prevalidated request.
    alias Source = String | QueryRequest

    # Configure a fixed endpoint and positive network deadlines.
    # `connect_timeout` covers DNS and all TCP addresses together within
    # the query deadline. A stalled OS lookup keeps one of eight shared
    # slots until it returns. Plain IP literals bypass DNS. Set
    # `ca_file` to trust a private CA. `max_response_bytes` bounds the complete
    # response body. The same allowance independently caps expanded Native
    # buffer charges across all blocks, including temporary and ownership
    # copies. Both representations can coexist. These limits do not bound
    # process RSS or batches retained by other requests. `max_blocks` limits
    # the number of blocks. A consumer must bound its own retention.
    def initialize(*, @host : String = "localhost", port : Int32? = nil,
                   @tls : Bool = false, @ca_file : String? = nil,
                   @user : String = "default", @password : String = "", @database : String = "default",
                   @connect_timeout : Time::Span = 5.seconds, @io_timeout : Time::Span = 30.seconds,
                   @query_timeout : Time::Span = 60.seconds, @limits : Native::Limits = Native::Limits.new,
                   @max_response_bytes : Int64 = 64_i64 * 1024 * 1024,
                   @max_blocks : Int32 = 4096, @telemetry : Telemetry? = nil)
      @port = port || (@tls ? 8443 : 8123)
      raise ArgumentError.new("expected a hostname or IP address") if @host.empty? || @host.matches?(/[\s\x00-\x1f\x7f\/@?#]/)
      raise ArgumentError.new("invalid port") unless (1..65535).includes?(@port)
      raise ArgumentError.new("invalid HTTP credentials") if @user.empty? || {@user, @password}.any? { |v| v.matches?(/[\x00-\x1f\x7f]/) }
      raise ArgumentError.new("Cloud endpoints require TLS") if !@tls && (@host.downcase.rstrip('.') == "clickhouse.cloud" || @host.downcase.rstrip('.').ends_with?(".clickhouse.cloud"))
      raise ArgumentError.new("password requires TLS") unless @tls || @password.empty?
      raise ArgumentError.new("ca_file requires TLS") if @ca_file && !@tls
      raise ArgumentError.new("timeouts must be positive") unless {@connect_timeout, @io_timeout, @query_timeout}.all? { |t| t > Time::Span.zero }
      raise ArgumentError.new("response budgets must be positive") unless @max_response_bytes > 0 && @max_blocks > 0
    end

    # Render the client without credentials or connection details.
    def inspect(io : IO) : Nil
      io << "CrystalClick::HTTPClient(tls=" << @tls << ")"
    end

    # Execute a SELECT once and deliver owned Native batches after validating
    # the complete response. A failed exchange or Native decode raises
    # HTTPError. Unsupported types and malformed blocks report the original
    # cause, HTTP status and dispatched ID. A conflicting trailer invalidates
    # the entire response. Exceptions from the consumer propagate unchanged.
    # An empty body produces zero callbacks only when the server summary
    # confirms zero result rows. A missing or invalid summary fails the exchange.
    # Captured diagnostic requests are unsupported. ClickHouse accepts
    # parameters in the URL. Protect proxy and access logs accordingly.
    # The deadline bounds network IO. Decoding and callback time are separate.
    def query(sql : Source, &consumer : Batch ->) : HTTPResult
      request = sql.is_a?(String) ? QueryRequest.new(sql, nil) : sql
      raise ArgumentError.new("HTTP capture is unsupported") if request.capture
      operation_id = UUID.random.to_s
      query_id = UUID.random.to_s
      started = Time.instant
      rows = 0_u64
      bytes = 0_u64
      first_batch : Time::Span? = nil
      dispatch = nil.as(Time::Instant?)
      status = Telemetry::Status::Failed
      begin
        params = base_params(query_id)
        params["readonly"] = "2"
        request.parameters.each do |name, value|
          # Native parameter values are SQL-quoted escaped text. HTTP expects
          # the escaped text itself as the URL parameter.
          inner = value.byte_slice(1, value.bytesize - 2)
          params["param_#{name}"] = inner.gsub("\\\\", "\\").gsub("\\'", "'")
        end
        body = exchange(params, request.sql.to_slice, query_id, result_format: true) { dispatch = Time.instant }
        # Validate every block before exposing any data. The response and block
        # count are bounded independently of Native's per-block allocation limits.
        budget = Native::AllocationBudget.new(@max_response_bytes)
        reader = Native::Reader.new(body, @limits, allocation_budget: budget)
        batches = [] of Batch
        begin
          until reader.buffered_end?
            raise Native::LimitError.new("HTTP block limit exceeded") if batches.size >= @max_blocks
            batch = reader.read || raise Native::FormatError.new("missing HTTP Native block")
            batches << batch
          end
        rescue ex : Native::FormatError | UnsupportedFormatError
          if ex.is_a?(Native::FormatError) && !ex.is_a?(Native::LimitError) && (code = legacy_error_code(body))
            raise HTTPError.new(query_id, :server, true, 200, server_code: code, cause: ex)
          end
          raise HTTPError.new(query_id, :decode, true, 200, cause: ex)
        end
        batches.each do |batch|
          first_batch ||= Time.instant - started
          consumer.call(batch)
          rows += batch.row_count.to_u64
          batch.each_column { |column| bytes += column.payload_bytes.to_u64 }
        end
        status = Telemetry::Status::Succeeded
        HTTPResult.new(operation_id, query_id, rows)
      rescue ex : HTTPError
        status = Telemetry::Status::Deadline if ex.phase == :deadline
        raise ex
      ensure
        observe(Telemetry::Kind::Query, status, operation_id, query_id, started, dispatch, rows, bytes, first_batch)
      end
    end

    # Send one synchronous INSERT. A confirmed receipt requires a successful,
    # empty response, including validation through the end of chunk trailers.
    # A failure after possible dispatch returns Unknown and is
    # never retried. Validation or connection failures return NotSent.
    def insert(table : String, batch : Batch, *, ack : InsertAck) : InsertReceipt
      started = Time.instant
      operation_id = UUID.random.to_s
      query_id = UUID.random.to_s
      status = Telemetry::Status::Failed
      dispatch = nil.as(Time::Instant?)
      receipt = begin
        raise ArgumentError.new("unsupported acknowledgement policy") unless ack.sync?
        statement = InsertStatement.new(table, batch).sql.sub(/ VALUES\z/, " FORMAT Native")
        io = IO::Memory.new
        Native::Writer.new(io, @limits).write(batch)
        params = base_params(query_id)
        params["query"] = statement
        params["async_insert"] = "0"
        response = exchange(params, io.to_slice, query_id, result_format: false) { dispatch = Time.instant }
        raise HTTPError.new(query_id, :protocol, true) unless response.empty?
        status = Telemetry::Status::Succeeded
        InsertReceipt.new(InsertStatus::Confirmed, ack, batch.row_count.to_i64, 1, http_query_id: query_id)
      rescue ex : HTTPError
        status = Telemetry::Status::Deadline if ex.phase == :deadline
        InsertReceipt.new(ex.dispatched ? InsertStatus::Unknown : InsertStatus::NotSent, ack, batch.row_count.to_i64, 1, error: ex, http_query_id: (ex.dispatched ? query_id : nil))
      rescue ex
        InsertReceipt.not_sent(ack, ex, batch.row_count.to_i64, 1)
      ensure
        observe(Telemetry::Kind::Insert, status, operation_id, query_id, started, dispatch)
      end
      @telemetry.try(&.receipt(Telemetry::Transport::Http, receipt))
      receipt
    end

    # Acquisition includes DNS, TCP and TLS. Attempt time starts only when the
    # request can reach the peer. Count INSERT input via receipt metrics alone.
    private def observe(kind, status, operation_id, query_id, started, dispatch,
                        rows = 0_u64, bytes = 0_u64, first_batch : Time::Span? = nil) : Nil
      return unless telemetry = @telemetry
      finished = Time.instant
      telemetry.record(kind, Telemetry::Transport::Http, status, finished - started,
        rows: rows, bytes: bytes, first_batch: first_batch, operation_id: operation_id,
        query_id: dispatch ? query_id : nil)
      if dispatch
        attempt_first = first_batch.try { |latency| latency - (dispatch - started) }
        telemetry.record(kind, Telemetry::Transport::Http, status, finished - dispatch,
          scope: Telemetry::Scope::Attempt, rows: rows, bytes: bytes, first_batch: attempt_first,
          operation_id: operation_id, query_id: query_id, attempt_index: 1)
      end
    end

    private def base_params(query_id : String) : Hash(String, String)
      {"database" => @database, "query_id" => query_id, "wait_end_of_query" => "1"}
    end

    private def exchange(params : Hash(String, String), payload : Bytes, query_id : String, *, result_format : Bool, &on_dispatch : ->) : String
      started = Time.instant
      tcp : TCPSocket? = nil
      done = Channel(Nil).new
      dispatched = false
      phase = :connect
      status : Int32? = nil
      begin
        remaining = @query_timeout - (Time.instant - started)
        socket = DeadlineDialer.new.dial(@host, @port, Math.min(@connect_timeout, remaining))
        tcp = socket
        remaining = @query_timeout - (Time.instant - started)
        raise HTTPError.new(query_id, :deadline, false) unless remaining > Time::Span.zero
        socket.read_timeout = @io_timeout
        socket.write_timeout = @io_timeout
        # Closing the raw socket bounds TLS, headers and a slowly dribbling body.
        spawn do
          select
          when done.receive?
          when timeout(remaining)
            begin
              socket.close
            rescue IO::Error
            end
          end
        end
        io : IO = socket
        if @tls
          phase = :tls
          context = OpenSSL::SSL::Context::Client.new
          context.ca_certificates = @ca_file.not_nil! if @ca_file
          io = OpenSSL::SSL::Socket::Client.new(socket, context, sync_close: true, hostname: @host)
        end
        headers = HTTP::Headers{"Host" => @host.includes?(':') ? "[#{@host}]:#{@port}" : "#{@host}:#{@port}",
                                "Connection" => "close", "Content-Type" => "application/octet-stream",
                                "Content-Length" => payload.size.to_s, "X-ClickHouse-User" => @user}
        headers["X-ClickHouse-Key"] = @password unless @password.empty?
        headers["X-ClickHouse-Format"] = "Native" if result_format
        path = "/?#{URI::Params.encode(params)}"
        req = HTTP::Request.new("POST", path, headers, payload)
        phase = :send
        # The watchdog may not have been scheduled yet, especially during TLS.
        raise HTTPError.new(query_id, :deadline, false) if Time.instant - started >= @query_timeout
        dispatched = true
        on_dispatch.call
        req.to_io(io)
        io.flush
        phase = :response
        result = ""
        HTTP::Client::Response.from_io(io, decompress: false) do |response|
          status = response.status_code
          h = response.headers
          server_code = h["X-ClickHouse-Exception-Code"]?.try(&.to_i?)
          if status != 200 || h.has_key?("X-ClickHouse-Exception-Code")
            raise HTTPError.new(query_id, :server, true, status, server_code: server_code)
          end
          # A successful response must identify this exact dispatch. This is
          # especially important for an otherwise empty INSERT acknowledgement.
          raise HTTPError.new(query_id, :identity, true, status) unless h["X-ClickHouse-Query-Id"]? == query_id
          if result_format
            raise HTTPError.new(query_id, :format, true, status) unless h["X-ClickHouse-Format"]? == "Native"
          end
          raise HTTPError.new(query_id, :encoding, true, status) if h.has_key?("Content-Encoding")
          length_header = h["Content-Length"]?
          transfer = h["Transfer-Encoding"]?
          unless (length_header && !transfer) || (!length_header && transfer && transfer.downcase == "chunked")
            raise HTTPError.new(query_id, :framing, true, status)
          end
          if length = length_header
            size = length.to_i64?
            raise HTTPError.new(query_id, :length, true, status) unless size && size >= 0 && size <= @max_response_bytes
          end
          # Freeze one application-owned slab only after the transport has
          # finished. Its interior slices never alias a reusable socket buffer.
          output = String::Builder.new
          buffer = Bytes.new(16 * 1024)
          stream = response.body_io
          while (n = stream.read(buffer)) > 0
            raise HTTPError.new(query_id, :limit, true, status) if output.bytesize.to_i64 + n > @max_response_bytes
            output.write(buffer[0, n])
          end
          # ChunkedContent publishes trailers only after EOF. Check even
          # undeclared fields. A trailer must never revise the identity,
          # framing or interpretation established by the initial headers.
          if stream.is_a?(HTTP::ChunkedContent)
            trailers = stream.headers
            if trailer_code = trailers["X-ClickHouse-Exception-Code"]?
              raise HTTPError.new(query_id, :server, true, status, server_code: trailer_code.to_i?)
            end
            {"X-ClickHouse-Query-Id", "X-ClickHouse-Format", "X-ClickHouse-Summary",
             "X-ClickHouse-Exception-Tag", "Content-Encoding", "Transfer-Encoding",
             "Content-Length", "Trailer"}.each do |name|
              raise HTTPError.new(query_id, :trailer, true, status) if trailers.has_key?(name)
            end
          end
          if length = h["Content-Length"]?
            raise HTTPError.new(query_id, :truncated, true, status) unless output.bytesize.to_i64 == length.to_i64
          end
          result = output.to_s
          if result_format && result.empty?
            # Native emits no block for a zero-row result. Require the server's
            # completed summary to distinguish this from an empty response.
            summary = h["X-ClickHouse-Summary"]?
            zero_rows = begin
              value = summary.try { |s| JSON.parse(s)["result_rows"]? }
              value && (value.as_s? == "0" || value.as_i64? == 0)
            rescue JSON::ParseException | TypeCastError
              false
            end
            raise HTTPError.new(query_id, :empty, true, status) unless zero_rows
          end
          # Tagged exceptions cannot be confused with ordinary Native data
          # unless the data contains the server's per-response random tag.
          tag = h["X-ClickHouse-Exception-Tag"]?
          tagged = tag && result.includes?("\r\n__exception__\r\n#{tag}\r\n")
          if tagged || (!result_format && (code = legacy_error_code(result)))
            code ||= legacy_error_code(result)
            raise HTTPError.new(query_id, :server, true, status, server_code: code)
          end
        end
        result
      rescue ex : HTTPError
        raise ex
      rescue ex
        phase = :deadline if Time.instant - started >= @query_timeout
        raise HTTPError.new(query_id, phase, dispatched, status, cause: ex)
      ensure
        done.close
        begin
          tcp.try &.close
        rescue IO::Error
        end
      end
    end

    # Native payloads can contain arbitrary bytes, so inspect the ASCII error
    # framing without invoking a UTF-8 regular expression on the payload.
    private def legacy_error_code(text : String) : Int32?
      offset = 0
      while start = text.byte_index("Code: ", offset)
        first = start + 6
        last = first
        while last < text.bytesize && last - first < 10 && (byte = text.byte_at(last)) >= 48 && byte <= 57
          last += 1
        end
        if last > first
          tail = text.byte_slice(last, Math.min(16, text.bytesize - last))
          return text.byte_slice(first, last - first).to_i? if tail.starts_with?(". DB::Exception")
        end
        offset = start + 6
      end
      nil
    end
  end
end
