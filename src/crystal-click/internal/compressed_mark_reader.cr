module CrystalClick
  # Reads one paired adaptive mark grid and returns an owned selected window.
  # The data mapping is callback-scoped; only the copied result survives it.
  module CompressedMarkReader
    MARK_RECORD_SIZE = 24

    private struct RangeSpan
      getter start : Int64
      getter finish : Int64
      getter output_index : Int32

      def initialize(@start : Int64, @finish : Int64, @output_index : Int32)
      end
    end

    def self.read(
      data_path : String,
      marks_path : String,
      expected_data_size : Int64,
      expected_mark_size : Int64,
      first_mark : Int = 0,
      mark_count : Int? = nil,
      prefix_size : Int = 0,
      budget : CompressedStreamBudget = CompressedStreamBudget.read_default,
    ) : CompressedMarkWindow
      budget.ensure_direction(false)
      validate_expected_size(expected_data_size, "data")
      validate_expected_size(expected_mark_size, "mark")
      raise ArgumentError.new("first mark must be nonnegative") if first_mark < 0
      raise ArgumentError.new("mark count must be nonnegative") if mark_count && mark_count < 0
      raise ArgumentError.new("prefix size must be nonnegative") if prefix_size < 0
      if prefix_size > Int32::MAX
        raise ArgumentError.new("prefix size exceeds supported in-memory domain")
      end

      limits = budget.limits
      if expected_mark_size > limits.max_mark_bytes
        raise CorruptPartError.new("mark file exceeds configured limit")
      end
      if expected_data_size > Int32::MAX || expected_mark_size > Int32::MAX
        raise CorruptPartError.new("paired file exceeds supported in-memory domain")
      end
      if expected_data_size > Int64::MAX - expected_mark_size
        raise ArgumentError.new("paired file sizes overflow")
      end
      budget.reserve_file_bytes(expected_data_size + expected_mark_size)

      mark_record_count = if expected_mark_size > 0 && expected_mark_size % MARK_RECORD_SIZE == 0
                            expected_mark_size // MARK_RECORD_SIZE
                          else
                            0_i64
                          end
      if mark_record_count > Int32::MAX
        raise CorruptPartError.new("mark grid exceeds supported in-memory domain")
      end
      # Known grid work is charged before mapping or allocating its records.
      budget.reserve_records(mark_record_count) if mark_record_count > 0

      marks = read_marks(marks_path, expected_mark_size, limits, budget, mark_record_count)
      read_mark_window(data_path, expected_data_size, marks, first_mark, mark_count, prefix_size, budget)
    end

    # Inspects and validates the full physical row grid without authenticating
    # or decoding any compressed payload. Returned coordinates and row counts
    # are detached from both mmap lifetimes and parser-owned collections.
    def self.inspect(
      data_path : String,
      marks_path : String,
      expected_data_size : Int64,
      expected_mark_size : Int64,
      prefix_size : Int? = nil,
      budget : CompressedStreamBudget = CompressedStreamBudget.read_default,
    ) : CompressedMarkGrid
      budget.ensure_direction(false)
      validate_expected_size(expected_data_size, "data")
      validate_expected_size(expected_mark_size, "mark")
      if expected_mark_size > budget.limits.max_mark_bytes
        raise CorruptPartError.new("mark file exceeds configured limit")
      end
      if expected_data_size > Int32::MAX || expected_mark_size > Int32::MAX
        raise CorruptPartError.new("paired file exceeds supported in-memory domain")
      end
      if expected_data_size > Int64::MAX - expected_mark_size
        raise ArgumentError.new("paired file sizes overflow")
      end
      if requested_prefix = prefix_size
        if requested_prefix < 0 || requested_prefix > Int32::MAX
          raise ArgumentError.new("prefix size exceeds supported in-memory domain")
        end
      end
      budget.reserve_file_bytes(expected_data_size + expected_mark_size)

      mark_record_count = if expected_mark_size > 0 && expected_mark_size % MARK_RECORD_SIZE == 0
                            expected_mark_size // MARK_RECORD_SIZE
                          else
                            0_i64
                          end
      if mark_record_count > Int32::MAX
        raise CorruptPartError.new("mark grid exceeds supported in-memory domain")
      end
      # Bound proportional mark parsing before mapping or allocating records.
      budget.reserve_records(mark_record_count) if mark_record_count > 0

      marks = read_marks(marks_path, expected_mark_size, budget.limits, budget, mark_record_count)
      inspect_mark_grid(data_path, expected_data_size, marks, prefix_size, budget)
    end

    # Inspects a grid whose mark bytes were already decoded and authenticated
    # by a format-specific adapter. The caller has charged the physical mark
    # file and canonical output through that adapter; this method charges the
    # paired data read and mark-record parsing only.
    def self.inspect_canonical(
      data_path : String,
      expected_data_size : Int64,
      canonical_marks : Bytes,
      prefix_size : Int? = nil,
      budget : CompressedStreamBudget = CompressedStreamBudget.read_default,
    ) : CompressedMarkGrid
      budget.ensure_direction(false)
      validate_expected_size(expected_data_size, "data")
      if expected_data_size > Int32::MAX
        raise CorruptPartError.new("paired file exceeds supported in-memory domain")
      end
      if canonical_marks.size.to_i64 > budget.limits.max_mark_bytes
        raise CorruptPartError.new("canonical mark file exceeds configured limit")
      end
      if requested_prefix = prefix_size
        if requested_prefix < 0 || requested_prefix > Int32::MAX
          raise ArgumentError.new("prefix size exceeds supported in-memory domain")
        end
      end
      budget.reserve_file_bytes(expected_data_size)

      marks = parse_canonical_marks(canonical_marks, budget)
      inspect_mark_grid(data_path, expected_data_size, marks, prefix_size, budget)
    end

    # Checks a caller-admitted fixed-width lane against every adjacent mark
    # position. Strict projection readers use this after the complete frame
    # grid has been inspected, including marks outside a requested window.
    def self.validate_fixed_width_spans!(grid : CompressedMarkGrid, width : Int32) : Nil
      raise ArgumentError.new("fixed-width mark span must be positive") unless width > 0
      grid.mark_count.times do |index|
        expected = grid.row_count_at(index) * width.to_u64
        actual = grid.position_at(index + 1) - grid.position_at(index)
        unless actual.to_u64 == expected
          raise CorruptPartError.new("fixed-width projection lane span does not match its mark row count")
        end
      end
      nil
    end

    # Reads a selected window against authenticated canonical mark bytes. The
    # canonical array is retained by the reader, so later windows only charge
    # the paired data and proportional mark-record parsing work.
    def self.read_canonical(
      data_path : String,
      expected_data_size : Int64,
      canonical_marks : Bytes,
      first_mark : Int = 0,
      mark_count : Int? = nil,
      prefix_size : Int = 0,
      budget : CompressedStreamBudget = CompressedStreamBudget.read_default,
    ) : CompressedMarkWindow
      budget.ensure_direction(false)
      validate_expected_size(expected_data_size, "data")
      raise ArgumentError.new("first mark must be nonnegative") if first_mark < 0
      raise ArgumentError.new("mark count must be nonnegative") if mark_count && mark_count < 0
      raise ArgumentError.new("prefix size must be nonnegative") if prefix_size < 0
      if prefix_size > Int32::MAX || expected_data_size > Int32::MAX
        raise CorruptPartError.new("paired file exceeds supported in-memory domain")
      end
      if canonical_marks.size.to_i64 > budget.limits.max_mark_bytes
        raise CorruptPartError.new("canonical mark file exceeds configured limit")
      end
      budget.reserve_file_bytes(expected_data_size)

      marks = parse_canonical_marks(canonical_marks, budget)
      read_mark_window(data_path, expected_data_size, marks, first_mark, mark_count, prefix_size, budget)
    end

    # Reads an unmarked stream in full. This deliberately rejects empty input:
    # without a paired grid there is no lane-domain evidence for an empty file.
    def self.read_all(
      path : String,
      expected_size : Int64,
      budget : CompressedStreamBudget = CompressedStreamBudget.read_default,
      maximum_output_size : Int64? = nil,
      expected_file_hash : {UInt64, UInt64}? = nil,
    ) : Bytes
      budget.ensure_direction(false)
      validate_expected_size(expected_size, "data")
      if maximum_output_size && maximum_output_size < 0
        raise ArgumentError.new("maximum output size must be nonnegative")
      end
      raise CorruptPartError.new("empty compressed stream is unsupported without a mark grid") if expected_size == 0
      if expected_size > Int32::MAX
        raise CorruptPartError.new("data file exceeds supported in-memory domain")
      end
      budget.reserve_file_bytes(expected_size)
      ensure_not_symlink(path, "data file")

      output = nil.as(Bytes?)
      MMapDataSource.with_file(path, expected_size, budget.limits.max_file_bytes) do |data|
        limits = budget.limits
        if expected_file_hash && CityHashV1.file_hash(data) != expected_file_hash
          raise CorruptPartError.new("compressed file hash does not match checksums.txt")
        end
        index = CompressedFrameIndex.new(data, limits, budget)
        if maximum = maximum_output_size
          if index.logical_size > maximum
            raise CorruptPartError.new("decompressed result exceeds its declared output size")
          end
        end
        decoded_work = 0_i64
        index.frames.each do |frame|
          decoded_work = checked_add(decoded_work, frame.decompressed_size, "decoded work")
          if frame.method == CompressedBlock::METHOD_MULTIPLE
            nested_size = multiple_nested_size(data, frame, limits)
            decoded_work = checked_add(decoded_work, nested_size, "nested decoded work")
          end
        end
        budget.reserve_decoded_bytes(decoded_work)
        if index.logical_size > Int32::MAX
          raise CorruptPartError.new("decompressed result exceeds supported in-memory domain")
        end
        budget.reserve_result_bytes(index.logical_size)

        result = Bytes.new(index.logical_size.to_i)
        workspace = CompressedBlock::DecodeWorkspace.new
        index.frames.each do |frame|
          decoded = decode_touched_frame(data, frame, workspace, limits)
          decoded.copy_to(result[frame.logical_start.to_i, decoded.size])
        end
        output = result
      end
      output.not_nil!
    end

    # Reads ordered logical half-open intervals from an unprefixed compressed
    # stream. Frame indexing is fresh for each call unless an admitted index
    # is explicitly reused; one decoded frame is authenticated and decoded
    # once even when several or duplicate ranges overlap it. Result order and
    # duplicate ranges match the input exactly. A caller-owned workspace can
    # be reused by sequential range reads.
    def self.read_ranges(
      data_path : String,
      expected_data_size : Int64,
      ranges : Array({Int64, Int64}),
      budget : CompressedStreamBudget,
      authenticated_frames : Array(CompressedFrameFingerprint)? = nil,
      expected_frame_index : CompressedFrameIndex? = nil,
      workspace : CompressedBlock::DecodeWorkspace? = nil,
      reuse_expected_frame_index : Bool = false,
      retained_mapping : CompactRetainedDataMapping? = nil,
      retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
    ) : Array(Bytes)
      validate_range_file_request!(expected_data_size, budget)
      if ranges.size > Int32::MAX
        raise CorruptPartError.new("logical range count exceeds supported in-memory domain")
      end

      # Charge even zero-byte ranges before allocating their detached result
      # descriptors. Empty intervals still carry caller-visible order.
      budget.reserve_records(ranges.size.to_i64)
      spans = Array(RangeSpan).new(ranges.size) if ranges.size != 1 || authenticated_frames
      total_result_size = 0_i64
      ranges.each_with_index do |range, index|
        start, finish = range
        if start < 0 || finish < start
          raise ArgumentError.new("logical range must be nonnegative and ordered")
        end
        size = finish - start
        if size > Int32::MAX || size > Int64::MAX - total_result_size
          raise CorruptPartError.new("logical range result exceeds supported in-memory domain")
        end
        total_result_size += size
        spans << RangeSpan.new(start, finish, index.to_i32) if spans && finish > start
      end
      spans.try &.sort_by! { |span| {span.start, span.finish, span.output_index} }
      no_follow_open = {% if flag?(:unix) %} !retained_mapping_cache.nil? {% else %} false {% end %}

      mapped_data = if mapping = retained_mapping
                      # Existing explicit retained mappings keep their original
                      # strict source binding.
                      data = mapping.checked_data(data_path, expected_data_size)
                      mapping.reserve_file_bytes_for_read!(budget)
                      data
                    else
                      preflight_regular_file(data_path, expected_data_size, "data file", no_follow_open)
                      budget.reserve_file_bytes(expected_data_size) unless retained_mapping_cache.try(&.scan_budget?(budget))
                      nil
                    end
      results = nil.as(Array(Bytes)?)
      if data = mapped_data
        results = read_ranges_from_bytes(data, ranges, spans, budget, authenticated_frames, expected_frame_index,
          workspace, reuse_expected_frame_index, total_result_size)
      else
        MMapDataSource.with_file(
          data_path,
          expected_data_size,
          budget.limits.max_file_bytes,
          retained_mapping_cache: retained_mapping_cache,
        ) do |data|
          results = read_ranges_from_bytes(data, ranges, spans, budget, authenticated_frames, expected_frame_index,
            workspace, reuse_expected_frame_index, total_result_size)
        end
      end
      results.not_nil!
    end

    # :nodoc:
    # Detached singleton read with the same live descriptor and charge order
    # as read_ranges. An expected index still checks every current header.
    # A caller combining adjacent ranges pays their full record count here.
    def self.read_single_range(
      data_path : String,
      expected_data_size : Int64,
      start : Int64,
      finish : Int64,
      budget : CompressedStreamBudget,
      expected_frame_index : CompressedFrameIndex? = nil,
      reuse_expected_frame_index : Bool = false,
      retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
      range_record_count : Int32 = 1_i32,
    ) : Bytes
      validate_range_file_request!(expected_data_size, budget)
      reserve_range_records!(start, finish, budget, range_record_count)
      scan_cache = retained_mapping_cache.try(&.scan_budget?(budget)) || false
      if scan_cache && (expected_frame_index || reuse_expected_frame_index)
        raise ArgumentError.new("Compact scan cursor cannot override an expected frame index")
      end

      no_follow_open = {% if flag?(:unix) %} !retained_mapping_cache.nil? {% else %} false {% end %}
      preflight_regular_file(data_path, expected_data_size, "data file", no_follow_open)
      budget.reserve_file_bytes(expected_data_size) unless scan_cache
      output = nil.as(Bytes?)
      MMapDataSource.with_file(
        data_path,
        expected_data_size,
        budget.limits.max_file_bytes,
        retained_mapping_cache: retained_mapping_cache,
      ) do |data|
        output = if cursor = retained_mapping_cache.try(&.frame_cursor)
                   cursor.read(data, start, finish, budget)
                 elsif expected_frame_index.nil? && !reuse_expected_frame_index
                   admission = CompressedFrameIndex.admit_single_range(
                     data, budget.limits, budget, {start, finish},
                   )
                   case admission
                   when CompressedFrameDescriptor
                     read_live_single_whole_frame_payload(data, admission, budget)
                   when CompressedFrameIndex
                     read_live_single_range_payload(data, admission, start, finish, budget)
                   end
                 else
                   index = frame_index_for_read(data, budget, expected_frame_index, reuse_expected_frame_index)
                   read_live_single_range_payload(data, index, start, finish, budget)
                 end
      end
      output.not_nil!
    end

    # :nodoc:
    # Reads one scalar interval from a retained Compact mapping. Keep this
    # path paired with read_ranges' admission, full live geometry check, and
    # single-interval decode so callers can avoid singleton range/result
    # arrays without weakening the per-read source or frame guards.
    def self.read_retained_range(
      data_path : String,
      expected_data_size : Int64,
      start : Int64,
      finish : Int64,
      budget : CompressedStreamBudget,
      expected_frame_index : CompressedFrameIndex,
      retained_mapping : CompactRetainedDataMapping,
    ) : Bytes
      validate_range_file_request!(expected_data_size, budget)
      reserve_range_records!(start, finish, budget, 1_i32)

      data = retained_mapping.checked_data(data_path, expected_data_size)
      retained_mapping.reserve_file_bytes_for_read!(budget)
      index = frame_index_for_read(data, budget, expected_frame_index, true)
      read_live_single_range_payload(data, index, start, finish, budget)
    end

    private def self.reserve_range_records!(
      start : Int64,
      finish : Int64,
      budget : CompressedStreamBudget,
      range_record_count : Int32,
    ) : Nil
      # Match read_ranges' single reservation before validating coordinates.
      raise ArgumentError.new("logical range record count must be positive") if range_record_count <= 0
      budget.reserve_records(range_record_count.to_i64)
      if start < 0 || finish < start
        raise ArgumentError.new("logical range must be nonnegative and ordered")
      end
      result_size = finish - start
      if result_size > Int32::MAX
        raise CorruptPartError.new("logical range result exceeds supported in-memory domain")
      end
      nil
    end

    private def self.read_live_single_range_payload(
      data : Bytes,
      index : CompressedFrameIndex,
      start : Int64,
      finish : Int64,
      budget : CompressedStreamBudget,
    ) : Bytes
      if finish > index.logical_size
        raise ArgumentError.new("logical range is outside the decompressed stream")
      end
      read_single_range_payload_from_index(data, index, start, finish, budget, nil)
    end

    private def self.read_live_single_whole_frame_payload(
      data : Bytes,
      frame : CompressedFrameDescriptor,
      budget : CompressedStreamBudget,
    ) : Bytes
      result_size = frame.decompressed_size
      budget.reserve_decoded_bytes(result_size)
      budget.reserve_result_bytes(result_size)

      output = Bytes.new(result_size.to_i)
      verify_frame_checksum!(data, frame)
      decode_indexed_frame(data, frame, nil, budget.limits, output)
      output
    end

    private def self.validate_range_file_request!(expected_data_size : Int64, budget : CompressedStreamBudget) : Nil
      budget.ensure_direction(false)
      validate_expected_size(expected_data_size, "data")
      if expected_data_size == 0
        raise CorruptPartError.new("empty compressed stream is unsupported without a mark grid")
      end
      if expected_data_size > budget.limits.max_file_bytes || expected_data_size > Int32::MAX
        raise CorruptPartError.new("data file exceeds supported in-memory limit")
      end
      nil
    end

    # Reads ordered logical intervals from an already admitted scan image.
    # The frame geometry was checked when the image was opened, so this path
    # reuses its index without another whole-file header sweep. Each touched
    # frame is still checksummed immediately before decode, and range,
    # decoded-work, and detached-result limits are charged for this operation.
    def self.read_ranges_indexed(
      data : Bytes,
      index : CompressedFrameIndex,
      ranges : Array({Int64, Int64}),
      budget : CompressedStreamBudget,
      authenticated_frames : Array(CompressedFrameFingerprint)? = nil,
      workspace : CompressedBlock::DecodeWorkspace? = nil,
    ) : Array(Bytes)
      ensure_indexed_scan_image!(data, index, budget)
      if ranges.size > Int32::MAX
        raise CorruptPartError.new("logical range count exceeds supported in-memory domain")
      end

      budget.reserve_records(ranges.size.to_i64)
      spans = Array(RangeSpan).new(ranges.size) if ranges.size != 1 || authenticated_frames
      total_result_size = 0_i64
      ranges.each_with_index do |range, output_index|
        start, finish = range
        if start < 0 || finish < start
          raise ArgumentError.new("logical range must be nonnegative and ordered")
        end
        size = finish - start
        if finish > index.logical_size || size > Int32::MAX || size > Int64::MAX - total_result_size
          raise CorruptPartError.new("logical range result exceeds its admitted stream or in-memory domain")
        end
        total_result_size += size
        spans << RangeSpan.new(start, finish, output_index.to_i32) if spans && finish > start
      end
      spans.try &.sort_by! { |span| {span.start, span.finish, span.output_index} }
      read_ranges_payload_from_index(data, index, ranges, spans, budget, authenticated_frames, workspace, total_result_size)
    end

    private def self.ensure_indexed_scan_image!(
      data : Bytes,
      index : CompressedFrameIndex,
      budget : CompressedStreamBudget,
    ) : Nil
      budget.ensure_direction(false)
      if data.empty? || data.size.to_i64 != index.data_size ||
         data.size.to_i64 > budget.limits.max_file_bytes || data.size > Int32::MAX
        raise CorruptPartError.new("compressed scan image differs from its admitted frame index")
      end
      nil
    end

    # :nodoc:
    # Detached one-range variant for the exact coalesced Compact lane reader.
    # Its validation and transport charge order matches a singleton
    # `read_ranges_indexed` call with no authenticated-frame list, while it
    # avoids the caller's range array and the one-element result array.
    def self.read_single_range_indexed(
      data : Bytes,
      index : CompressedFrameIndex,
      start : Int64,
      finish : Int64,
      budget : CompressedStreamBudget,
      workspace : CompressedBlock::DecodeWorkspace? = nil,
      fingerprint_output : Pointer(CompressedFrameFingerprint?)? = nil,
    ) : Bytes
      ensure_indexed_scan_image!(data, index, budget)

      # The singleton range record is charged before the vector path validates
      # its range coordinates. Keep that precedence for the scalar caller.
      budget.reserve_records(1_i64)
      if start < 0 || finish < start
        raise ArgumentError.new("logical range must be nonnegative and ordered")
      end
      size = finish - start
      if finish > index.logical_size || size > Int32::MAX
        raise CorruptPartError.new("logical range result exceeds its admitted stream or in-memory domain")
      end

      read_single_range_payload_from_index(data, index, start, finish, budget, workspace, fingerprint_output)
    end

    # Snapshot cache hit path for one complete supported frame. It repeats the
    # stock range/decoded/result reservations and current checksum validation,
    # then also requires the checksum fingerprint captured on the first full
    # decode. A false result means a validly resealed frame has drifted.
    def self.verify_single_range_cached(
      data : Bytes,
      index : CompressedFrameIndex,
      start : Int64,
      finish : Int64,
      budget : CompressedStreamBudget,
      expected : CompressedFrameFingerprint,
    ) : Bool
      ensure_indexed_scan_image!(data, index, budget)
      budget.reserve_records(1_i64)
      if start < 0 || finish < start
        raise ArgumentError.new("logical range must be nonnegative and ordered")
      end
      size = finish - start
      if finish > index.logical_size || size > Int32::MAX
        raise CorruptPartError.new("logical range result exceeds its admitted stream or in-memory domain")
      end

      bounds = start == finish ? {0_i32, 0_i32} : index.touched_frame_bounds(start, finish)
      reserve_indexed_decode_work!(data, index, bounds, size, budget)
      return false unless bounds[1] - bounds[0] == 1

      frame = index.frames[bounds[0]]
      return false unless cacheable_complete_frame?(frame, start, finish) && fingerprint_matches_frame?(expected, frame)

      verify_frame_checksum!(data, frame) == expected.checksum
    end

    # A lookup predicate with no budget effects. The cache is intentionally
    # limited to one complete LZ4/ZSTD frame per coalesced mark interval.
    def self.cacheable_single_frame_range?(
      index : CompressedFrameIndex,
      start : Int64,
      finish : Int64,
    ) : Bool
      return false if start < 0 || finish <= start || finish > index.logical_size
      bounds = index.touched_frame_bounds(start, finish)
      return false unless bounds[1] - bounds[0] == 1
      cacheable_complete_frame?(index.frames[bounds[0]], start, finish)
    end

    private def self.cacheable_complete_frame?(frame : CompressedFrameDescriptor, start : Int64, finish : Int64) : Bool
      frame.logical_start == start && frame.logical_end == finish && supports_frame_destination?(frame)
    end

    # :nodoc:
    def self.fingerprint_matches_frame?(
      fingerprint : CompressedFrameFingerprint,
      frame : CompressedFrameDescriptor,
    ) : Bool
      fingerprint.compressed_offset == frame.compressed_offset &&
        fingerprint.end_offset == frame.end_offset &&
        fingerprint.logical_start == frame.logical_start &&
        fingerprint.logical_end == frame.logical_end &&
        fingerprint.method == frame.method
    end

    private def self.read_ranges_from_bytes(
      data : Bytes,
      ranges : Array({Int64, Int64}),
      spans : Array(RangeSpan)?,
      budget : CompressedStreamBudget,
      authenticated_frames : Array(CompressedFrameFingerprint)?,
      expected_frame_index : CompressedFrameIndex?,
      workspace : CompressedBlock::DecodeWorkspace?,
      reuse_expected_frame_index : Bool,
      total_result_size : Int64,
    ) : Array(Bytes)
      index = frame_index_for_read(data, budget, expected_frame_index, reuse_expected_frame_index)
      ranges.each do |range|
        if range[1] > index.logical_size
          raise ArgumentError.new("logical range is outside the decompressed stream")
        end
      end

      read_ranges_payload_from_index(data, index, ranges, spans, budget, authenticated_frames, workspace, total_result_size)
    end

    private def self.frame_index_for_read(
      data : Bytes,
      budget : CompressedStreamBudget,
      expected_frame_index : CompressedFrameIndex?,
      reuse_expected_frame_index : Bool,
    ) : CompressedFrameIndex
      limits = budget.limits
      if reuse_expected_frame_index
        retained_index = expected_frame_index ||
                         raise(ArgumentError.new("frame-index reuse requires an admitted expected index"))
        # This checks every current frame header and charges the same
        # frame-record work as building a fresh index, while reusing its
        # already admitted descriptors.
        retained_index.validate_data_geometry!(data, limits, budget)
        retained_index
      else
        fresh_index = CompressedFrameIndex.new(data, limits, budget)
        expected_frame_index.try &.validate_data_geometry_readonly!(data, limits)
        fresh_index
      end
    end

    private def self.read_ranges_payload_from_index(
      data : Bytes,
      index : CompressedFrameIndex,
      ranges : Array({Int64, Int64}),
      spans : Array(RangeSpan)?,
      budget : CompressedStreamBudget,
      authenticated_frames : Array(CompressedFrameFingerprint)?,
      workspace : CompressedBlock::DecodeWorkspace?,
      total_result_size : Int64,
    ) : Array(Bytes)
      # A single interval has no overlap set to maintain during either pass.
      unless spans
        start, finish = ranges[0]
        return [read_single_range_payload_from_index(data, index, start, finish, budget, workspace)]
      end

      # All requested spans share one enclosing logical interval. Restricting
      # the traversal to that interval avoids a whole-index sweep for sparse
      # multi-lane mark reads while preserving range order and overlap rules.
      frame_bounds = if spans.empty?
                       {0_i32, 0_i32}
                     else
                       enclosing_finish = spans.max_of(&.finish)
                       index.touched_frame_bounds(spans.first.start, enclosing_finish)
                     end

      decoded_work = 0_i64
      touched_frame_count = 0_i64
      each_touched_frame(index.frames, spans, frame_bounds) do |frame, _active|
        touched_frame_count = checked_add(touched_frame_count, 1_i64, "touched frame count")
        decoded_work = checked_add(decoded_work, frame.decompressed_size, "decoded work")
        if frame.method == CompressedBlock::METHOD_MULTIPLE
          decoded_work = checked_add(decoded_work, multiple_nested_size(data, frame, budget.limits), "nested decoded work")
        end
      end
      if authenticated_frames
        budget.reserve_records(touched_frame_count)
      end
      budget.reserve_decoded_bytes(decoded_work)
      budget.reserve_result_bytes(total_result_size)

      output = Array(Bytes).new(ranges.size)
      ranges.each do |range|
        output << Bytes.new((range[1] - range[0]).to_i)
      end

      frame_workspace = workspace || CompressedBlock::DecodeWorkspace.new
      each_touched_frame(index.frames, spans, frame_bounds) do |frame, active|
        span = active.first
        if active.size == 1 && span.start <= frame.logical_start && span.finish >= frame.logical_end &&
           supports_frame_destination?(frame)
          offset = (frame.logical_start - span.start).to_i
          destination = output[span.output_index][offset, frame.decompressed_size.to_i]
          {% if flag?(:nested_columnar_profile) %}
            if prof = NestedColumnarProfile.current?
              prof.direct_decode_calls += 1
              prof.direct_decode_bytes += frame.decompressed_size
            end
          {% end %}
          decode_touched_frame(data, frame, frame_workspace, budget.limits, authenticated_frames, destination)
        else
          decoded = decode_touched_frame(data, frame, frame_workspace, budget.limits, authenticated_frames)
          active.each do |overlap|
            copy_range_intersection(decoded, frame, overlap, output[overlap.output_index])
          end
        end
      end
      output
    end

    private def self.read_single_range_payload_from_index(
      data : Bytes,
      index : CompressedFrameIndex,
      start : Int64,
      finish : Int64,
      budget : CompressedStreamBudget,
      workspace : CompressedBlock::DecodeWorkspace?,
      fingerprint_output : Pointer(CompressedFrameFingerprint?)? = nil,
    ) : Bytes
      result_size = finish - start
      bounds = start == finish ? {0_i32, 0_i32} : index.touched_frame_bounds(start, finish)
      reserve_indexed_decode_work!(data, index, bounds, result_size, budget)
      output = Bytes.new(result_size.to_i)
      decode_indexed_range_into(
        data,
        index,
        bounds,
        start,
        finish,
        output,
        workspace,
        budget,
        fingerprint_output,
      )
      output
    end

    # Reads one logical interval directly into its exact writable destination.
    # The caller owns a destination disjoint from the reusable decode workspace;
    # complete LZ4/ZSTD frames decode into destination slices, while partial
    # frames and MULTIPLE use the workspace and copy only the intersection.
    def self.read_range_into(
      data_path : String,
      expected_data_size : Int64,
      start : Int64,
      finish : Int64,
      destination : Bytes,
      workspace : CompressedBlock::DecodeWorkspace,
      budget : CompressedStreamBudget,
    ) : Nil
      budget.ensure_direction(false)
      validate_expected_size(expected_data_size, "data")
      if start < 0 || finish < start
        raise ArgumentError.new("logical range must be nonnegative and ordered")
      end
      result_size = finish - start
      if result_size > Int32::MAX
        raise CorruptPartError.new("logical range result exceeds supported in-memory domain")
      end
      unless destination.size.to_i64 == result_size
        raise ArgumentError.new("logical range destination must match the requested byte count")
      end
      raise BoundsError.new("logical range destination must be writable") if destination.read_only?
      if expected_data_size == 0
        raise CorruptPartError.new("empty compressed stream is unsupported without a mark grid")
      end
      if expected_data_size > budget.limits.max_file_bytes || expected_data_size > Int32::MAX
        raise CorruptPartError.new("data file exceeds supported in-memory limit")
      end

      # Matches read_ranges' one range-record charge. Callers that own the
      # endpoint/output descriptor charge it separately before entering here.
      budget.reserve_records(1_i64)
      preflight_regular_file(data_path, expected_data_size, "data file")
      budget.reserve_file_bytes(expected_data_size)
      MMapDataSource.with_file(data_path, expected_data_size, budget.limits.max_file_bytes) do |data|
        index = CompressedFrameIndex.new(data, budget.limits, budget)
        if finish > index.logical_size
          raise ArgumentError.new("logical range is outside the decompressed stream")
        end
        bounds = index.touched_frame_bounds(start, finish)
        reserve_indexed_decode_work!(data, index, bounds, result_size, budget)
        decode_indexed_range_into(data, index, bounds, start, finish, destination, workspace, budget)
      end
      nil
    end

    # Rechecks a retained set of authenticated frame identities against the
    # current path. This maps the bounded source and hashes only the frames
    # captured by the original plan; it does not decompress or allocate output
    # buffers, and does not charge the transport budget a second time for the
    # already admitted data file.
    def self.validate_frame_fingerprints!(
      data_path : String,
      expected_data_size : Int64,
      fingerprints : Array(CompressedFrameFingerprint),
      limits : CompressedStreamLimits,
      expected_frame_index : CompressedFrameIndex? = nil,
    ) : Nil
      validate_expected_size(expected_data_size, "data")
      if fingerprints.empty?
        raise CorruptPartError.new("Compact source plan has no authenticated data frames")
      end
      preflight_regular_file(data_path, expected_data_size, "data file")
      MMapDataSource.with_file(data_path, expected_data_size, limits.max_file_bytes) do |data|
        expected_frame_index.try &.validate_data_geometry_readonly!(data, limits)
        fingerprints.each do |fingerprint|
          offset = fingerprint.compressed_offset
          if offset < 0 || offset > data.size.to_i64 - CompressedBlock::FRAME_HEADER_SIZE
            raise CorruptPartError.new("Compact source frame identity is outside the current data file")
          end
          header_offset = offset.to_i + CompressedBlock::CHECKSUM_SIZE
          method = data[header_offset]
          compressed_size = read_u32(data, header_offset + 1).to_i64
          decompressed_size = read_u32(data, header_offset + 5).to_i64
          frame_end = offset + CompressedBlock::CHECKSUM_SIZE + compressed_size
          expected_decompressed_size = fingerprint.logical_end - fingerprint.logical_start
          unless method == fingerprint.method &&
                 frame_end == fingerprint.end_offset &&
                 decompressed_size == expected_decompressed_size &&
                 compressed_size >= CompressedBlock::HEADER_SIZE &&
                 frame_end <= data.size.to_i64
            raise CorruptPartError.new("Compact source frame geometry changed after plan preparation")
          end
          actual = CityHashV1.hash128(data[header_offset, compressed_size.to_i])
          expected = {read_u64(data, offset.to_i), read_u64(data, offset.to_i + 8)}
          unless actual == expected
            raise CorruptPartError.new("Compact source frame checksum mismatch")
          end
          unless actual == fingerprint.checksum
            raise CorruptPartError.new("Compact source frame checksum changed after plan preparation")
          end
        end
      end
      nil
    end

    # Reads one interval from a scan-owned mapping and its already validated
    # frame index. The caller owns the mapping lifetime; this method still
    # charges the per-range descriptor, exact touched-frame decode work, and
    # result bytes before checksum validation or destination writes.
    def self.read_range_into_indexed(
      data : Bytes,
      index : CompressedFrameIndex,
      start : Int64,
      finish : Int64,
      destination : Bytes,
      workspace : CompressedBlock::DecodeWorkspace,
      budget : CompressedStreamBudget,
    ) : Nil
      bounds = preflight_indexed_range!(data, index, start, finish, destination, budget)[0]
      decode_indexed_range_into(data, index, bounds, start, finish, destination, workspace, budget)
      nil
    end

    # Detached exact result variant for the existing UInt64 materialization
    # fallback. It uses the same scan image and reserves result bytes before
    # allocating the output owner.
    def self.read_range_indexed(
      data : Bytes,
      index : CompressedFrameIndex,
      start : Int64,
      finish : Int64,
      budget : CompressedStreamBudget,
    ) : Bytes
      bounds, result_size = preflight_indexed_range!(data, index, start, finish, nil, budget)
      output = Bytes.new(result_size.to_i)
      decode_indexed_range_into(
        data,
        index,
        bounds,
        start,
        finish,
        output,
        CompressedBlock::DecodeWorkspace.new,
        budget,
      )
      output
    end

    private def self.preflight_indexed_range!(
      data : Bytes,
      index : CompressedFrameIndex,
      start : Int64,
      finish : Int64,
      destination : Bytes?,
      budget : CompressedStreamBudget,
    ) : {Tuple(Int32, Int32), Int64}
      budget.ensure_direction(false)
      if start < 0 || finish < start
        raise ArgumentError.new("logical range must be nonnegative and ordered")
      end
      result_size = finish - start
      if result_size > Int32::MAX
        raise CorruptPartError.new("logical range result exceeds supported in-memory domain")
      end
      if data.empty? || data.size.to_i64 > budget.limits.max_file_bytes || data.size > Int32::MAX
        raise CorruptPartError.new("data file exceeds supported in-memory limit")
      end
      unless data.size.to_i64 == index.data_size
        raise CorruptPartError.new("compressed data image differs from its frame index")
      end
      if finish > index.logical_size
        raise ArgumentError.new("logical range is outside the decompressed stream")
      end
      if bytes = destination
        unless bytes.size.to_i64 == result_size
          raise ArgumentError.new("logical range destination must match the requested byte count")
        end
        raise BoundsError.new("logical range destination must be writable") if bytes.read_only?
      end

      # Matches read_range_into's one transport range-record charge. Compact's
      # physical context separately charges its caller-owned range descriptor.
      budget.reserve_records(1_i64)
      bounds = index.touched_frame_bounds(start, finish)
      reserve_indexed_decode_work!(data, index, bounds, result_size, budget)
      {bounds, result_size}
    end

    private def self.reserve_indexed_decode_work!(
      data : Bytes,
      index : CompressedFrameIndex,
      bounds : Tuple(Int32, Int32),
      result_size : Int64,
      budget : CompressedStreamBudget,
    ) : Nil
      decoded_work = 0_i64
      frame_index = bounds[0]
      while frame_index < bounds[1]
        frame = index.frames[frame_index]
        decoded_work = checked_add(decoded_work, frame.decompressed_size, "decoded work")
        if frame.method == CompressedBlock::METHOD_MULTIPLE
          decoded_work = checked_add(decoded_work, multiple_nested_size(data, frame, budget.limits), "nested decoded work")
        end
        frame_index += 1
      end
      budget.reserve_decoded_bytes(decoded_work)
      budget.reserve_result_bytes(result_size)
      nil
    end

    private def self.decode_indexed_range_into(
      data : Bytes,
      index : CompressedFrameIndex,
      bounds : Tuple(Int32, Int32),
      start : Int64,
      finish : Int64,
      destination : Bytes,
      workspace : CompressedBlock::DecodeWorkspace?,
      budget : CompressedStreamBudget,
      fingerprint_output : Pointer(CompressedFrameFingerprint?)? = nil,
    ) : Nil
      # Both variants are charged in the shared preflight above; the detached
      # variant allocates its result only after that reservation returns.
      frame_workspace = workspace
      frame_index = bounds[0]
      while frame_index < bounds[1]
        frame = index.frames[frame_index]
        # A failed call's caller-owned destination must be discarded. Each
        # individual frame is authenticated before its output slice is used.
        checksum = verify_frame_checksum!(data, frame)
        if fingerprint = fingerprint_output
          fingerprint.value = CompressedFrameFingerprint.from_authenticated_frame(frame, checksum)
        end
        whole_frame = frame.logical_start >= start && frame.logical_end <= finish
        if whole_frame && supports_frame_destination?(frame)
          destination_offset = (frame.logical_start - start).to_i
          frame_size = frame.decompressed_size.to_i
          {% if flag?(:nested_columnar_profile) %}
            if prof = NestedColumnarProfile.current?
              prof.direct_decode_calls += 1
              prof.direct_decode_bytes += frame.decompressed_size
            end
          {% end %}
          decode_indexed_frame(data, frame, workspace, budget.limits, destination[destination_offset, frame_size])
        else
          # Complete supported frames decode directly into the detached result
          # and never need scratch. Create one workspace lazily for partial or
          # MULTIPLE frames, after this frame's checksum has passed.
          frame_workspace ||= CompressedBlock::DecodeWorkspace.new
          decoded = decode_indexed_frame(data, frame, frame_workspace.not_nil!, budget.limits)
          copy_interval(decoded, frame, start, finish, destination, -start)
        end
        frame_index += 1
      end
      nil
    end

    # Shared adaptive-mark envelope check for physical formats whose record
    # width is not the legacy two-lane MARK_RECORD_SIZE. The caller charges
    # its known record count before allocating parsed mark descriptors.
    def self.validate_plain_marks!(
      bytes : Bytes,
      record_size : Int,
      budget : CompressedStreamBudget,
      prepaid_records : Int64 = 0_i64,
    ) : Nil
      raise ArgumentError.new("mark record size must be positive") if record_size <= 0
      if compressed_mark_stream?(bytes, budget, prepaid_records, record_size)
        raise UnsupportedFormatError.new("compressed mark streams are unsupported")
      end
      unless bytes.size % record_size == 0
        raise CorruptPartError.new("adaptive mark file size is not a whole record count")
      end
      nil
    end

    private def self.each_touched_frame(
      frames : Array(CompressedFrameDescriptor),
      spans : Array(RangeSpan),
      frame_bounds : {Int32, Int32},
      & : CompressedFrameDescriptor, Array(RangeSpan) ->
    ) : Nil
      span_cursor = 0
      active = Array(RangeSpan).new
      first_frame, frame_limit = frame_bounds
      frame_index = first_frame
      while frame_index < frame_limit
        frame = frames[frame_index]
        write_index = 0
        active.each do |span|
          if span.finish > frame.logical_start
            active[write_index] = span
            write_index += 1
          end
        end
        active.pop(active.size - write_index) if write_index < active.size
        while span_cursor < spans.size && spans[span_cursor].start < frame.logical_end
          span = spans[span_cursor]
          active << span if span.finish > frame.logical_start
          span_cursor += 1
        end
        yield frame, active unless active.empty?
        frame_index += 1
      end
    end

    private def self.copy_range_intersection(
      decoded : Bytes,
      frame : CompressedFrameDescriptor,
      span : RangeSpan,
      destination : Bytes,
    ) : Nil
      start = {frame.logical_start, span.start}.max
      finish = {frame.logical_end, span.finish}.min
      return if finish <= start
      source_offset = (start - frame.logical_start).to_i
      destination_offset = (start - span.start).to_i
      size = (finish - start).to_i
      {% if flag?(:nested_columnar_profile) %}
        prof_started = Time.instant
      {% end %}
      decoded[source_offset, size].copy_to(destination[destination_offset, size])
      {% if flag?(:nested_columnar_profile) %}
        if prof = NestedColumnarProfile.current?
          prof.slice_copy_ns += NestedColumnarProfile.elapsed(prof_started)
          prof.slice_copy_calls += 1
          prof.slice_copy_bytes += size.to_i64
        end
      {% end %}
    end

    private def self.read_marks(
      path : String,
      expected_size : Int64,
      limits : CompressedStreamLimits,
      budget : CompressedStreamBudget,
      record_count : Int64,
    ) : Array(Mark)
      raise CorruptPartError.new("mark file is empty") if expected_size == 0
      ensure_not_symlink(path, "mark file")

      records = nil.as(Array(Mark)?)
      MMapDataSource.with_file(path, expected_size, limits.max_mark_bytes) do |bytes|
        validate_plain_marks!(bytes, MARK_RECORD_SIZE, budget, record_count)
        actual_count = bytes.size // MARK_RECORD_SIZE
        unless actual_count.to_i64 == record_count
          raise CorruptPartError.new("mark record count changed")
        end
        records = parse_mark_records(bytes, actual_count)
      end
      records.not_nil!
    end

    private def self.parse_canonical_marks(bytes : Bytes, budget : CompressedStreamBudget) : Array(Mark)
      raise CorruptPartError.new("canonical mark file is empty or truncated") if bytes.empty? || bytes.size % MARK_RECORD_SIZE != 0
      record_count = bytes.size // MARK_RECORD_SIZE
      budget.reserve_records(record_count.to_i64)
      parse_mark_records(bytes, record_count)
    end

    private def self.parse_mark_records(bytes : Bytes, record_count : Int32) : Array(Mark)
      Array(Mark).new(record_count) do |index|
        offset = index * MARK_RECORD_SIZE
        Mark.new(read_u64(bytes, offset), read_u64(bytes, offset + 8), read_u64(bytes, offset + 16))
      end
    end

    private def self.read_mark_window(
      data_path : String,
      expected_data_size : Int64,
      marks : Array(Mark),
      first_mark : Int,
      mark_count : Int?,
      prefix_size : Int,
      budget : CompressedStreamBudget,
    ) : CompressedMarkWindow
      limits = budget.limits
      lane_count = marks.size - 1
      raise ArgumentError.new("first mark is outside the grid") if first_mark > lane_count
      selected_count = mark_count || (lane_count - first_mark)
      if selected_count > lane_count - first_mark
        raise ArgumentError.new("mark selection is outside the grid")
      end
      if selected_count > Int32::MAX
        raise ArgumentError.new("mark selection exceeds supported in-memory domain")
      end

      if expected_data_size == 0
        validate_empty_grid!(marks, lane_count, prefix_size)
        verify_empty_regular_file(data_path)
        return empty_window(marks, first_mark, selected_count, prefix_size)
      end

      raise CorruptPartError.new("zero-domain mark grid requires empty data") if lane_count == 0
      ensure_not_symlink(data_path, "data file")

      window = nil.as(CompressedMarkWindow?)
      MMapDataSource.with_file(data_path, expected_data_size, limits.max_file_bytes) do |data|
        index = CompressedFrameIndex.new(data, limits, budget)
        positions = validate_grid!(marks, index, prefix_size)
        window = selected_window(data, marks, positions, index, first_mark, selected_count, prefix_size, budget)
      end
      window.not_nil!
    end

    private def self.inspect_mark_grid(
      data_path : String,
      expected_data_size : Int64,
      marks : Array(Mark),
      prefix_size : Int?,
      budget : CompressedStreamBudget,
    ) : CompressedMarkGrid
      lane_count = marks.size - 1
      if expected_data_size == 0
        validate_empty_grid!(marks, lane_count, 0)
        if prefix_size && prefix_size != 0
          raise CorruptPartError.new("empty data requires a zero prefix")
        end
        verify_empty_regular_file(data_path)
        positions = Array(Int64).new(marks.size, 0_i64)
        rows = Array(UInt64).new(lane_count)
        lane_count.times { |mark| rows << marks[mark].rows }
        return CompressedMarkGrid.new(positions, rows, 0, 0_i64)
      end

      raise CorruptPartError.new("zero-domain mark grid requires empty data") if lane_count == 0
      ensure_not_symlink(data_path, "data file")

      grid = nil.as(CompressedMarkGrid?)
      MMapDataSource.with_file(data_path, expected_data_size, budget.limits.max_file_bytes) do |data|
        index = CompressedFrameIndex.new(data, budget.limits, budget)
        grid = inspected_grid(marks, index, prefix_size)
      end
      grid.not_nil!
    end

    private def self.validate_grid!(
      marks : Array(Mark),
      index : CompressedFrameIndex,
      prefix_size : Int,
    ) : Array(Int64)
      lane_count = marks.size - 1
      raise CorruptPartError.new("zero-domain mark grid requires empty data") if lane_count == 0
      first = marks[0]
      unless first.compressed_offset == 0_u64 && first.decompressed_offset == prefix_size.to_u64
        raise CorruptPartError.new("first mark does not name the serialization prefix")
      end

      validated_grid_positions(marks, index)
    end

    private def self.validated_grid_positions(
      marks : Array(Mark),
      index : CompressedFrameIndex,
    ) : Array(Int64)
      lane_count = marks.size - 1
      raise CorruptPartError.new("zero-domain mark grid requires empty data") if lane_count == 0

      positions = Array(Int64).new(marks.size)
      previous = -1_i64
      marks.each_with_index do |mark, mark_index|
        terminal = mark_index == lane_count
        if terminal
          raise CorruptPartError.new("terminal mark rows must be zero") unless mark.rows == 0_u64
        elsif mark.rows == 0_u64 || mark.rows > Int32::MAX.to_u64
          raise CorruptPartError.new("real mark rows are outside the adaptive domain")
        end
        position = index.logical_position(mark.compressed_offset, mark.decompressed_offset, terminal)
        if position < previous
          raise CorruptPartError.new("adaptive mark positions are not monotone")
        end
        positions << position
        previous = position
      end
      unless positions.last == index.logical_size
        raise CorruptPartError.new("terminal mark does not name logical EOF")
      end
      positions
    end

    private def self.inspected_grid(
      marks : Array(Mark),
      index : CompressedFrameIndex,
      expected_prefix_size : Int?,
    ) : CompressedMarkGrid
      lane_count = marks.size - 1
      raise CorruptPartError.new("zero-domain mark grid requires empty data") if lane_count == 0

      positions = validated_grid_positions(marks, index)
      observed_prefix = positions.first? || raise CorruptPartError.new("adaptive mark grid has no first position")
      if expected_prefix_size && observed_prefix != expected_prefix_size.to_i64
        raise CorruptPartError.new("first mark does not name the expected serialization prefix")
      end
      if observed_prefix > Int32::MAX
        raise CorruptPartError.new("serialization prefix exceeds supported in-memory domain")
      end

      rows = Array(UInt64).new(lane_count)
      lane_count.times { |mark| rows << marks[mark].rows }
      CompressedMarkGrid.new(positions, rows, observed_prefix.to_i, index.logical_size)
    end

    private def self.validate_empty_grid!(marks : Array(Mark), lane_count : Int, prefix_size : Int) : Nil
      raise CorruptPartError.new("empty data requires a zero prefix") unless prefix_size == 0
      if lane_count == 0 && marks.size != 1
        raise CorruptPartError.new("zero-domain mark grid is invalid")
      end
      marks.each_with_index do |mark, index|
        terminal = index == lane_count
        if mark.compressed_offset != 0_u64 || mark.decompressed_offset != 0_u64
          raise CorruptPartError.new("empty data mark coordinates must be zero")
        end
        if terminal
          raise CorruptPartError.new("terminal mark rows must be zero") unless mark.rows == 0_u64
        elsif mark.rows == 0_u64 || mark.rows > Int32::MAX.to_u64
          raise CorruptPartError.new("real mark rows are outside the adaptive domain")
        end
      end
    end

    private def self.selected_window(
      data : Bytes,
      marks : Array(Mark),
      positions : Array(Int64),
      index : CompressedFrameIndex,
      first_mark : Int,
      selected_count : Int,
      prefix_size : Int,
      budget : CompressedStreamBudget,
    ) : CompressedMarkWindow
      first = first_mark.to_i
      count = selected_count.to_i
      body_start = positions[first]
      body_end = positions[first + count]
      body_size = body_end - body_start
      raise CorruptPartError.new("selected body range is invalid") if body_size < 0
      result_size = checked_add(prefix_size.to_i64, body_size, "selected result")
      if result_size > Int32::MAX
        raise CorruptPartError.new("selected result exceeds supported in-memory domain")
      end

      decoded_work = 0_i64
      index.frames.each do |frame|
        next unless frame_touched?(frame, prefix_size.to_i64, body_start, body_end)
        decoded_work = checked_add(decoded_work, frame.decompressed_size, "decoded work")
        if frame.method == CompressedBlock::METHOD_MULTIPLE
          nested_size = multiple_nested_size(data, frame, budget.limits)
          decoded_work = checked_add(decoded_work, nested_size, "nested decoded work")
        end
      end
      # Both aggregate logical reservations precede checksum inspection,
      # workspace growth, or result allocation.
      budget.reserve_decoded_bytes(decoded_work)
      budget.reserve_result_bytes(result_size)

      result = Bytes.new(result_size.to_i)
      workspace = CompressedBlock::DecodeWorkspace.new
      index.frames.each do |frame|
        next unless frame_touched?(frame, prefix_size.to_i64, body_start, body_end)
        decoded = decode_touched_frame(data, frame, workspace, budget.limits)
        copy_interval(decoded, frame, 0_i64, prefix_size.to_i64, result, 0_i64)
        copy_interval(decoded, frame, body_start, body_end, result, prefix_size.to_i64 - body_start)
      end

      local_offsets = Array(UInt64).new(count + 1)
      (0..count).each do |local_mark|
        local_offsets << (prefix_size.to_i64 + positions[first + local_mark] - body_start).to_u64
      end
      local_rows = Array(UInt64).new(count)
      count.times do |local_mark|
        local_rows << marks[first + local_mark].rows
      end
      CompressedMarkWindow.new(result, local_offsets, local_rows, first_mark, prefix_size)
    end

    private def self.frame_touched?(frame : CompressedFrameDescriptor, prefix_end : Int64, body_start : Int64, body_end : Int64) : Bool
      prefix_touched = prefix_end > 0 && frame.logical_start < prefix_end && frame.logical_end > 0
      body_touched = body_end > body_start && frame.logical_start < body_end && frame.logical_end > body_start
      prefix_touched || body_touched
    end

    # :nodoc:
    def self.copy_interval(
      decoded : Bytes,
      frame : CompressedFrameDescriptor,
      interval_start : Int64,
      interval_end : Int64,
      destination : Bytes,
      destination_bias : Int64,
    ) : Nil
      return if interval_end <= interval_start
      start = {frame.logical_start, interval_start}.max
      finish = {frame.logical_end, interval_end}.min
      return if finish <= start
      source_offset = (start - frame.logical_start).to_i
      target_offset = (start + destination_bias).to_i
      size = (finish - start).to_i
      {% if flag?(:nested_columnar_profile) %}
        prof_started = Time.instant
      {% end %}
      decoded[source_offset, size].copy_to(destination[target_offset, size])
      {% if flag?(:nested_columnar_profile) %}
        if prof = NestedColumnarProfile.current?
          prof.slice_copy_ns += NestedColumnarProfile.elapsed(prof_started)
          prof.slice_copy_calls += 1
          prof.slice_copy_bytes += size.to_i64
        end
      {% end %}
    end

    private def self.decode_touched_frame(
      data : Bytes,
      frame : CompressedFrameDescriptor,
      workspace : CompressedBlock::DecodeWorkspace,
      limits : CompressedStreamLimits,
      authenticated_frames : Array(CompressedFrameFingerprint)? = nil,
      destination : Bytes? = nil,
    ) : Bytes
      checksum = verify_frame_checksum!(data, frame)
      authenticated_frames.try &.push(CompressedFrameFingerprint.from_authenticated_frame(frame, checksum))
      decode_indexed_frame(data, frame, workspace, limits, destination)
    end

    # :nodoc:
    def self.supports_frame_destination?(frame : CompressedFrameDescriptor) : Bool
      frame.method == CompressedBlock::METHOD_LZ4 || frame.method == CompressedBlock::METHOD_ZSTD
    end

    # :nodoc:
    def self.decode_indexed_frame(
      data : Bytes,
      frame : CompressedFrameDescriptor,
      workspace : CompressedBlock::DecodeWorkspace?,
      limits : CompressedStreamLimits,
      destination : Bytes? = nil,
      disjoint_padded : Bool = false,
    ) : Bytes
      decoded = if destination && disjoint_padded
                  CompressedBlock.decode_frame_into_disjoint_padded_destination(
                    data,
                    frame.compressed_offset,
                    destination,
                    limits.max_frame_compressed_bytes,
                    limits.max_frame_decompressed_bytes,
                  )
                elsif destination
                  CompressedBlock.decode_frame_into_destination(
                    data,
                    frame.compressed_offset,
                    destination,
                    limits.max_frame_compressed_bytes,
                    limits.max_frame_decompressed_bytes,
                  )
                else
                  CompressedBlock.decode_frame_into(
                    data,
                    frame.compressed_offset,
                    workspace.not_nil!,
                    limits.max_frame_compressed_bytes,
                    limits.max_frame_decompressed_bytes,
                  )
                end
      unless decoded.end_offset == frame.end_offset && decoded.output.size.to_i64 == frame.decompressed_size
        raise CorruptPartError.new("decoded compressed frame disagrees with its indexed header")
      end
      decoded.output
    end

    # :nodoc:
    def self.verify_frame_checksum!(data : Bytes, frame : CompressedFrameDescriptor) : {UInt64, UInt64}
      offset = frame.compressed_offset.to_i
      {% if flag?(:nested_columnar_profile) %}
        prof_started = Time.instant
      {% end %}
      actual = CityHashV1.hash128(data[offset + CompressedBlock::CHECKSUM_SIZE, frame.compressed_size.to_i])
      {% if flag?(:nested_columnar_profile) %}
        if prof = NestedColumnarProfile.current?
          prof.checksum_ns += NestedColumnarProfile.elapsed(prof_started)
          prof.checksum_calls += 1
          prof.checksum_bytes += frame.compressed_size
        end
      {% end %}
      expected_low = read_u64(data, offset)
      expected_high = read_u64(data, offset + 8)
      unless actual[0] == expected_low && actual[1] == expected_high
        raise CorruptPartError.new("compressed frame checksum mismatch")
      end
      actual
    end

    # Returns the visible nested codec output size after validating every header
    # that controls the Multiple decoder's pre-checksum workspace allocation.
    # :nodoc:
    def self.multiple_nested_size(
      data : Bytes,
      frame : CompressedFrameDescriptor,
      limits : CompressedStreamLimits,
    ) : Int64
      payload_offset = frame.compressed_offset.to_i + CompressedBlock::FRAME_HEADER_SIZE
      payload_size = (frame.compressed_size - CompressedBlock::HEADER_SIZE).to_i
      if payload_size < 4
        raise CorruptPartError.new("Multiple payload header is truncated")
      end
      payload = data[payload_offset, payload_size]
      if CompressedBlock.t64_chain?(payload)
        return CompressedBlock.t64_nested_size(payload, frame.decompressed_size, limits.max_frame_decompressed_bytes)
      end
      method_count = data[payload_offset].to_i
      if method_count > CompressedBlock::MAX_MULTIPLE_METHODS || payload_size < 1 + method_count
        raise CorruptPartError.new("Multiple method list is invalid")
      end
      unless method_count == 2 && data[payload_offset + 1] == CompressedBlock::METHOD_DELTA &&
             data[payload_offset + 2] == CompressedBlock::METHOD_ZSTD
        raise UnsupportedFormatError.new("unsupported ClickHouse Multiple codec list")
      end

      nested_offset = payload_offset + 3
      nested_size = payload_size - 3
      if nested_size < CompressedBlock::HEADER_SIZE
        raise CorruptPartError.new("nested ZSTD header is truncated")
      end
      unless data[nested_offset] == CompressedBlock::METHOD_ZSTD
        raise UnsupportedFormatError.new("unexpected nested ClickHouse compression method")
      end
      nested_compressed = read_u32(data, nested_offset + 1).to_i64
      nested_decompressed = read_u32(data, nested_offset + 5).to_i64
      unless nested_compressed >= CompressedBlock::HEADER_SIZE && nested_compressed == nested_size
        raise CorruptPartError.new("nested compressed block size is invalid")
      end
      if nested_decompressed <= 0 || nested_decompressed > limits.max_frame_decompressed_bytes
        raise CorruptPartError.new("nested decompressed size exceeds frame limit")
      end
      expected_nested = frame.decompressed_size + 11_i64
      unless nested_decompressed == expected_nested
        raise CorruptPartError.new("nested decompressed size does not match Delta work")
      end
      nested_decompressed
    end

    private def self.compressed_mark_stream?(
      bytes : Bytes,
      budget : CompressedStreamBudget,
      prepaid_records : Int64,
      record_size : Int = MARK_RECORD_SIZE,
    ) : Bool
      # A whole-record-sized payload is authoritative adaptive-mark input.
      # Header-shaped values inside its coordinates/row counts must not
      # relabel a valid plain grid as a compressed stream.
      return false if bytes.empty? || bytes.size % record_size == 0
      offset = 0
      frame_count = 0
      while offset < bytes.size
        return false if bytes.size - offset < CompressedBlock::FRAME_HEADER_SIZE
        method = bytes[offset + CompressedBlock::CHECKSUM_SIZE]
        unless method == CompressedBlock::METHOD_LZ4 || method == CompressedBlock::METHOD_ZSTD ||
               method == CompressedBlock::METHOD_MULTIPLE || method == CompressedBlock::METHOD_T64
          return false
        end
        # A divisible-size candidate already has one preflighted token per
        # would-be mark record; non-grid compressed input charges each
        # recognized frame header here before inspecting its sizes.
        budget.reserve_records(1_i64) if frame_count >= prepaid_records
        compressed_size = read_u32(bytes, offset + CompressedBlock::CHECKSUM_SIZE + 1).to_i64
        decompressed_size = read_u32(bytes, offset + CompressedBlock::CHECKSUM_SIZE + 5).to_i64
        return false if compressed_size < CompressedBlock::HEADER_SIZE || decompressed_size <= 0
        frame_size = CompressedBlock::CHECKSUM_SIZE.to_i64 + compressed_size
        return false if frame_size > bytes.size.to_i64 - offset
        offset += frame_size.to_i
        frame_count += 1
      end
      frame_count > 0 && offset == bytes.size
    end

    private def self.empty_window(
      marks : Array(Mark),
      first_mark : Int,
      selected_count : Int,
      prefix_size : Int,
    ) : CompressedMarkWindow
      offsets = Array(UInt64).new(selected_count + 1, 0_u64)
      rows = Array(UInt64).new(selected_count)
      first = first_mark.to_i
      selected_count.to_i.times { |index| rows << marks[first + index].rows }
      CompressedMarkWindow.new(Bytes.new(0), offsets, rows, first_mark, prefix_size)
    end

    private def self.verify_empty_regular_file(path : String) : Nil
      ensure_not_symlink(path, "data file")
      File.open(path, "rb") do |file|
        info = file.info
        raise CorruptPartError.new("data file is not a regular file") unless info.file?
        raise CorruptPartError.new("data file size changed") unless info.size == 0
      end
    rescue ex : IO::Error
      raise CorruptPartError.new(ex.message || "cannot inspect empty data file")
    end

    private def self.ensure_not_symlink(path : String, label : String) : Nil
      raise CorruptPartError.new("#{label} must not be a symbolic link") if File.symlink?(path)
    end

    private def self.validate_expected_size(size : Int64, label : String) : Nil
      raise ArgumentError.new("expected #{label} size must be nonnegative") if size < 0
    end

    private def self.preflight_regular_file(
      path : String,
      expected_size : Int64,
      label : String,
      no_follow_open : Bool = false,
    ) : Nil
      info = File.info?(path, follow_symlinks: false) || raise(CorruptPartError.new("#{label} is missing or inaccessible"))
      if no_follow_open
        raise CorruptPartError.new("#{label} must not be a symbolic link") if info.type.symlink?
      else
        raise CorruptPartError.new("#{label} must not be a symbolic link") if File.symlink?(path)
      end
      raise CorruptPartError.new("#{label} is not a regular file") unless info.type.file?
      raise CorruptPartError.new("#{label} size does not match its physical input") unless info.size == expected_size
      nil
    rescue ex : IO::Error
      raise CorruptPartError.new(ex.message || "cannot inspect #{label}")
    end

    # :nodoc:
    def self.checked_add(left : Int64, right : Int64, label : String) : Int64
      if left < 0 || right < 0 || right > Int64::MAX - left
        raise CorruptPartError.new("#{label} size overflows")
      end
      left + right
    end

    private def self.read_u32(bytes : Bytes, offset : Int) : UInt32
      if offset < 0 || offset > bytes.size - 4
        raise CorruptPartError.new("truncated compressed frame header")
      end
      bytes[offset].to_u32 |
        (bytes[offset + 1].to_u32 << 8) |
        (bytes[offset + 2].to_u32 << 16) |
        (bytes[offset + 3].to_u32 << 24)
    end

    private def self.read_u64(bytes : Bytes, offset : Int) : UInt64
      if offset < 0 || offset > bytes.size - sizeof(UInt64)
        raise CorruptPartError.new("truncated UInt64 value")
      end
      word = Bytes.new(bytes.to_unsafe + offset, sizeof(UInt64), read_only: true)
      IO::ByteFormat::LittleEndian.decode(UInt64, word)
    end
  end
end
