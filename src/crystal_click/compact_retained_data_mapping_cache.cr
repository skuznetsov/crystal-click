module CrystalClick
  # :nodoc:
  # Scope-owned shared mapping for checked Compact mark scans.
  # Every read still opens and validates the current path first; this owner
  # reuses bytes only when that opened descriptor names the mapped source.
  class CompactRetainedDataMappingCache
    @data_path : String
    @data_size : Int64
    @mapping : MMapDataSource::MappedFile?
    @data : Bytes?
    @source_info : File::Info?
    @reuse_enabled : Bool

    def initialize(@data_path : String, @data_size : Int64)
      @mapping = nil
      @data = nil
      @source_info = nil
      @reuse_enabled = true
    end

    def checked_or_create(
      data_path : String,
      data_size : Int64,
      file : MMapDataSource::OpenDescriptor,
      opened_info : File::Info,
    ) : Bytes?
      return nil unless @reuse_enabled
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
        @reuse_enabled = false
        return nil
      end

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
