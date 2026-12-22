module CrystalClick
  # :nodoc:
  # Block-owned read-only Compact data mapping. A scan borrows this mapping
  # through operation-local checked views; only the session closes the owner.
  class CompactRetainedDataMapping
    getter source_info : File::Info

    @mapping : MMapDataSource::MappedFile
    @data : Bytes
    @data_path : String
    @data_size : Int64
    @closed : Bool
    @scan_file_credit_budget : CompressedStreamBudget?
    @scan_file_credit_reserved : Bool

    # Opt in only when one serial scan owns this mapping. Reusable mapping
    # sessions use the default per-read accounting.
    def initialize(
      data_path : String,
      data_size : Int64,
      budget : CompressedStreamBudget,
      charge_once_per_scan : Bool = false,
      without_following : Bool = false,
    )
      @data_path = String.new(data_path.to_slice)
      @data_size = data_size
      @closed = false
      @scan_file_credit_budget = charge_once_per_scan ? budget : nil
      @scan_file_credit_reserved = false
      budget.preflight_file_bytes(@data_size)

      info_before = current_source_info
      unless info_before.size == @data_size
        raise CorruptPartError.new("Compact data file size changed")
      end

      bind_descriptor = ->(opened_info : File::Info) do
        unless same_source?(info_before, opened_info)
          raise CorruptPartError.new("Compact data source changed before retained mmap")
        end
        nil
      end
      mapping = if without_following
                  {% if flag?(:unix) %}
                    MMapDataSource.open_mapped_file_without_following(@data_path, @data_size, budget.limits.max_file_bytes, &bind_descriptor)
                  {% else %}
                    raise UnsupportedFormatError.new("Compact no-follow mmap requires Unix")
                  {% end %}
                else
                  MMapDataSource.open_mapped_file(@data_path, @data_size, budget.limits.max_file_bytes, shared: true, &bind_descriptor)
                end
      @mapping = mapping

      source_info, mapped_bytes = begin
        opened_source = info_before
        current_info = current_source_info
        unless same_source?(opened_source, current_info) && current_info.size == @data_size
          raise CorruptPartError.new("Compact data source changed while opening retained mmap")
        end
        {opened_source, mapping.bytes}
      rescue ex
        begin
          mapping.close
        rescue cleanup_error : Error
          raise MMapCleanupError.new(ex, cleanup_error)
        end
        raise ex
      end
      @source_info = source_info
      @data = mapped_bytes
    end

    # :nodoc:
    # Credit file bytes after checked_data has rebound the current path to
    # this retained source. Default and foreign-budget accesses keep the
    # normal per-read charge.
    def reserve_file_bytes_for_read!(budget : CompressedStreamBudget) : Nil
      if scan_budget = @scan_file_credit_budget
        if scan_budget.same?(budget)
          unless @scan_file_credit_reserved
            budget.reserve_file_bytes(@data_size)
            # Keep a failed reservation retryable; counts remain consumptive
            # only after the budget has accepted this mapping's credit.
            @scan_file_credit_reserved = true
          end
          return nil
        end
      end
      budget.reserve_file_bytes(@data_size)
      nil
    end

    def validate_context!(data_path : String, data_size : Int64) : Nil
      raise CorruptPartError.new("Compact retained mmap is closed") if @closed
      unless data_path == @data_path && data_size == @data_size
        raise CorruptPartError.new("Compact retained mmap does not match its admitted data source")
      end
      nil
    end

    def validate_source_info!(expected_info : File::Info? = nil) : Nil
      raise CorruptPartError.new("Compact retained mmap is closed") if @closed
      current_info = current_source_info
      unless same_source?(@source_info, current_info) && current_info.size == @data_size
        raise CorruptPartError.new("Compact data source changed during retained mmap use")
      end
      validate_expected_source_info!(expected_info) if expected_info
      nil
    end

    def validate_expected_source_info!(expected_info : File::Info?) : Nil
      raise CorruptPartError.new("Compact retained mmap is closed") if @closed
      if expected = expected_info
        unless same_source?(@source_info, expected)
          raise CorruptPartError.new("Compact data source differs from the retained mmap")
        end
      end
      nil
    end

    # Bind each physical transport access to the source identity and size
    # before exposing bytes to a decoder.
    def checked_data(data_path : String, data_size : Int64, expected_info : File::Info? = nil, expected_stamp : CompactScanSourceStamp? = nil) : Bytes
      validate_context!(data_path, data_size)
      current_info = if stamp = expected_stamp
                       current_stamp = CompactScanSourceStamp.read(data_path)
                       unless stamp.matches?(current_stamp)
                         raise CorruptPartError.new("Compact data source changed during retained mmap use")
                       end
                       current_stamp.info
                     else
                       current_source_info
                     end
      unless same_source?(@source_info, current_info) && current_info.size == @data_size
        raise CorruptPartError.new("Compact data source changed during retained mmap use")
      end
      validate_expected_source_info!(expected_info) if expected_info
      @data
    end

    def close : Nil
      return nil if @closed
      @closed = true
      @mapping.close
    end

    private def current_source_info : File::Info
      info = File.info?(@data_path, follow_symlinks: false) ||
             raise(CorruptPartError.new("Compact data file is missing or inaccessible"))
      raise(CorruptPartError.new("Compact data file is not a regular file")) unless info.type.file?
      info
    rescue ex : IO::Error
      raise CorruptPartError.new(ex.message || "cannot inspect Compact data file")
    end

    private def same_source?(left : File::Info, right : File::Info) : Bool
      left.same_file?(right) && left.size == right.size && left.modification_time == right.modification_time
    end
  end
end
