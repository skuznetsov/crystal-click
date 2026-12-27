module CrystalClick::Native
  # The same fiber reads packets and writes the upload, including over TLS.
  # Poll the descriptor without consuming bytes or changing socket timeouts.
  private lib InsertPoll
    struct Descriptor
      fd : LibC::Int
      events : LibC::Short
      revents : LibC::Short
    end

    {% if flag?(:linux) %}
      alias Count = LibC::ULong
    {% else %}
      alias Count = LibC::UInt
    {% end %}
    fun poll(fds : Descriptor*, count : Count, timeout : LibC::Int) : LibC::Int
    fun pending = SSL_pending(ssl : LibSSL::SSL) : LibC::Int
  end

  class Protocol
    # :nodoc:
    def send_insert(statement : InsertStatement, attempt : AttemptRef) : Nil
      send_initial(statement.sql, attempt.query_id, attempt.user, Array(Tuple(String, String)).new,
        DiagnosticSettings::None, insert: true)
    end

    # :nodoc:
    def insert_pending?(tcp : TCPSocket) : Bool
      # IO::Buffered#peek can block. Account for packets already read ahead
      # by Crystal or OpenSSL before testing readiness of the raw transport.
      io = @io
      if io.is_a?(ReceiveSlabs)
        return true if io.pending?
        io = io.transport
      end
      return true unless tcp.@in_buffer_rem.empty?
      if io.is_a?(OpenSSL::SSL::Socket)
        return true unless io.@in_buffer_rem.empty?
        return true if InsertPoll.pending(io.@ssl) > 0
      end
      descriptor = InsertPoll::Descriptor.new(fd: tcp.fd, events: 1_i16) # POLLIN
      loop do
        rc = InsertPoll.poll(pointerof(descriptor), 1, 0)
        return rc > 0 if rc >= 0
        next if Errno.value == Errno::EINTR
        raise IO::Error.from_errno("poll on INSERT")
      end
    end

    # :nodoc:
    def upload(group : Array(Batch), &checkpoint : -> Nil) : Nil
      sink = UploadIO.new(@io, checkpoint)
      writer = Writer.new(sink, @limits)
      group.each do |batch|
        data_prefix(sink)
        writer.write_packet_block(batch, custom_serialization: @revision == PARAMETER_REVISION)
        sink.flush
      end
      checkpoint.call
      data_prefix(@io)
      put_uint(@io, 0)
      put_uint(@io, 0)
      @io.flush
    end
  end

  # Coalesce short strings, but service server traffic even inside a single
  # large block. No second reader or concurrent call into an SSL session.
  private class UploadIO < IO
    @buffer = Bytes.new(32 * 1024)
    @used = 0

    def initialize(@destination : IO, @checkpoint : Proc(Nil))
    end

    def read(slice : Bytes) : Int32
      raise IO::Error.new("write-only INSERT stream")
    end

    def write(slice : Bytes) : Nil
      until slice.empty?
        count = Math.min(@buffer.size - @used, slice.size)
        @buffer[@used, count].copy_from(slice[0, count])
        @used += count
        slice += count
        flush if @used == @buffer.size
      end
    end

    def flush : Nil
      return if @used.zero?
      @checkpoint.call
      @destination.write(@buffer[0, @used])
      @destination.flush
      @used = 0
    end
  end

  # :nodoc:
  class InsertExchange
    getter? refused = false
    getter server_error : ServerError?
    @uploading = false

    def initialize(@state : QueryExecution, @group : Array(Batch))
    end

    def run(wire : Protocol, tcp : TCPSocket, attempt : AttemptRef, statement : InsertStatement) : Nil
      return unless @state.dispatch(attempt)
      wire.send_insert(statement, attempt)
      return unless @state.advance(QueryPhase::AwaitingResponse)
      sample = receive_sample(wire)
      @state.observe_schema(sample.schema)
      if sample.schema != @group.first.schema
        @refused = true
        raise MappingError.new("INSERT sample differs from the ordered input schema")
      end
      return unless @state.advance(QueryPhase::Sending)
      wire.upload(@group) do
        Fiber.yield
        while !@state.decided? && wire.insert_pending?(tcp)
          control(wire.read_packet)
          Fiber.yield
        end
        raise IO::Error.new("INSERT stopped") if @state.decided?
        @uploading = true
      end
      return unless @state.advance(QueryPhase::AwaitingResponse)
      until @state.decided?
        packet = wire.read_packet
        if packet.is_a?(EndOfStream)
          @state.boundary = QueryBoundary::EndOfStream
          @state.succeed
          return
        end
        control(packet)
        Fiber.yield
      end
    rescue ex : ServerError
      @server_error = ex
      @refused = !@uploading
      @state.boundary = QueryBoundary::ServerException
      @state.fail(ex)
    end

    private def receive_sample(wire : Protocol) : Batch
      columns = false
      until @state.decided?
        case packet = wire.read_packet(allow_table_columns: !columns)
        when TableColumns
          columns = true
        when Data
          if (batch = packet.batch) && batch.row_count.zero?
            return batch
          end
          raise ProtocolError.new("expected a zero-row INSERT sample with columns")
        else
          control(packet)
        end
        Fiber.yield
      end
      raise IO::Error.new("INSERT stopped")
    end

    private def control(packet : Packet) : Nil
      case packet
      when Progress
        @state.progress(packet)
      when ProfileInfo
        @state.profile = packet
      else
        raise ProtocolError.new("unexpected INSERT response")
      end
    end
  end
end
