module CrystalClick
  # A violated transfer contract, such as reusing a one-shot source, changing
  # the schema, or exhausting the receipt budget. IO and server failures retain
  # their original exception types.
  class TransferError < Error
  end

  # Coordinates of the first row in a batch, all zero-based. A storage scan
  # reports its original part and mark, including offsets within each. A file
  # reports bytes from the beginning of this read, even on non-seekable IO.
  # A missing coordinate is unknown. No offset is an automatic resume token.
  record BatchPosition, source_row_offset : UInt64,
    part_index : Int32? = nil, part_name : String? = nil, part_path : String? = nil,
    mark_index : Int32? = nil, mark_row_offset : UInt64? = nil,
    part_row_offset : UInt64? = nil, byte_offset : Int64? = nil

  # Evidence for one attempt. Only the first three statuses count toward
  # accepted rows. A transfer never strengthens the destination's guarantee.
  enum BatchStatus
    # A local writer accepted bytes. Flush, close and durability are separate.
    Accepted
    # An embedded table returned a committed part name.
    Published
    # The server acknowledged a synchronous INSERT.
    Confirmed
    # The destination refused this batch before applying it.
    Rejected
    # A prefix or the entire batch may be visible. Reconcile before retrying.
    Unknown
    # No dispatch was possible.
    NotSent
  end

  # Destination-specific evidence. The reference can be a published part name
  # or a query ID. Errors may contain sensitive data and should stay local.
  class BatchReceipt
    # Strongest evidence supplied by this destination for this batch.
    getter status : BatchStatus
    # Query ID or part name when assigned. Never an idempotency key.
    getter reference : String?
    # The underlying failure, if the destination supplied one.
    getter error : Exception?

    # Construct a receipt at the destination's actual acceptance boundary.
    def initialize(@status : BatchStatus, @reference : String? = nil, @error : Exception? = nil)
      raise ArgumentError.new("successful receipt includes an error") if accepted? && @error
    end

    # True for accepted local writes, published parts and confirmed INSERTs.
    def accepted? : Bool
      status.accepted? || status.published? || status.confirmed?
    end
  end

  # One attempted batch, including the failing attempt. The row count describes
  # input presented to the sink, never an estimate of partially applied rows.
  record BatchAttempt, position : BatchPosition, rows : Int32, receipt : BatchReceipt

  # One synchronous pass over an ordered stream. The caller may retain batches
  # after the callback returns. A break or failure consumes the source too.
  # Implementations must produce owned values and propagate consumer failures.
  abstract class BatchSource
    @claim = Mutex.new
    @started = false

    # Ordered fields when already known. A stream with no header may return nil.
    def schema : Schema?
      nil
    end

    # Claim this source exactly once and yield each batch with its provenance.
    # A second or concurrent invocation fails before opening IO or running SQL.
    def each(& : Batch, BatchPosition ->) : Nil
      @claim.synchronize do
        raise TransferError.new("batch source already consumed") if @started
        @started = true
      end
      expected = schema
      produce do |batch, position|
        expected ||= batch.schema
        raise TransferError.new("source schema changed") unless expected == batch.schema
        yield batch, position
        nil
      end
      # A terminal header can arrive only after the last data callback.
      terminal = schema
      if expected && terminal && terminal != expected
        raise TransferError.new("terminal source schema changed")
      end
    end

    # Yield complete batches or raise. Never retry after the consumer returns.
    protected abstract def produce(& : Batch, BatchPosition -> Nil) : Nil
  end

  # A synchronous destination. Accept one owned batch at a time. Return an
  # explicit failure receipt when possible. An exception means unknown effects.
  abstract class BatchSink
    # The ordered input contract if fixed before the first write.
    def schema : Schema?
      nil
    end

    # :nodoc:
    # Refuse an impossible resource combination before starting a one-shot source.
    def check_source(source : BatchSource) : Nil
    end

    # Validate the batch before causing effects and return delivery evidence.
    abstract def accept(batch : Batch) : BatchReceipt
  end

  # Terminal record of one transfer. It retains receipts and errors, never
  # the batches themselves. Inspect both errors and the last receipt on failure.
  class TransferReport
    # Read, decoding, source metadata or receipt-budget failure.
    getter source_error : Exception?
    # Failed destination admission, unsuccessful receipt or thrown exception.
    getter sink_error : Exception?
    # Total rows in fully accepted attempts. Unknown effects are never counted.
    getter accepted_rows : UInt64
    # Agreed fields when available, including a header with no data rows.
    getter schema : Schema?
    # Whether enumeration reached its normal end. Also inspect `success?` for
    # errors detected at EOF, including a missing required schema.
    getter? source_complete : Bool

    # :nodoc:
    def initialize(@receipts : Array(BatchAttempt), @accepted_rows, @schema, @source_complete,
                   @source_error = nil, @sink_error = nil)
    end

    # Return a detached, ordered list, including any failed destination attempt.
    def receipts : Array(BatchAttempt)
      @receipts.dup
    end

    # Every attempt was accepted and the source finished. For a file export
    # also check the publication result. Success never implies cross-system atomicity.
    def success? : Bool
      source_complete? && source_error.nil? && sink_error.nil?
    end
  end

  # Connect a one-shot source to one sink with synchronous backpressure.
  # The first unsuccessful receipt stops consumption. Earlier accepted batches
  # remain visible. No implicit retry, rollback, queue or background fiber.
  #
  # ```
  # require "crystal-click/formats"
  #
  # source = CrystalClick::FileSource.new("data.native")
  # io = IO::Memory.new
  # report = CrystalClick::Transfer.run(source, CrystalClick::IOSink.new(io, :row_binary))
  # raise "incomplete output" unless report.success?
  # # Save report.schema alongside the headerless bytes.
  # ```
  module Transfer
    # Require exact schema equality, including order and nominal types. An
    # empty stream with no schema fails if the sink declares one or if
    # `strict` is true. `max_receipts` bounds report growth. The first batch
    # beyond that limit can be read but is never submitted to the destination.
    def self.run(source : BatchSource, sink : BatchSink, *, strict : Bool = true,
                 max_receipts : Int32 = 100_000) : TransferReport
      raise ArgumentError.new("max_receipts must be positive") unless max_receipts > 0
      attempts = [] of BatchAttempt
      rows = 0_u64
      schema = nil
      complete = false
      source_error = nil
      sink_error = nil
      begin
        schema = source.schema
        expected = begin
          sink.check_source(source)
          sink.schema
        rescue ex
          return TransferReport.new(attempts, rows, schema, false, sink_error: ex)
        end
        if expected && schema && expected != schema
          sink_error = TransferError.new("destination schema mismatch")
        else
          source.each do |batch, position|
            schema ||= batch.schema
            # A header is metadata, never an INSERT or a published part.
            if batch.row_count.zero?
              if expected && expected != schema
                sink_error = TransferError.new("destination schema mismatch")
                break
              end
              next
            end
            if attempts.size >= max_receipts
              source_error = TransferError.new("transfer receipt limit exceeded")
              break
            end
            receipt = if expected && expected != batch.schema
                        BatchReceipt.new(:rejected, error: TransferError.new("destination schema mismatch"))
                      else
                        begin
                          sink.accept(batch)
                        rescue ex
                          BatchReceipt.new(:unknown, error: ex)
                        end
                      end
            attempts << BatchAttempt.new(position, batch.row_count, receipt)
            unless receipt.accepted?
              sink_error = receipt.error || TransferError.new("destination returned #{receipt.status}")
              break
            end
            rows += batch.row_count.to_u64
          end
          unless sink_error || source_error
            complete = true
            schema ||= source.schema
            if !schema && (strict || expected)
              source_error = TransferError.new("source schema unavailable")
            elsif expected && expected != schema
              sink_error = TransferError.new("destination schema mismatch")
            end
          end
        end
      rescue ex
        source_error = ex
      end
      TransferReport.new(attempts, rows, schema, complete, source_error, sink_error)
    end
  end
end
