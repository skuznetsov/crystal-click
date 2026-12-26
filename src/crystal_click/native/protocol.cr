module CrystalClick
  # A server error is terminal for the current query and connection.
  class ServerError < Error
    getter code : Int32
    getter nested_code : Int32?

    def initialize(@code : Int32, message : String, @nested_code : Int32? = nil)
      super("ClickHouse error #{@code}: #{message}")
    end

    def inspect(io : IO) : Nil
      io << "CrystalClick::ServerError(code=" << @code << ")"
    end
  end
end

module CrystalClick::Native
  class ProtocolError < CrystalClick::Error
  end

  record ServerInfo, name : String, major : UInt64, minor : UInt64, revision : UInt64,
    timezone : String, display_name : String, patch : UInt64
  record Data, batch : Batch?
  record Totals, batch : Batch?
  record Extremes, batch : Batch?
  record Progress, rows : UInt64, bytes : UInt64, total_rows : UInt64,
    written_rows : UInt64, written_bytes : UInt64
  record ProfileInfo, rows : UInt64, blocks : UInt64, bytes : UInt64,
    applied_limit : Bool, rows_before_limit : UInt64

  struct EndOfStream
  end

  alias Packet = Data | Totals | Extremes | Progress | ProfileInfo | EndOfStream

  # Uncompressed Native TCP, deliberately fixed at revision 54429. The server
  # advertises its own revision in Hello but encodes subsequent packets using
  # the client revision. The IO is owned and discarded on any protocol error.
  class Protocol
    REVISION         = 54429_u64
    private MAX_STRING_BYTES =    65_536
    private MAX_NESTING      =         8

    @password = ""

    def initialize(@io : IO, @limits : Limits = Limits.new)
    end

    def inspect(io : IO) : Nil
      io << "CrystalClick::Native::Protocol"
    end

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
      put_uint(buffer, REVISION)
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
        raise ProtocolError.new("server revision below 54429") if revision < REVISION
        timezone = read_string
        display_name = read_string
        patch = read_uint
        ServerInfo.new(name, major, minor, revision, timezone, display_name, patch)
      when 2
        raise_server_error
      else
        raise ProtocolError.new("unexpected server handshake packet")
      end
    rescue ex : IO::EOFError
      raise ProtocolError.new("truncated server handshake", cause: ex)
    end

    def send_query(sql : String, query_id : String, user : String) : Nil
      buffer = IO::Memory.new
      put_uint(buffer, 1) # Query
      put_string(buffer, query_id)
      buffer.write_byte(1_u8) # INITIAL_QUERY
      put_string(buffer, user)
      put_string(buffer, query_id)
      put_string(buffer, "0.0.0.0:0")
      buffer.write_byte(1_u8)       # TCP interface
      put_string(buffer, "")        # OS user
      put_string(buffer, "crystal") # Client hostname
      put_string(buffer, "CrystalClick")
      put_uint(buffer, 1)
      put_uint(buffer, 0)
      put_uint(buffer, REVISION)
      put_string(buffer, "") # Quota key
      put_uint(buffer, 0)    # Client patch
      put_string(buffer, "readonly")
      put_uint(buffer, 1) # IMPORTANT, so an unknown setting cannot be ignored
      put_string(buffer, "2")
      put_string(buffer, "send_logs_level")
      put_uint(buffer, 0)
      put_string(buffer, "none")
      put_string(buffer, "") # End of settings
      put_uint(buffer, 2)    # Complete processing stage
      put_uint(buffer, 0)    # No compression
      put_string(buffer, sql)
      put_uint(buffer, 2) # Empty external Data
      put_string(buffer, "")
      put_uint(buffer, 1) # BlockInfo.is_overflows
      buffer.write_byte(0_u8)
      put_uint(buffer, 2) # BlockInfo.bucket_num
      buffer.write_bytes(-1_i32, IO::ByteFormat::LittleEndian)
      put_uint(buffer, 0) # End of BlockInfo
      put_uint(buffer, 0) # Columns
      put_uint(buffer, 0) # Rows
      @io.write(buffer.to_slice)
      @io.flush
    end

    def cancel : Nil
      @io.write_byte(3_u8)
      @io.flush
    end

    def read_packet : Packet
      case packet = read_uint
      when 1 then Data.new(read_block)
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
      else
        raise ProtocolError.new("unexpected server packet #{packet}")
      end
    rescue ex : IO::EOFError
      raise ProtocolError.new("truncated server packet", cause: ex)
    end

    private def read_block : Batch?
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
      Reader.new(@io, @limits).read_packet_block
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
