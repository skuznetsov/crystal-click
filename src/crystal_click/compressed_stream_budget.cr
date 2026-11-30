module CrystalClick
  # Consumptive operation budget shared across every lane in one transport.
  # Counts remain charged after a failed operation so retries cannot reset work.
  class CompressedStreamBudget
    # :nodoc:
    # Immutable counters captured after reader admission. A scan operation can
    # start from the same admission charges without inheriting earlier scan
    # work from the reader's lifetime budget.
    struct ChargeSnapshot
      getter file_bytes : Int64
      getter records : Int64
      getter decoded_bytes : Int64
      getter result_bytes : Int64

      def initialize(@file_bytes : Int64, @records : Int64, @decoded_bytes : Int64, @result_bytes : Int64)
      end
    end

    getter limits : CompressedStreamLimits

    @writing : Bool
    @mutex : Thread::Mutex?

    def initialize(
      @limits : CompressedStreamLimits = CompressedStreamLimits.new,
      @writing : Bool = false,
      initial_charges : ChargeSnapshot? = nil,
    )
      @file_byte_count = initial_charges.try(&.file_bytes) || 0_i64
      @record_count = initial_charges.try(&.records) || 0_i64
      @decoded_byte_count = initial_charges.try(&.decoded_bytes) || 0_i64
      @result_byte_count = initial_charges.try(&.result_bytes) || 0_i64
      validate_initial_charges!
      @mutex = nil
    end

    # :nodoc:
    # Creates one fresh per-scan budget while retaining the immutable work
    # already charged to the admitted reader. Later scan counters are excluded.
    def self.with_initial_charges(limits : CompressedStreamLimits, charges : ChargeSnapshot) : CompressedStreamBudget
      new(limits, false, charges)
    end

    # :nodoc:
    def charge_snapshot : ChargeSnapshot
      with_budget_lock do
        ChargeSnapshot.new(@file_byte_count, @record_count, @decoded_byte_count, @result_byte_count)
      end
    end

    def file_byte_count : Int64
      with_budget_lock { @file_byte_count }
    end

    def record_count : Int64
      with_budget_lock { @record_count }
    end

    def decoded_byte_count : Int64
      with_budget_lock { @decoded_byte_count }
    end

    def result_byte_count : Int64
      with_budget_lock { @result_byte_count }
    end

    # :nodoc:
    # Enable before sharing this budget across parallel reads. Ordinary readers
    # keep the original lock-free serial path.
    def enable_synchronization! : Nil
      @mutex ||= Thread::Mutex.new
      nil
    end

    def writing? : Bool
      @writing
    end

    def self.read_default : CompressedStreamBudget
      new(CompressedStreamLimits.new)
    end

    def self.write_default : CompressedStreamBudget
      new(CompressedStreamLimits.new, true)
    end

    def ensure_direction(writing : Bool) : Nil
      raise ArgumentError.new("compressed stream budget direction mismatch") unless @writing == writing
    end

    def reserve_file_bytes(count : Int64) : Nil
      ensure_nonnegative(count)
      with_budget_lock do
        ensure_capacity(count, @limits.max_file_bytes - @file_byte_count, "file-byte")
        @file_byte_count += count
      end
      nil
    end

    def reserve_records(count : Int64) : Nil
      ensure_nonnegative(count)
      with_budget_lock do
        ensure_capacity(count, @limits.max_records - @record_count, "header-record")
        @record_count += count
      end
      nil
    end

    # Charges a bounded pass one record at a time before yielding each record.
    # When the full known pass fits, reserve its credits under one lock and run
    # the checks outside the lock. If a check exits early, return the unused
    # suffix so only attempted records remain charged. When the full pass does
    # not fit, retain incremental charging to preserve the existing prefix and
    # limit-error order.
    # :nodoc:
    def each_charged_record(count : Int32, & : Int32 -> Nil) : Nil
      count_i64 = count.to_i64
      ensure_nonnegative(count_i64)

      if try_reserve_records(count_i64)
        consumed = 0_i32
        begin
          count.times do |record_index|
            consumed += 1
            yield record_index
          end
        ensure
          unused = count - consumed
          refund_records(unused.to_i64) if unused > 0
        end
      else
        count.times do |record_index|
          reserve_records(1_i64)
          yield record_index
        end
      end
      nil
    end

    def reserve_decoded_bytes(count : Int64) : Nil
      ensure_nonnegative(count)
      with_budget_lock do
        ensure_capacity(count, @limits.max_decoded_bytes - @decoded_byte_count, "decoded-byte")
        @decoded_byte_count += count
      end
      nil
    end

    def reserve_result_bytes(count : Int64) : Nil
      ensure_nonnegative(count)
      with_budget_lock do
        ensure_capacity(count, @limits.max_result_bytes - @result_byte_count, "result-byte")
        @result_byte_count += count
      end
      nil
    end

    # Non-mutating whole-operation checks let a column writer prove every
    # aggregate bound before it asks lane owners for detached data or marks.
    # Individual encoders still consume these counters as they produce files.
    def preflight_file_bytes(count : Int64) : Nil
      ensure_nonnegative(count)
      with_budget_lock do
        ensure_capacity(count, @limits.max_file_bytes - @file_byte_count, "file-byte")
      end
      nil
    end

    def preflight_records(count : Int64) : Nil
      ensure_nonnegative(count)
      with_budget_lock do
        ensure_capacity(count, @limits.max_records - @record_count, "header-record")
      end
      nil
    end

    def preflight_decoded_bytes(count : Int64) : Nil
      ensure_nonnegative(count)
      with_budget_lock do
        ensure_capacity(count, @limits.max_decoded_bytes - @decoded_byte_count, "decoded-byte")
      end
      nil
    end

    def preflight_result_bytes(count : Int64) : Nil
      ensure_nonnegative(count)
      with_budget_lock do
        ensure_capacity(count, @limits.max_result_bytes - @result_byte_count, "result-byte")
      end
      nil
    end

    private def with_budget_lock(& : -> T) : T forall T
      if mutex = @mutex
        mutex.synchronize { yield }
      else
        yield
      end
    end

    private def ensure_nonnegative(count : Int64) : Nil
      raise ArgumentError.new("negative compressed stream budget charge") if count < 0
    end

    private def try_reserve_records(count : Int64) : Bool
      with_budget_lock do
        remaining = @limits.max_records - @record_count
        if remaining >= count
          @record_count += count
          true
        else
          false
        end
      end
    end

    private def refund_records(count : Int64) : Nil
      with_budget_lock { @record_count -= count }
      nil
    end

    private def validate_initial_charges! : Nil
      unless @file_byte_count >= 0 && @file_byte_count <= @limits.max_file_bytes &&
             @record_count >= 0 && @record_count <= @limits.max_records &&
             @decoded_byte_count >= 0 && @decoded_byte_count <= @limits.max_decoded_bytes &&
             @result_byte_count >= 0 && @result_byte_count <= @limits.max_result_bytes
        raise ArgumentError.new("initial compressed stream charges exceed their limits")
      end
      nil
    end

    private def ensure_capacity(count : Int64, remaining : Int64, kind : String) : Nil
      if remaining < 0 || count > remaining
        message = "compressed stream #{kind} limit exceeded"
        if @writing
          raise UnsupportedFormatError.new(message)
        else
          raise CorruptPartError.new(message)
        end
      end
    end
  end
end
