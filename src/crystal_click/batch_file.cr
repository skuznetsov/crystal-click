require "io/sized"
require "file/tempfile"

module CrystalClick
  # Select a representation explicitly. No sniffing, compression or filename
  # convention is applied. Native has a header per block. RowBinary has none.
  enum BatchFormat
    # Self-describing standalone blocks with textual field declarations.
    Native
    # Headerless rows in the exact schema order.
    RowBinary
  end

  # Read from a path or from the current position of an open IO. The source
  # opens paths lazily and closes only the files it opened. A failed read
  # publishes no rows from the incomplete batch. Earlier owned batches survive.
  #
  # ```
  # source = CrystalClick::FileSource.new("hits.native", expected_rows: 20_u64)
  # source.each { |batch, at| p({at.byte_offset, batch.row_count}) }
  # ```
  class FileSource < BatchSource
    @input : IO | String
    @schema : Schema?

    # Supply `schema` for RowBinary. On Native it is an optional expectation
    # against real headers. `batch_rows` groups RowBinary rows only. Native
    # retains its block boundaries. With `expected_rows`, reject a batch that
    # would exceed the count, or report a short stream at EOF.
    def initialize(input : IO | String | Path, @format : BatchFormat = :native, *,
                   schema : Schema? = nil, @batch_rows : Int32 = 8192,
                   @limits : Native::Limits = Native::Limits.new, @expected_rows : UInt64? = nil)
      raise ArgumentError.new("unsupported file format") unless @format.native? || @format.row_binary?
      raise ArgumentError.new("RowBinary requires a schema") if @format.row_binary? && !schema
      raise ArgumentError.new("batch_rows must be positive") unless @batch_rows > 0
      @input = input.is_a?(IO) ? input : File.expand_path(input)
      @expected_schema = schema
      @schema = schema if @format.row_binary?
    end

    # Declared RowBinary fields or the first complete Native header. A zero-byte
    # Native file has no schema even when the caller passed an expectation.
    def schema : Schema?
      @schema
    end

    protected def produce(& : Batch, BatchPosition -> Nil) : Nil
      input = @input
      if input.is_a?(IO)
        consume(input) { |batch, position| yield batch, position }
      else
        File.open(input, "r") { |io| consume(io) { |batch, position| yield batch, position } }
      end
    end

    private def consume(io : IO, & : Batch, BatchPosition -> Nil) : Nil
      stream = IO::Sized.new(io, Int64::MAX)
      reader = case @format
               in .native?     then Native::Reader.new(stream, @limits)
               in .row_binary? then RowBinary::Reader.new(stream, @schema.not_nil!, @batch_rows, @limits)
               end
      offset = 0_u64
      loop do
        byte = Int64::MAX - stream.read_remaining.to_i64
        raise TransferError.new("file byte position exhausted") if stream.read_remaining.zero?
        batch = reader.read
        break unless batch
        @schema ||= batch.schema
        if @expected_schema && @expected_schema != batch.schema
          raise TransferError.new("file schema mismatch")
        end
        next_offset = offset + batch.row_count.to_u64
        if (expected = @expected_rows) && next_offset > expected
          raise TransferError.new("file exceeds expected row count")
        end
        yield batch, BatchPosition.new(offset, byte_offset: byte)
        offset = next_offset
      end
      raise TransferError.new("file shorter than expected") if @expected_rows && @expected_rows != offset
      raise TransferError.new("expected Native header unavailable") if @expected_schema && !@schema
    end
  end

  # Write to caller-owned IO. `Accepted` means the writer returned. The caller
  # must flush and close the IO and handle any resulting errors. For publication
  # under a new filename use `BatchFile.write` instead.
  class IOSink < BatchSink
    # Track whether an exception occurred before or after the first attempted
    # write. A user IO can raise any exception, including a codec error class.
    # :nodoc:
    private class Output < IO
      property? attempted = false

      def initialize(@io : IO)
      end

      def read(slice : Bytes) : NoReturn
        raise IO::Error.new("write-only transfer")
      end

      def write(slice : Bytes) : Nil
        @attempted = true
        @io.write(slice)
      end
    end

    @writer : Native::Writer | RowBinary::Writer?
    @failed = false

    # Fix the ordered schema now or bind it to the first accepted batch.
    # Neither format converts values. RowBinary omits its schema from the IO.
    def initialize(io : IO, @format : BatchFormat = :native, *, @schema : Schema? = nil,
                   @limits : Native::Limits = Native::Limits.new)
      raise ArgumentError.new("unsupported file format") unless @format.native? || @format.row_binary?
      @output = Output.new(io)
    end

    # The declared or successfully bound schema.
    def schema : Schema?
      @schema
    end

    # A preflight rejection emits no bytes. After an IO failure, effects are
    # unknown and the sink rejects further writes, including manual retries.
    def accept(batch : Batch) : BatchReceipt
      @output.attempted = false
      raise TransferError.new("output retired after write failure") if @failed
      raise TransferError.new("output schema mismatch") if @schema && batch.schema != @schema
      writer = @writer || case @format
      in .native?     then Native::Writer.new(@output, @limits)
      in .row_binary? then RowBinary::Writer.new(@output, batch.schema, @limits)
      end
      writer.write(batch)
      @writer = writer
      @schema ||= batch.schema
      BatchReceipt.new(:accepted)
    rescue ex
      @failed = true if @output.attempted?
      BatchReceipt.new(@output.attempted? ? BatchStatus::Unknown : BatchStatus::Rejected, error: ex)
    end
  end

  # Publication evidence for a new file. Receipts describe staging writes.
  # Only `published?` attests that the requested name was installed. A cleanup
  # failure can leave a private staging link even after successful publication.
  class FileExport
    # True only after the complete file acquired the requested destination name.
    getter? published : Bool
    # Staging evidence. Nil if setup failed before transfer began.
    getter transfer : TransferReport?
    # Setup, source, sink, flush, close or exclusive publication failure.
    getter error : Exception?
    # A failure closing or unlinking the staging file during cleanup. This
    # can coexist with successful publication. Never retry blindly.
    getter cleanup_error : Exception?

    # :nodoc:
    def initialize(@published, @transfer, @error, @cleanup_error)
    end
  end

  # Create a complete file without overwriting an existing destination.
  # Requires a trusted local directory with POSIX hard links. A process crash
  # may leave a staging name. Publication does not guarantee power-loss durability.
  module BatchFile
    # Stage privately in the destination directory. Publish by exclusive link
    # only after successful consumption, flush and close. Failure before opening
    # the source leaves `transfer` nil. Check `published?` even after a successful
    # transfer. A schema-only Native result gets an explicit zero-row block.
    def self.write(path : String | Path, source : BatchSource, format : BatchFormat = :native, *,
                   schema : Schema? = nil, limits : Native::Limits = Native::Limits.new,
                   max_receipts : Int32 = 100_000) : FileExport
      target = File.expand_path(path)
      temp = nil
      report = nil
      published = false
      error = nil
      cleanup_error = nil
      begin
        if File.exists?(target) || File.symlink?(target)
          raise TransferError.new("destination already exists")
        end
        temp = File.tempfile(".crystal-click-", ".part", dir: File.dirname(target))
        sink = IOSink.new(temp, format, schema: schema, limits: limits)
        report = Transfer.run(source, sink, max_receipts: max_receipts)
        if report.success?
          if report.accepted_rows.zero? && format.native?
            receipt = sink.accept(report.schema.not_nil!.empty_batch)
            raise receipt.error.not_nil! unless receipt.accepted?
          end
          temp.flush
          temp.close
          File.link(temp.path, target)
          published = true
        else
          error = report.sink_error || report.source_error
        end
      rescue ex
        error = ex
      ensure
        if temp
          begin
            temp.close unless temp.closed?
          rescue ex
            cleanup_error = ex
          end
          begin
            File.delete(temp.path)
          rescue ex
            cleanup_error ||= ex
          end
        end
      end
      FileExport.new(published, report, error, cleanup_error)
    end
  end
end
