module CrystalClick
  # A server error is terminal for the current query and connection.
  class ServerError < Error
    getter code : Int32
    getter nested_code : Int32?

    # Retain the server's numeric codes and diagnostic message.
    def initialize(@code : Int32, message : String, @nested_code : Int32? = nil)
      super("ClickHouse error #{@code}: #{message}")
    end

    # Report only the numeric server code. The diagnostic message may contain SQL.
    def inspect(io : IO) : Nil
      io << "CrystalClick::ServerError(code=" << @code << ")"
    end
  end
end

module CrystalClick::Native
  # An unexpected or incomplete Native TCP packet invalidated the exchange.
  class ProtocolError < CrystalClick::Error
  end

  # Server identity and advertised revision returned by the Hello exchange.
  record ServerInfo, name : String, major : UInt64, minor : UInt64, revision : UInt64,
    timezone : String, display_name : String, patch : UInt64
  # A Data packet. A nil batch denotes the end-of-data marker.
  record Data, batch : Batch?
  # Aggregate totals sent separately from ordinary result rows.
  record Totals, batch : Batch?
  # Boundary values sent separately from ordinary result rows.
  record Extremes, batch : Batch?
  # Server progress counters for one packet.
  record Progress, rows : UInt64, bytes : UInt64, total_rows : UInt64,
    written_rows : UInt64, written_bytes : UInt64
  # Server profile counters reported for the current query.
  record ProfileInfo, rows : UInt64, blocks : UInt64, bytes : UInt64,
    applied_limit : Bool, rows_before_limit : UInt64

  # The server completed the exchange successfully.
  struct EndOfStream
  end

  # The server's optional INSERT column-description packet was consumed.
  struct TableColumns
  end

  # Native packets exposed by the supported protocol profile.
  alias Packet = Data | Totals | Extremes | Progress | ProfileInfo | EndOfStream | TableColumns

  # Only these query-local changes can be requested by the diagnostics API.
  @[Flags]
  enum DiagnosticSettings
    LogQueries
    LogQueryPlans
    LogProcessors
    SampleMetrics
    IndexDetails

    # Return the query-local settings represented by the selected flags.
    def pairs : Array(Tuple(String, String))
      values = [] of Tuple(String, String)
      values << {"log_queries", "1"} if log_queries?
      values << {"log_query_plans", "1"} if log_query_plans?
      values << {"log_processors_profiles", "1"} if log_processors?
      values << {"query_metric_log_interval", "1000"} if sample_metrics?
      if index_details?
        values << {"use_query_condition_cache", "0"}
        values << {"use_skip_indexes_on_data_read", "0"}
      end
      values
    end
  end

  # Uncompressed Native TCP. The server advertises its own revision in Hello
  # but encodes subsequent packets using the client revision. The IO is owned
  # and discarded on any protocol error.
  class Protocol
    REVISION           = 54429_u64
    PARAMETER_REVISION = 54459_u64
    private MAX_STRING_BYTES   =    65_536
    private MAX_NESTING        =         8

    @password = ""
    getter revision : UInt64

    # Bind an open transport and supported client revision. The caller owns
    # the transport and must discard it after a protocol failure.
    def initialize(@io : IO, @limits : Limits = Limits.new, @revision : UInt64 = REVISION)
      unless @revision == REVISION || @revision == PARAMETER_REVISION
        raise ProtocolError.new("unsupported client revision")
      end
    end

    # Show the protocol label without connection or IO details.
    def inspect(io : IO) : Nil
      io << "CrystalClick::Native::Protocol"
    end

    # Exchange Hello packets and return the server identity. Validate connection
    # parameters before writing, then check the server revision in its reply.
    def handshake(database : String, user : String, password : String) : ServerInfo
      [database, user, password].each do |value|
        raise ProtocolError.new("connection parameter too long") if value.bytesize > MAX_STRING_BYTES
        if value.each_byte.any? { |byte| byte < 32 || byte == 127 }
          raise ProtocolError.new("invalid control character in connection parameters")
        end
      end
      @password = password
      buffer = IO::Memory.new
      put_uint(buffer, 0)
      put_string(buffer, "CrystalClick")
      put_uint(buffer, 1)
      put_uint(buffer, 0)
      put_uint(buffer, @revision)
      put_string(buffer, database)
      put_string(buffer, user)
      put_string(buffer, password)
      @io.write(buffer.to_slice)
      @io.flush

      case read_uint
      when 0
        name = read_string
        major = read_uint
        minor = read_uint
        revision = read_uint
        raise ProtocolError.new("server revision below client revision") if revision < @revision
        timezone = read_string
        display_name = read_string
        patch = read_uint
        if @revision == PARAMETER_REVISION
          # The 54458 addendum carries only the quota key. The server's
          # newer Hello fields are gated by the client's advertised revision.
          @io.write_byte(0_u8)
          @io.flush
        end
        ServerInfo.new(name, major, minor, revision, timezone, display_name, patch)
      when 2
        raise_server_error
      else
        raise ProtocolError.new("unexpected server handshake packet")
      end
    rescue ex : IO::EOFError
      raise ProtocolError.new("truncated server handshake", cause: ex)
    end

    # Parameter values are SQL-quoted string literals, already escaped by the
    # caller, as written by ClickHouse's writeQueryParameters.
    def send_query(sql : String, query_id : String, user : String,
                   parameters : Array(Tuple(String, String)) = [] of Tuple(String, String),
                   settings : DiagnosticSettings = DiagnosticSettings::None) : Nil
      send_initial(sql, query_id, user, parameters, settings, insert: false)
    end

    private def send_initial(sql, query_id, user, parameters, settings, *, insert : Bool, session : Bool = false) : Nil
      if @revision == REVISION && !parameters.empty?
        raise ProtocolError.new("query parameters require client revision 54459")
      end
      parameters.each do |name, value|
        if name.empty? || name.bytesize > MAX_STRING_BYTES || name.each_byte.any? { |byte| byte < 32 || byte == 127 }
          raise ProtocolError.new("invalid query parameter name")
        end
        unless value.bytesize >= 2 && value.starts_with?("'") && value.ends_with?("'")
          raise ProtocolError.new("query parameter must be a quoted string")
        end
      end
      buffer = IO::Memory.new
      put_uint(buffer, 1) # Query
      put_string(buffer, query_id)
      buffer.write_byte(1_u8) # INITIAL_QUERY
      put_string(buffer, user)
      put_string(buffer, query_id)
      put_string(buffer, "0.0.0.0:0")
      if @revision == PARAMETER_REVISION
        buffer.write_bytes((Time.utc.to_unix_ns // 1000).to_i64, IO::ByteFormat::LittleEndian)
      end
      buffer.write_byte(1_u8)       # TCP interface
      put_string(buffer, "")        # OS user
      put_string(buffer, "crystal") # Client hostname
      put_string(buffer, "CrystalClick")
      put_uint(buffer, 1)
      put_uint(buffer, 0)
      put_uint(buffer, @revision)
      put_string(buffer, "")                                 # Quota key
      put_uint(buffer, 0) if @revision == PARAMETER_REVISION # Distributed depth
      put_uint(buffer, 0)                                    # Client patch
      if @revision == PARAMETER_REVISION
        buffer.write_byte(0_u8) # No OpenTelemetry context
        put_uint(buffer, 0)     # No collaboration with initiator
        put_uint(buffer, 0)     # Obsolete participating replicas count
        put_uint(buffer, 0)     # Current replica
      end
      # Never relax the SELECT guard for an application-supplied query.
      unless session
        put_string(buffer, insert ? "async_insert" : "readonly")
        put_uint(buffer, 1) # IMPORTANT, so an unknown setting cannot be ignored
        put_string(buffer, insert ? "0" : "2")
      end
      put_string(buffer, "send_logs_level")
      put_uint(buffer, 0)
      put_string(buffer, "none")
      if @revision == PARAMETER_REVISION
        put_string(buffer, "send_profile_events")
        put_uint(buffer, 0)
        put_string(buffer, "0")
      end
      settings.pairs.each do |name, value|
        put_string(buffer, name)
        put_uint(buffer, 1) # IMPORTANT
        put_string(buffer, value)
      end unless settings.none?
      put_string(buffer, "")                                    # End of settings
      put_string(buffer, "") if @revision == PARAMETER_REVISION # Empty interserver hash
      put_uint(buffer, 2)                                       # Complete processing stage
      put_uint(buffer, 0)                                       # No compression
      put_string(buffer, sql)
      if @revision == PARAMETER_REVISION
        parameters.each do |name, value|
          put_string(buffer, name)
          put_uint(buffer, 2) # CUSTOM, independently of built-in settings
          put_string(buffer, value)
        end
        put_string(buffer, "") # End of query parameters
      end
      data_prefix(buffer)
      put_uint(buffer, 0) # Columns
      put_uint(buffer, 0) # Rows
      @io.write(buffer.to_slice)
      @io.flush
    end

    private def data_prefix(io : IO) : Nil
      put_uint(io, 2) # Data
      put_string(io, "")
      put_uint(io, 1) # BlockInfo.is_overflows
      io.write_byte(0_u8)
      put_uint(io, 2) # BlockInfo.bucket_num
      io.write_bytes(-1_i32, IO::ByteFormat::LittleEndian)
      put_uint(io, 0) # End of BlockInfo
    end

    # Send a cancellation request and flush it. The caller must still consume
    # the terminal response or retire the transport.
    def cancel : Nil
      @io.write_byte(3_u8)
      @io.flush
    end

    # Consume one server packet. TableColumns is accepted only when explicitly
    # enabled for an INSERT sample exchange.
    def read_packet(*, allow_table_columns : Bool = false) : Packet
      read_packet(nil, allow_table_columns: allow_table_columns)
    end

    # :nodoc:
    # Only ordinary Data packets can reuse the current query's layout
    # as a read-ahead hint. Totals and Extremes have their own headers.
    def read_packet(layout : Schema?, *, allow_table_columns : Bool = false) : Packet
      case packet = read_uint
      when 1 then Data.new(read_block(layout))
      when 2 then raise_server_error
      when 3 then Progress.new(read_uint, read_uint, read_uint, read_uint, read_uint)
      when 5 then EndOfStream.new
      when 6
        rows = read_uint
        blocks = read_uint
        bytes = read_uint
        applied_limit = read_bool
        rows_before_limit = read_uint
        read_bool # Obsolete field
        ProfileInfo.new(rows, blocks, bytes, applied_limit, rows_before_limit)
      when 7 then Totals.new(read_block)
      when 8 then Extremes.new(read_block)
      when 11
        raise ProtocolError.new("unexpected TableColumns") unless allow_table_columns
        raise ProtocolError.new("unexpected external table") unless read_string.empty?
        read_string # Optional textual defaults. The Data sample binds the schema.
        TableColumns.new
      else
        raise ProtocolError.new("unexpected server packet #{packet}")
      end
    rescue ex : IO::EOFError
      raise ProtocolError.new("truncated server packet", cause: ex)
    end

    private def read_block(layout : Schema? = nil) : Batch?
      raise ProtocolError.new("unexpected temporary table") unless read_string.empty?
      seen = 0_u8
      loop do
        field = read_uint
        break if field == 0
        case field
        when 1
          raise ProtocolError.new("duplicate BlockInfo field") if seen & 1 != 0
          seen |= 1
          read_bool
        when 2
          raise ProtocolError.new("duplicate BlockInfo field") if seen & 2 != 0
          seen |= 2
          @io.read_bytes(Int32, IO::ByteFormat::LittleEndian)
        else
          raise ProtocolError.new("unexpected BlockInfo field #{field}")
        end
      end
      Reader.new(@io, @limits).read_packet_block(custom_serialization: @revision == PARAMETER_REVISION, layout: layout)
    end

    private def raise_server_error : NoReturn
      code = @io.read_bytes(Int32, IO::ByteFormat::LittleEndian)
      read_string # Exception class
      message = read_string
      read_string # Stack trace is deliberately discarded
      nested = read_bool
      nested_code = nil
      depth = 0
      while nested
        depth += 1
        raise ProtocolError.new("server exception nesting limit exceeded") if depth > MAX_NESTING
        child = @io.read_bytes(Int32, IO::ByteFormat::LittleEndian)
        nested_code ||= child
        read_string
        read_string
        read_string
        nested = read_bool
      end
      message = message.gsub(@password, "[redacted]") unless @password.empty?
      # Keep untrusted control bytes out of exception messages and logs.
      message = message.scrub.gsub(/\p{Cc}/, "?")
      raise CrystalClick::ServerError.new(code, message, nested_code)
    end

    private def read_bool : Bool
      byte = @io.read_byte || raise IO::EOFError.new
      raise ProtocolError.new("invalid protocol boolean") if byte > 1
      byte == 1
    end

    private def read_uint : UInt64
      value = 0_u64
      10.times do |i|
        byte = @io.read_byte || raise IO::EOFError.new
        raise ProtocolError.new("invalid protocol VarUInt") if i == 9 && byte > 1
        value |= (byte.to_u64 & 127) << (i * 7)
        if byte < 128
          raise ProtocolError.new("noncanonical protocol VarUInt") if i > 0 && byte == 0
          return value
        end
      end
      raise ProtocolError.new("invalid protocol VarUInt")
    end

    private def read_string : String
      size = read_uint
      raise ProtocolError.new("protocol string too long") if size > MAX_STRING_BYTES
      bytes = Bytes.new(size.to_i)
      @io.read_fully(bytes)
      String.new(bytes)
    end

    private def put_uint(io : IO, value : Int) : Nil
      number = value.to_u64
      while number >= 128
        io.write_byte(((number & 127) | 128).to_u8)
        number >>= 7
      end
      io.write_byte(number.to_u8)
    end

    private def put_string(io : IO, value : String) : Nil
      put_uint(io, value.bytesize)
      io << value
    end
  end
end
