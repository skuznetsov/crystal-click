module CrystalClick
  # :nodoc:
  # Scope-owned shared mapping for checked Compact mark scans.
  # Every read still opens and validates the current path first; this owner
  # reuses bytes only when that opened descriptor names the mapped source.
  class CompactRetainedDataMappingCache
    getter frame_cursor : CompactScanFrameCursor?
    @data_path : String
    @data_size : Int64
    @mapping : MMapDataSource::MappedFile?
    @data : Bytes?
    @source_info : File::Info?
    @reuse_enabled : Bool

    # A scan budget charges the opened data source once while its mapping is
    # retained. Ordinary mapping caches keep the existing per-read charge.
    def initialize(@data_path : String, @data_size : Int64, @scan_budget : CompressedStreamBudget? = nil, frame_index : CompressedFrameIndex? = nil)
      @mapping = nil
      @data = nil
      @source_info = nil
      @reuse_enabled = true
      @frame_cursor = @scan_budget.try { |budget| CompactScanFrameCursor.new(budget, frame_index) }
    end

    def scan_budget?(budget : CompressedStreamBudget) : Bool
      if scan_budget = @scan_budget
        unless scan_budget.same?(budget)
          raise ArgumentError.new("Compact scan mapping cache requires its original transport budget")
        end
        true
      else
        false
      end
    end

    def checked_or_create(
      data_path : String,
      data_size : Int64,
      file : MMapDataSource::OpenDescriptor,
      opened_info : File::Info,
    ) : Bytes?
      unless @reuse_enabled
        @scan_budget.try &.reserve_file_bytes(data_size)
        return nil
      end
      unless data_path == @data_path && data_size == @data_size
        raise CorruptPartError.new("Compact scan mapping cache does not match its data source")
      end
      unless opened_info.file? && opened_info.size == @data_size
        @reuse_enabled = false
        return nil
      end

      if expected_info = @source_info
        if same_source?(expected_info, opened_info)
          return @data
        end
        @scan_budget.try &.reserve_file_bytes(data_size)
        @reuse_enabled = false
        return nil
      end

      @scan_budget.try &.reserve_file_bytes(data_size)

      mapping = MMapDataSource.map_shared_file(file, data_size)
      unless mapping
        @reuse_enabled = false
        return nil
      end
      @mapping = mapping
      @source_info = opened_info
      @data = mapping.bytes
    end

    def close : Nil
      if mapping = @mapping
        @mapping = nil
        @data = nil
        @source_info = nil
        {% if flag?(:read_rows_profile) %}
          unmap_started = Time.instant
        {% end %}
        begin
          mapping.close
        ensure
          {% if flag?(:read_rows_profile) %}
            unmap_finished = Time.instant
            ReadRowsProfile.current_worker?.try &.add_unmapping(ReadRowsProfile.elapsed_ns_between(unmap_started, unmap_finished))
          {% end %}
        end
      end
      nil
    end

    private def same_source?(left : File::Info, right : File::Info) : Bool
      left.same_file?(right) && left.size == right.size && left.modification_time == right.modification_time
    end
  end
end
