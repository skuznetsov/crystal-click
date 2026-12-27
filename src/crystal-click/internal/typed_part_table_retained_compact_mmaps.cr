module CrystalClick
  # :nodoc:
  # Lexically owns read-only Compact data mappings for repeated typed scans.
  class CompactRetainedMmapSession
    @table : TypedPartTable
    @owner_fiber : Fiber
    @mappings : Hash(String, CompactRetainedDataMapping)
    @scanning : Bool
    @closed : Bool

    private def initialize(@table : TypedPartTable)
      @owner_fiber = Fiber.current
      @mappings = Hash(String, CompactRetainedDataMapping).new
      @scanning = false
      @closed = false
    end

    def self.with(
      table : TypedPartTable,
      &block : CompactRetainedMmapSession -> T
    ) : T forall T
      session = new(table)
      result = uninitialized T
      primary_error = nil.as(Exception?)

      begin
        result = yield session
      rescue ex : Exception
        primary_error = ex
      ensure
        begin
          session.close_from_scope!
        rescue cleanup_error : Error
          if error = primary_error
            primary_error = MMapCleanupError.new(error, cleanup_error)
          else
            primary_error = cleanup_error
          end
        end
      end

      raise primary_error.not_nil! if primary_error
      result
    end

    def scan_typed_parallel(
      workers : Int,
      batch_rows : Int = WidePartTable::DEFAULT_BATCH_ROWS,
      & : WidePartTableBatch -> Nil
    ) : Nil
      ensure_owner!
      raise ArgumentError.new("retained Compact mmap session is closed") if @closed
      raise ArgumentError.new("retained Compact mmap session is already scanning") if @scanning

      @scanning = true
      begin
        # W1 may take the established per-mark fallback when a complete LC
        # plan does not fit. Such a scan does not touch the retained mapping,
        # so validate any earlier pin before it can publish a callback.
        @mappings.each_value(&.validate_source_info!) if @table.retained_compact_serial_scan?(workers)

        provider = ->(context : CompactPartPhysicalContext, budget : CompressedStreamBudget) do
          acquire_mapping(context, budget)
        end
        @table.scan_typed_parallel_dispatch(workers, batch_rows, provider) do |batch|
          yield batch
        end
      ensure
        @scanning = false
      end
      nil
    end

    protected def close_from_scope! : Nil
      ensure_owner!
      raise ArgumentError.new("retained Compact mmap session is already scanning") if @scanning
      return nil if @closed

      @closed = true
      first_error = nil.as(Error?)
      @mappings.each_value do |mapping|
        begin
          mapping.close
        rescue ex : Error
          first_error ||= ex
        end
      end
      @mappings.clear
      raise first_error.not_nil! if first_error
      nil
    end

    private def acquire_mapping(
      context : CompactPartPhysicalContext,
      budget : CompressedStreamBudget,
    ) : CompactRetainedDataMapping
      ensure_owner!
      raise CorruptPartError.new("Compact retained mmap provider ran outside an active session scan") unless @scanning
      raise CorruptPartError.new("Compact retained mmap session is closed") if @closed

      path = context.data_path
      if mapping = @mappings[path]?
        mapping.validate_context!(path, context.data_size)
        mapping
      else
        mapping = CompactRetainedDataMapping.new(path, context.data_size, budget)
        @mappings[String.new(path.to_slice)] = mapping
        mapping
      end
    end

    private def ensure_owner! : Nil
      unless Fiber.current.same?(@owner_fiber)
        raise ArgumentError.new("retained Compact mmap session must be used by its owner fiber")
      end
      nil
    end
  end

  class TypedPartTable
    # Keep a lazily acquired, read-only data.bin mapping for repeated exact
    # Compact root LowCardinality(String) typed scans. The session is valid
    # only inside this block and permits one owner-fiber scan at a time.
    def with_retained_compact_mmaps(
      &block : CompactRetainedMmapSession -> T
    ) : T forall T
      unless retained_compact_mmap_candidate?
        raise UnsupportedFormatError.new("retained Compact mmap session requires exact root Compact LowCardinality selections")
      end

      CompactRetainedMmapSession.with(self) do |session|
        yield session
      end
    end

    private def retained_compact_mmap_candidate? : Bool
      return false if @projection_selected || @entries.empty?
      @entries.all? do |entry|
        entry.reader.as?(CompactPartTable).try(&.parallel_low_cardinality_string_scan_candidate?) || false
      end
    end

    protected def retained_compact_serial_scan?(workers : Int) : Bool
      return true if workers == 1
      positive_marks = 0
      @part_mark_row_counts.each do |marks|
        marks.each do |rows|
          positive_marks += 1 if rows > 0_u64
          return false if positive_marks > 1
        end
      end
      positive_marks <= 1
    end
  end
end
