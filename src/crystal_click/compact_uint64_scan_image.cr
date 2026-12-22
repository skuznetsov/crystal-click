require "./compact_scan_source_stamp"
require "./compact_scan_frame_decoder"

module CrystalClick
  # One scan-local view of Compact data.bin, with frame descriptors bound to
  # the admitted mark grid. Live mappings check their geometry at open.
  # Snapshot scans borrow bytes whose geometry was checked at capture.
  class CompactUInt64ScanImage
    include CompactScanFrameDecoder
    getter data : Bytes
    getter frame_index : CompressedFrameIndex
    getter transport_budget : CompressedStreamBudget

    @mapping : MMapDataSource::MappedFile?
    @retained_mapping : CompactRetainedDataMapping?
    @context : CompactPartPhysicalContext
    @data_path : String
    @data_size : Int64
    @source_info : File::Info
    @source_stamp : CompactScanSourceStamp?
    @owned_snapshot : Bool
    @session_cache : CompactArrayNullableUInt64LaneCache | CompactEventSnapshotRangeCache | Nil
    @closed : Bool
    @sealed_index : CompressedFrameIndex?
    @fingerprint : CompressedFrameFingerprint? = nil
    @decoded : Bytes? = nil
    @reusable_bytes : CompactColumnarReusableBytes? = nil

    def initialize(
      context : CompactPartPhysicalContext,
      budget : CompressedStreamBudget,
      expected_source_info : File::Info? = nil,
      retained_mapping : CompactRetainedDataMapping? = nil,
      guard_source_changes : Bool = false,
      detach_index : Bool = false,
      expected_source_stamp : CompactScanSourceStamp? = nil,
    )
      @context = context
      @data_path = context.data_path
      @data_size = context.data_size
      @transport_budget = budget
      @sealed_index = detach_index ? context.frame_index.detached_copy : nil
      @frame_index = context.frame_index
      @closed = false
      @owned_snapshot = false
      @session_cache = nil
      @retained_mapping = retained_mapping
      stamp = CompactScanSourceStamp.read(@data_path) if guard_source_changes
      @source_stamp = stamp
      expected_source_info ||= stamp.try(&.info)

      if owner = retained_mapping
        expected = expected_source_info ||
                   raise(CorruptPartError.new("Compact retained scan image requires an expected source identity"))
        bytes = owner.checked_data(@data_path, @data_size, expected, expected_source_stamp)
        budget.reserve_file_bytes(@data_size)
        validate_source_stamp! if stamp
        (@sealed_index || @frame_index).validate_data_geometry!(bytes, budget.limits, budget)
        validate_source_stamp! if stamp
        @mapping = nil
        @source_info = owner.source_info
        @data = bytes
      else
        {% if flag?(:nested_columnar_profile) %}
          mapping_started = Time.instant
        {% end %}
        mapping, source_info = open_mapping(budget, expected_source_info, shared: guard_source_changes || detach_index, immutable_scan: detach_index)
        begin
          {% if flag?(:nested_columnar_profile) %}
            if prof = NestedColumnarProfile.current?
              prof.mapping_ns += NestedColumnarProfile.elapsed(mapping_started)
              prof.mapping_calls += 1
            end
          {% end %}
          bytes = mapping.bytes
          validate_source_stamp! if stamp
          (@sealed_index || @frame_index).validate_data_geometry!(bytes, budget.limits, budget)
          validate_source_stamp! if stamp
        rescue ex
          begin
            mapping.close
          rescue cleanup_error : Error
            raise MMapCleanupError.new(ex, cleanup_error)
          end
          raise ex
        end
        @mapping = mapping
        @source_info = source_info
        @data = bytes
      end
    end

    private def initialize(
      snapshot : CompactAuthenticatedDataSnapshot,
      @transport_budget : CompressedStreamBudget,
      nullable_lane_cache : CompactArrayNullableUInt64LaneCache?,
      event_range_cache : CompactEventSnapshotRangeCache?,
    )
      if nullable_lane_cache && event_range_cache
        raise ArgumentError.new("Compact scan image cannot own two session caches")
      end
      @session_cache = nullable_lane_cache || event_range_cache
      @context = snapshot.context
      @data_path = @context.data_path
      @data_size = @context.data_size
      @frame_index = @context.frame_index
      @source_info = snapshot.source_info
      @data = snapshot.data
      @closed = false
      @owned_snapshot = true
    end

    protected def self.from_authenticated_snapshot(
      snapshot : CompactAuthenticatedDataSnapshot,
      budget : CompressedStreamBudget,
      nullable_lane_cache : CompactArrayNullableUInt64LaneCache? = nil,
      event_range_cache : CompactEventSnapshotRangeCache? = nil,
    ) : self
      new(snapshot, budget, nullable_lane_cache, event_range_cache)
    end

    # The private snapshot's exact nullable-pair cache remains owned by the
    # lexical session and is shared by its disjoint mark workers.
    protected def nullable_lane_cache : CompactArrayNullableUInt64LaneCache?
      @session_cache.as?(CompactArrayNullableUInt64LaneCache)
    end

    # The explicit event snapshot session owns this cache across fresh scans.
    protected def event_range_cache : CompactEventSnapshotRangeCache?
      @session_cache.as?(CompactEventSnapshotRangeCache)
    end

    # Only a verified owned image may use a fresh budget in place of the
    # admitted reader's existing cumulative budget.
    protected def belongs_to_budget?(admitted : CompressedStreamBudget) : Bool
      @transport_budget.same?(admitted) || (@owned_snapshot && @context.transport_budget.same?(admitted))
    end

    def self.supports_source_change_guard? : Bool
      {{ flag?(:unix) }}
    end

    # :nodoc:
    # Only the opaque scoped reader may bind reusable storage. Ordinary marks
    # retain their detached result owners.
    protected def bind_reusable_bytes!(storage : CompactColumnarReusableBytes) : Nil
      raise ArgumentError.new("Compact scan image is closed") if @closed
      raise ArgumentError.new("Compact scan image storage already bound") if @reusable_bytes
      @reusable_bytes = storage
      nil
    end

    private def result_storage(size : Int32) : Bytes
      if storage = @reusable_bytes
        storage.reserve(size)
      else
        Bytes.new(size)
      end
    end

    # A worker checks before using the mapping. The ordered consumer checks
    # again before handing off a prefetched batch. Touched frame checksums
    # are still authenticated by the decoder.
    def validate_unchanged_source! : Nil
      raise CorruptPartError.new("Compact scan image is closed") if @closed
      validate_source_stamp! unless @owned_snapshot
      nil
    end

    # Revalidates both the LC-plan identity and the current path before a
    # callback or any later indexed read can touch this mapping.
    def validate_source_info!(expected_info : File::Info) : Nil
      raise CorruptPartError.new("Compact scan image is closed") if @closed
      raise ArgumentError.new("owned Compact snapshot image has no live source identity") if @owned_snapshot
      @retained_mapping.try(&.validate_expected_source_info!(expected_info))
      current_info = data_file_info
      unless same_source?(@source_info, expected_info) && same_source?(@source_info, current_info)
        raise CorruptPartError.new("Compact data source changed during scan image use")
      end
      nil
    end

    # Proves that a worker's physical context refers to this same immutable
    # source/index pair before it borrows the scan image.
    def validate_context!(context : CompactPartPhysicalContext) : Nil
      raise CorruptPartError.new("Compact scan image is closed") if @closed
      unless context.same?(@context)
        raise CorruptPartError.new("Compact scan image does not match its admitted part context")
      end
      if mapping = @retained_mapping
        # The context is the admitted owner above. Its public path accessor
        # copies the String, so use the detached path captured at image open.
        mapping.validate_context!(@data_path, @data_size)
        mapping.validate_expected_source_info!(@source_info)
      end
      nil
    end

    def close : Nil
      return nil if @closed
      @closed = true
      begin
        @mapping.try(&.close)
      ensure
        @data = Bytes.empty if @owned_snapshot
        @session_cache = nil
        @reusable_bytes = nil
        @decoded = nil
        @fingerprint = nil
      end
      nil
    end

    # Read only through the private, geometry-validated index. The boundary
    # frame is retained as owned decoded bytes and authenticated on every hit.
    def read_immutable_columnar_range(start : Int64, finish : Int64) : Bytes
      index = @sealed_index || raise(ArgumentError.new("Compact image has no sealed index"))
      raise CorruptPartError.new("Compact scan image is closed") if @closed
      budget = @transport_budget
      budget.reserve_records(1_i64)
      if start < 0 || finish < start || finish > index.logical_size || finish - start > Int32::MAX
        raise ArgumentError.new("Compact scan range is outside the admitted stream")
      end
      read_bound(@data, index, start, finish, budget)
    end

    def read_immutable_columnar_ranges(ranges : Array({Int64, Int64})) : Array(Bytes)
      index = @sealed_index || raise(ArgumentError.new("Compact image has no sealed index"))
      raise CorruptPartError.new("Compact scan image is closed") if @closed
      CompressedMarkReader.read_ranges_indexed(@data, index, ranges, @transport_budget)
    end

    # Serial scans use a lexical image scope so mmap cleanup preserves both
    # the callback exception and a possible unmap failure.
    def self.with_context(
      context : CompactPartPhysicalContext,
      budget : CompressedStreamBudget,
      detach_index : Bool = false,
      & : CompactUInt64ScanImage -> Nil
    ) : Nil
      image = new(context, budget, detach_index: detach_index)
      callback_error = nil.as(Exception?)
      begin
        yield image
      rescue ex
        callback_error = ex
        raise ex
      ensure
        close_preserving_error!(image, callback_error)
      end
      nil
    end

    # Called by the scan loop for a cache-owned image that is created lazily
    # during mark materialization.
    def self.close_preserving_error!(image : CompactUInt64ScanImage, original_error : Exception?) : Nil
      begin
        image.close
      rescue cleanup_error : Error
        if original = original_error
          raise MMapCleanupError.new(original, cleanup_error)
        end
        raise cleanup_error
      end
      nil
    end

    private def open_mapping(
      budget : CompressedStreamBudget,
      expected_source_info : File::Info?,
      shared : Bool,
      immutable_scan : Bool = false,
    ) : {MMapDataSource::MappedFile, File::Info}
      data_path = @data_path
      data_size = @data_size
      use_scoped_descriptor = immutable_scan && expected_source_info.nil?
      info_before = source_info(data_path, single_stat: use_scoped_descriptor)
      raise CorruptPartError.new("Compact data file size changed") unless info_before.size == data_size
      {% if flag?(:unix) %}
        if use_scoped_descriptor
          budget.reserve_file_bytes(data_size)
          mapping = MMapDataSource.open_mapped_file_without_following(data_path, data_size, budget.limits.max_file_bytes) do |opened_info|
            unless same_source?(info_before, opened_info)
              raise CorruptPartError.new("Compact data source changed before scan image mmap")
            end
            nil
          end
          return {mapping, info_before}
        end
      {% end %}
      if expected = expected_source_info
        unless same_source?(expected, info_before)
          raise CorruptPartError.new("Compact data source changed before scan image open")
        end
      end

      if expected = expected_source_info
        descriptor_info = nil.as(File::Info?)
        mapping = MMapDataSource.open_mapped_file(data_path, data_size, budget.limits.max_file_bytes, shared: shared) do |opened_info|
          unless same_source?(expected, opened_info) && same_source?(info_before, opened_info)
            raise CorruptPartError.new("Compact data source changed before scan image mmap")
          end
          # Charge only after the opened descriptor has been bound to the LC
          # plan, immediately before mmap.
          budget.reserve_file_bytes(data_size)
          descriptor_info = opened_info
          nil
        end
        begin
          opened_source = descriptor_info || raise(CorruptPartError.new("Compact scan image lost its opened descriptor identity"))
          current_info = source_info(data_path)
          unless same_source?(opened_source, current_info) && current_info.size == data_size && same_source?(expected, opened_source)
            raise CorruptPartError.new("Compact data source changed while opening scan image")
          end
          {mapping, opened_source}
        rescue ex
          begin
            mapping.close
          rescue cleanup_error : Error
            raise MMapCleanupError.new(ex, cleanup_error)
          end
          raise ex
        end
      else
        # Preserve eager all-UInt64 accounting and mapping behavior.
        budget.reserve_file_bytes(data_size)
        mapping = MMapDataSource.open_mapped_file(data_path, data_size, budget.limits.max_file_bytes, shared: shared)
        {mapping, info_before}
      end
    end

    private def validate_source_stamp! : Nil
      stamp = @source_stamp || raise(CorruptPartError.new("Compact scan image has no source stamp"))
      unless stamp.matches?(CompactScanSourceStamp.read(@data_path))
        raise CorruptPartError.new("Compact data source changed during parallel scan image use")
      end
      nil
    end

    private def source_info(data_path : String, single_stat : Bool = false) : File::Info
      info = File.info?(data_path, follow_symlinks: false) ||
             raise(CorruptPartError.new("Compact data file is missing or inaccessible"))
      # The immutable path also opens with O_NOFOLLOW and checks the descriptor
      # against this lstat. Other live paths keep their existing second lookup.
      symlink = single_stat ? info.type.symlink? : File.symlink?(data_path)
      raise CorruptPartError.new("Compact data file must not be a symbolic link") if symlink
      raise CorruptPartError.new("Compact data file is not a regular file") unless info.type.file?
      info
    rescue ex : IO::Error
      raise CorruptPartError.new(ex.message || "cannot inspect Compact data file")
    end

    private def data_file_info : File::Info
      source_info(@data_path)
    end

    private def same_source?(left : File::Info, right : File::Info) : Bool
      left.same_file?(right) && left.size == right.size && left.modification_time == right.modification_time
    end
  end
end
