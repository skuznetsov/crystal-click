module CrystalClick
  # Schema-neutral reader for a complete Compact physical mark grid.
  # It retains detached metadata, coordinates and frame headers plus a
  # borrowed, consumptive budget; payload reads still authenticate selected
  # frames through the paired physical reader.
  class CompactPartPhysicalContext
    getter mode : CompactMarkFormat
    getter row_count : UInt64
    getter granule_count : Int32

    @columns_substreams : CompactColumnsSubstreams
    @mark_index : CompactMarkIndex
    @data_input : PartPhysicalInput
    @budget : CompressedStreamBudget
    @compressed_primary_index_signal : Bool

    private def initialize(
      @mode : CompactMarkFormat,
      @row_count : UInt64,
      @columns_substreams : CompactColumnsSubstreams,
      @mark_index : CompactMarkIndex,
      @data_input : PartPhysicalInput,
      @data_file_hash : {UInt64, UInt64},
      @budget : CompressedStreamBudget,
      @compressed_primary_index_signal : Bool,
    )
      @granule_count = @mark_index.mark_count
    end

    def self.open(
      part_path : String,
      budget : CompressedStreamBudget = CompressedStreamBudget.read_default,
    ) : CompactPartPhysicalContext
      budget.ensure_direction(false)

      # Read and charge checksums.txt before constructing a source so a FIFO,
      # symlink or oversized file cannot enter the legacy unbounded read path.
      metadata = PartMetadataFileReader.new(part_path, budget)
      checksum_text = metadata.read("checksums.txt", PartChecksums::MAX_CHECKSUM_FILE_BYTES)
      checksums = PartChecksums.parse(checksum_text.to_slice)
      source = PartStreamSource.new(part_path, checksums)
      metadata = PartMetadataFileReader.new(part_path, budget, source)
      mark_file = CompactMarkFileAdapter.new(part_path, checksums, source)
      mode = mark_file.mode
      compressed_index_path = File.join(part_path, "primary.cidx")
      compressed_index_signal = File.exists?(compressed_index_path) ||
                                File.symlink?(compressed_index_path) ||
                                !checksums.entry("primary.cidx").nil?

      columns = WidePart.parse_columns_metadata(metadata.read("columns.txt"))
      row_count = WidePart.parse_count_metadata(metadata.read("count.txt", 32_i64), WidePart::MAX_ROWS)
      roster = if mode.mrk4?
                 substreams = WidePart.parse_columns_substreams_metadata(
                   metadata.read("columns_substreams.txt"),
                   columns
                 )
                 CompactColumnsSubstreams.new(mode, columns, substreams)
               else
                 # A substreams sidecar cannot refine the physical identity of
                 # an mrk3 whole-column mark slot.
                 CompactColumnsSubstreams.new(mode, columns)
               end

      input = source.physical_input("data.bin", mark_file.marks_name)
      data_entry = source.checksum_entry("data.bin") ||
                   raise(CorruptPartError.new("Compact data checksum entry disappeared during admission"))
      canonical_marks = mark_file.read_canonical_marks(input, budget)
      index = CompactMarkIndex.read(input, roster, row_count, budget, canonical_marks)
      new(mode, row_count, roster, index, input, data_entry.file_hash, budget, compressed_index_signal)
    end

    def columns : Array({String, String})
      @columns_substreams.columns
    end

    # :nodoc:
    # Rebind selected path metadata to the declaration retained by this
    # independently opened physical context.
    def physical_column_type_matches?(column_name : String, type_name : String) : Bool
      @columns_substreams.column_type_matches?(column_name, type_name)
    end

    # The selected checksum identity is detached from the retained input.
    def marks_name : String
      String.new(@data_input.marks_name.to_slice)
    end

    # :nodoc:
    # Scan-image identity is bound to the physical input admitted by this
    # context; callers receive detached path text, never its retained owner.
    def data_path : String
      String.new(@data_input.data_path.to_slice)
    end

    def data_size : Int64
      @data_input.data_size
    end

    protected def data_file_hash : {UInt64, UInt64}
      @data_file_hash
    end

    # :nodoc:
    # Resolve the exact ordinary UInt64 extent used by the live scalar reader
    # without reading payload bytes or consuming transport records.
    def compact_snapshot_uint64_range(
      column_name : String,
      slot_index : Int32,
      expected_stream_name : String?,
      mark_index : Int,
    ) : {Int64, Int64}
      start, finish, _expected_bytes = validated_uint64_mark_range(
        column_name,
        slot_index,
        mark_index,
        expected_stream_name,
      )
      {start, finish}
    end

    # :nodoc:
    # Resolves the same four physical slot extents consumed by
    # read_authenticated_single_mark_event_window. Snapshot admission requires
    # their exact adjacent order so the read cannot switch between coalesced
    # and scattered range semantics after the session is exposed.
    def compact_snapshot_event_range(
      column_name : String,
      expected_stream_names : Array(String),
      mark_index : Int,
    ) : {Int64, Int64}
      unless @mode.mrk4? && expected_stream_names.size == 4
        raise UnsupportedFormatError.new("Compact event snapshot requires an exact four-lane MRK4 binding")
      end
      unless mark_index >= 0 && mark_index < @mark_index.mark_count
        raise ArgumentError.new("Compact event snapshot mark is outside the admitted grid")
      end

      slots = @columns_substreams.slots_for_physical_reader(column_name)
      unless slots.size == 4
        raise UnsupportedFormatError.new("Compact event snapshot requires four physical event lanes")
      end

      start = 0_i64
      previous_finish = 0_i64
      slots.each_with_index do |slot, index|
        expected_name = expected_stream_names[index]
        unless slot.column_name == column_name && slot.stream_name == expected_name
          raise UnsupportedFormatError.new("Compact event snapshot physical lane order differs from its authenticated reader")
        end
        lane_start = @mark_index.position_at(mark_index, slot.index)
        lane_finish = if slot.index + 1 < @mark_index.slot_count
                        @mark_index.position_at(mark_index, slot.index + 1)
                      else
                        @mark_index.position_at(mark_index + 1, 0)
                      end
        if lane_finish < lane_start
          raise CorruptPartError.new("Compact event snapshot lane has descending coordinates")
        end
        if index == 0
          start = lane_start
        elsif lane_start != previous_finish
          raise UnsupportedFormatError.new("Compact event snapshot lanes do not form one coalesced interval")
        end
        previous_finish = lane_finish
      end
      if previous_finish - start > Int32::MAX.to_i64
        raise UnsupportedFormatError.new("Compact event snapshot coalesced interval exceeds its indexed read bound")
      end
      {start, previous_finish}
    end

    # :nodoc:
    # A no-decoder-scratch snapshot read is admitted only when the exact
    # logical interval consumes complete supported frames. Empty ranges remain
    # valid and incur no frame decode.
    def validate_compact_snapshot_full_frames!(start : Int64, finish : Int64) : Nil
      unless @mode.mrk4? && start >= 0 && finish >= start && finish <= @mark_index.frame_index.logical_size
        raise UnsupportedFormatError.new("Compact event snapshot range is outside its admitted MRK4 data image")
      end
      return nil if start == finish

      first, after_last = @mark_index.frame_index.touched_frame_bounds(start, finish)
      if first >= after_last
        raise CorruptPartError.new("Compact event snapshot range has no covering frame")
      end
      frames = @mark_index.frame_index.frames
      unless frames[first].logical_start == start && frames[after_last - 1].logical_end == finish
        raise UnsupportedFormatError.new("Compact event snapshot range cuts through a compressed frame")
      end
      (first...after_last).each do |frame_index|
        method = frames[frame_index].method
        unless method == CompressedBlock::METHOD_LZ4 || method == CompressedBlock::METHOD_ZSTD
          raise UnsupportedFormatError.new("Compact event snapshot requires full LZ4 or ZSTD frames")
        end
      end
      nil
    end

    def frame_index : CompressedFrameIndex
      @mark_index.frame_index
    end

    def transport_budget : CompressedStreamBudget
      @budget
    end

    def compressed_primary_index_signal? : Bool
      @compressed_primary_index_signal
    end

    # Internal binding used by one-child projection admission sessions. A
    # separate reader context for the same path is valid when it borrows the
    # exact same consumptive budget.
    def matches_projection_child_scope?(part_path : String, budget : CompressedStreamBudget) : Bool
      path = File.expand_path(part_path)
      @budget.same?(budget) && @data_input.data_name == "data.bin" &&
        File.expand_path(@data_input.data_path) == File.join(path, "data.bin") &&
        File.expand_path(@data_input.marks_path) == File.join(path, @data_input.marks_name)
    end

    def physical_roster : Array(CompactPhysicalSlot)
      @columns_substreams.roster
    end

    # Logical retained non-grid owner census. The borrowed budget object is
    # charged conservatively for each context even when several contexts share
    # one instance; capacities and allocator/RSS overhead are excluded.
    def retained_workspace_bytes : UInt64
      bytes = instance_sizeof(CompactPartPhysicalContext).to_u64
      bytes = checked_add(bytes, @columns_substreams.retained_workspace_bytes)
      bytes = checked_add(bytes, @data_input.retained_string_workspace_bytes)
      checked_add(bytes, instance_sizeof(CompressedStreamBudget).to_u64)
    end

    def retained_lookup_index_workspace_bytes : UInt64
      @columns_substreams.retained_lookup_index_workspace_bytes
    end

    def retained_grid_workspace_bytes : UInt64
      @mark_index.retained_grid_workspace_bytes
    end

    # Resolve a persisted mark pair in the original whole data.bin coordinate
    # domain. The retained index is header metadata only; callers must still
    # bind detached bytes through exact authenticated shard provenance.
    def logical_position(pair : Tuple(UInt64, UInt64)) : Int64
      @mark_index.logical_position(pair)
    end

    # Rejects public/fabricated shard values unless both their slot interval
    # and detached bytes match this part's authenticated physical source.
    def validate_shard_provenance!(shards : Array(CompactPartPhysicalShard)) : Nil
      if shards.empty? || shards.size > Int32::MAX
        raise CorruptPartError.new("Compact shard provenance roster is empty or oversized")
      end

      record_count = shards.size.to_i64
      # The exact range tape and path-owned shard/path-start descriptors are
      # all allocated below. Reserve their known cardinality first; the paired
      # reader separately charges its own temporary frame/output descriptors.
      if record_count > Int64::MAX // 3_i64
        raise CorruptPartError.new("Compact shard provenance descriptor count overflows")
      end
      @budget.preflight_records(record_count * 3_i64)
      @budget.reserve_records(record_count * 3_i64)
      ranges = Array({Int64, Int64}).new(shards.size)
      previous_end = -1_i64
      shards.each do |shard|
        unless @columns_substreams.slot_matches?(shard.slot_index, shard.stream_name)
          raise CorruptPartError.new("Compact shard stream identity differs from the physical roster")
        end
        if shard.logical_start < previous_end
          raise CorruptPartError.new("Compact path shard intervals overlap or are out of source order")
        end
        unless grid_contains_interval?(shard.slot_index, shard.logical_start, shard.logical_end)
          raise CorruptPartError.new("Compact shard interval is not a saved physical mark-slot interval")
        end
        ranges << {shard.logical_start, shard.logical_end}
        previous_end = shard.logical_end
      end

      authenticated = CompressedMarkReader.read_ranges(
        @data_input.data_path,
        @data_input.data_size,
        ranges,
        @budget,
      )
      unless authenticated.size == shards.size
        raise CorruptPartError.new("Compact shard provenance reader returned an incomplete byte set")
      end
      shards.each_with_index do |shard, index|
        unless shard.matches_bytes?(authenticated[index])
          raise CorruptPartError.new("Compact shard bytes differ from their authenticated physical source")
        end
      end
      nil
    end

    # Binds the exact detached shard snapshot consumed by the caller's parent
    # ledger to the selected column and saved physical mark. Unlike
    # validate_shard_provenance!, this does not accept a shard merely because
    # its interval happens to match some mark in the part. Identity,
    # coordinates, row metadata, and authenticated payload are checked as one
    # parent-column certificate.
    def validate_parent_granule!(
      column_name : String,
      granule : CompactPartPhysicalGranule,
      shards : Array(CompactPartPhysicalShard),
    ) : Nil
      if column_name.empty? || granule.mark < 0 || granule.mark >= @mark_index.mark_count
        raise CorruptPartError.new("Compact parent granule does not identify a selected physical mark")
      end

      slot_count = begin
        @columns_substreams.slot_count_for(column_name)
      rescue ex : ArgumentError
        raise CorruptPartError.new("Compact parent granule names an unknown selected column")
      end
      @budget.preflight_records(slot_count.to_i64)
      @budget.reserve_records(slot_count.to_i64)
      slots = begin
        @columns_substreams.slots_for(column_name)
      rescue ex : ArgumentError
        raise CorruptPartError.new("Compact parent granule names an unknown selected column")
      end
      unless !slots.empty? && slots.size == slot_count && shards.size == slots.size
        raise CorruptPartError.new("Compact parent granule shard roster differs from its selected column")
      end

      expected_row_offset = @mark_index.row_offset_at(granule.mark)
      expected_rows = @mark_index.row_count_at(granule.mark)
      unless granule.row_offset == expected_row_offset && granule.row_count == expected_rows
        raise CorruptPartError.new("Compact parent granule row metadata differs from its saved mark")
      end

      shards.each_with_index do |shard, index|
        slot = slots[index]
        unless shard.slot_index == slot.index && shard.stream_name == slot.stream_name
          raise CorruptPartError.new("Compact parent granule callback order differs from its selected column roster")
        end
        expected_start = @mark_index.position_at(granule.mark, slot.index)
        expected_end = if slot.index + 1 < @mark_index.slot_count
                         @mark_index.position_at(granule.mark, slot.index + 1)
                       else
                         @mark_index.position_at(granule.mark + 1, 0)
                       end
        unless shard.logical_start == expected_start && shard.logical_end == expected_end
          raise CorruptPartError.new("Compact parent granule interval differs from its selected saved mark slot")
        end
      end

      # This second source read is intentional: detached shard objects are
      # public values, so their bytes must be rebound to authenticated payload
      # provenance before any child path can retain them.
      validate_shard_provenance!(shards)
      nil
    end

    # Metadata-only prepared-site binding for an MRK3 root Object. The byte
    # shard has already been authenticated by validate_shard_provenance! when
    # its coordinate context was constructed; this additionally proves that
    # it is the single whole-column slot and exact saved mark interval named by
    # the prepared root identity.
    def validate_mrk3_site!(
      column_name : String,
      physical_prefix : String,
      mark_index : Int,
      shards : Array(CompactPartPhysicalShard),
    ) : Nil
      unless @mode.mrk3? && !column_name.empty? &&
             PhysicalStreamName.escape(column_name) == physical_prefix &&
             shards.size == 1
        raise_invalid_mrk3_site!
      end

      shard = shards[0]
      unless shard.stream_name.nil? &&
             @columns_substreams.slot_column_matches?(shard.slot_index, column_name) &&
             mark_index >= 0 && mark_index < @mark_index.mark_count
        raise_invalid_mrk3_site!
      end

      start = @mark_index.position_at(mark_index, shard.slot_index)
      finish = if shard.slot_index + 1 < @mark_index.slot_count
                 @mark_index.position_at(mark_index, shard.slot_index + 1)
               else
                 @mark_index.position_at(mark_index + 1, 0)
               end
      unless shard.logical_start == start && shard.logical_end == finish
        raise_invalid_mrk3_site!
      end
      nil
    end

    # Detached parent-row grid validated while the Compact mark index was
    # opened. Typed consumers use the same grid as the physical windows; this
    # snapshot does not read or authenticate payload bytes.
    def mark_row_counts : Array(UInt64)
      count = @mark_index.mark_count.to_i64
      @budget.preflight_records(count)
      @budget.reserve_records(count)
      Array(UInt64).new(@mark_index.mark_count) do |index|
        @mark_index.row_count_at(index)
      end
    end

    # Logical payload span for one selected column, derived only from its
    # validated per-mark slot intervals. Compact coordinates are interleaved
    # across columns, so subtracting a selected slot's first coordinate from
    # its terminal coordinate would include unrelated columns (and summing
    # those spans would double-count). This does not open or authenticate data
    # payload frames.
    def logical_bytes_for(column_name : String) : UInt64
      count = @columns_substreams.slot_count_for(column_name).to_i64
      @budget.preflight_records(count)
      @budget.reserve_records(count)
      slots = @columns_substreams.slots_for(column_name)
      total = 0_u64
      @mark_index.mark_count.times do |mark|
        slots.each do |slot|
          first = @mark_index.position_at(mark, slot.index)
          finish = if slot.index + 1 < @mark_index.slot_count
                     @mark_index.position_at(mark, slot.index + 1)
                   else
                     @mark_index.position_at(mark + 1, 0)
                   end
          if finish < first
            raise CorruptPartError.new("Compact selected logical span has descending coordinates")
          end
          size = (finish - first).to_u64
          if size > UInt64::MAX - total
            raise CorruptPartError.new("Compact selected logical span overflows UInt64")
          end
          total += size
        end
      end
      total
    end

    # Metadata-only physical payload bound for one exact MRK4
    # Array(Nullable(UInt64)) mark. A nil result means the saved lane lengths
    # cannot admit the exact ordinary encoding, so callers should use the
    # established serial decoder to report the selected-mark error.
    def nullable_uint64_array_mark_bounds(
      column_name : String,
      mark_index : Int,
      expected_rows : UInt64,
      slot_indexes : {Int32, Int32, Int32},
    ) : {UInt64, UInt64}?
      return nil unless @mode.mrk4? && mark_index >= 0 && mark_index < @mark_index.mark_count
      return nil unless @mark_index.row_count_at(mark_index) == expected_rows

      begin
        return nil unless @columns_substreams.exact_three_slot_indexes_for_column?(column_name, slot_indexes)
        data_bytes = logical_span_size(mark_index, slot_indexes[2])
        null_bytes = logical_span_size(mark_index, slot_indexes[1])
        sizes_bytes = logical_span_size(mark_index, slot_indexes[0])
        return nil unless expected_rows <= UInt64::MAX // sizeof(UInt64).to_u64
        return nil unless sizes_bytes == expected_rows * sizeof(UInt64).to_u64
        return nil unless data_bytes % sizeof(UInt64).to_u64 == 0_u64
        elements = data_bytes // sizeof(UInt64).to_u64
        return nil unless null_bytes == elements
        return nil if data_bytes > UInt64::MAX - null_bytes || data_bytes + null_bytes > UInt64::MAX - sizes_bytes
        {data_bytes + null_bytes + sizes_bytes, elements}
      rescue ex : ArgumentError | CorruptPartError
        nil
      end
    end

    # Exact selected-column byte count for one already-admitted mark. This is
    # derived only from the saved MRK4 coordinates and does not inspect the
    # compressed data payload.
    def logical_bytes_for_mark(
      column_name : String,
      mark_index : Int,
      slot_indexes : {Int32, Int32, Int32},
    ) : UInt64
      unless @mode.mrk4? && mark_index >= 0 && mark_index < @mark_index.mark_count
        raise UnsupportedFormatError.new("one-mark Compact byte census requires an in-range MRK4 mark")
      end
      rows = @mark_index.row_count_at(mark_index)
      bounds = nullable_uint64_array_mark_bounds(column_name, mark_index, rows, slot_indexes) ||
               raise(CorruptPartError.new("Compact nullable-array mark lacks its exact admitted lane lengths"))
      bounds[0]
    end

    # Internal metadata-only guard for the hidden UInt64 sibling used by the
    # Compact projection Count reader. Its one callback must span exactly
    # eight bytes per parent row on every mark, including marks outside a
    # selected value window.
    def validate_uint64_single_callback_spans!(column_name : String, expected_stream_name : String) : Nil
      validate_uint64_single_callback_span_and_slot!(column_name, expected_stream_name)
      nil
    end

    # The endpoint reader also needs the exact slot just validated. Returning
    # its index avoids constructing and retaining a second detached slot copy.
    def validate_uint64_single_callback_span_and_slot!(column_name : String, expected_stream_name : String) : Int32
      validate_fixed_width_single_callback_span_slot!(column_name, expected_stream_name, 8_u64, "UInt64 key")
    end

    # Authenticates the tuple entries needed by primary.cidx against every
    # leading UInt64 lane in one bounded physical read. The index grid is
    # already size-bounded by admission before this method is called; this
    # method independently derives the endpoint cardinality before allocating
    # the range tape.
    def validate_projection_uint64_index_endpoints!(key_names : Array(String), index_bytes : Bytes) : Nil
      unless @mode == CompactMarkFormat::Mrk4 && !key_names.empty? && @mark_index.mark_count > 0
        raise UnsupportedFormatError.new("Compact compressed projection index requires MRK4 UInt64 key lanes")
      end

      key_count = key_names.size.to_i64
      mark_count = @mark_index.mark_count.to_i64
      entry_count = mark_count + 1_i64
      if key_count <= 0 || entry_count <= 0 || key_count > Int64::MAX // sizeof(UInt64).to_i64
        raise CorruptPartError.new("Compact compressed primary index tuple cardinality overflows")
      end
      bytes_per_entry = key_count * sizeof(UInt64).to_i64
      if entry_count > PrimaryKeyIndex::MAX_INDEX_ENTRIES.to_i64 ||
         entry_count > PrimaryKeyIndex::MAX_INDEX_FILE_BYTES // bytes_per_entry
        raise CorruptPartError.new("Compact compressed primary index exceeds its tuple bound")
      end
      expected_bytes = entry_count * bytes_per_entry
      unless expected_bytes <= Int32::MAX && index_bytes.size.to_i64 == expected_bytes
        raise CorruptPartError.new("Compact compressed primary index byte size differs from its mark grid")
      end
      range_count = entry_count * key_count
      unless range_count <= Int32::MAX
        raise CorruptPartError.new("Compact compressed primary index endpoint count exceeds its reader bound")
      end

      # The range tape below and read_ranges' detached span/output descriptors
      # are both charged before allocation. read_ranges also charges the
      # touched frame headers, decode work, and result bytes against this same
      # context budget.
      if range_count > Int64::MAX // 2_i64
        raise CorruptPartError.new("Compact compressed primary index endpoint records overflow")
      end
      @budget.preflight_records(range_count * 2_i64)
      @budget.reserve_records(range_count)

      slot_indices = Array(Int32).new(key_names.size)
      key_names.each do |key_name|
        slot_indices << validate_uint64_single_callback_span_and_slot!(
          key_name,
          PhysicalStreamName.escape(key_name),
        )
      end

      ranges = Array({Int64, Int64}).new(range_count.to_i)
      mark_count.to_i.times do |mark|
        slot_indices.each do |slot_index|
          start = @mark_index.position_at(mark, slot_index)
          finish = if slot_index + 1 < @mark_index.slot_count
                     @mark_index.position_at(mark, slot_index + 1)
                   else
                     @mark_index.position_at(mark + 1, 0)
                   end
          if finish < start || finish - start < sizeof(UInt64).to_i64
            raise CorruptPartError.new("Compact compressed primary index mark-start endpoint is outside its key span")
          end
          ranges << {start, start + sizeof(UInt64).to_i64}
        end
      end

      slot_indices.each do |slot_index|
        start = @mark_index.position_at(mark_count.to_i - 1, slot_index)
        finish = if slot_index + 1 < @mark_index.slot_count
                   @mark_index.position_at(mark_count.to_i - 1, slot_index + 1)
                 else
                   @mark_index.position_at(mark_count.to_i, 0)
                 end
        if finish < start || finish - start < sizeof(UInt64).to_i64
          raise CorruptPartError.new("Compact compressed primary index terminal endpoint is outside its key span")
        end
        ranges << {finish - sizeof(UInt64).to_i64, finish}
      end

      endpoint_bytes = CompressedMarkReader.read_ranges(
        @data_input.data_path,
        @data_input.data_size,
        ranges,
        @budget,
      )
      unless endpoint_bytes.size.to_i64 == range_count
        raise CorruptPartError.new("Compact compressed primary index endpoint reader returned an incomplete tuple grid")
      end

      index_offset = 0
      endpoint_bytes.each_with_index do |actual_bytes, endpoint_index|
        unless actual_bytes.size == sizeof(UInt64)
          raise CorruptPartError.new("Compact compressed primary index endpoint is not one UInt64 value")
        end
        expected_value = IO::ByteFormat::LittleEndian.decode(UInt64, index_bytes[index_offset, sizeof(UInt64)])
        actual_value = IO::ByteFormat::LittleEndian.decode(UInt64, actual_bytes)
        unless expected_value == actual_value
          raise CorruptPartError.new("compressed primary index differs from the ordered Compact key marks")
        end
        index_offset += sizeof(UInt64)
      end
      unless index_offset.to_i64 == expected_bytes
        raise CorruptPartError.new("Compact compressed primary index did not validate every ordered tuple endpoint")
      end
      nil
    end

    # Projection aggregate admission uses this for fixed-width state lanes as
    # well as the hidden UInt64 key. Validation covers the complete physical
    # mark grid so windows and EOF reads cannot hide a malformed later span.
    def validate_fixed_width_single_callback_spans!(
      column_name : String,
      expected_stream_name : String,
      width : UInt64,
      lane_label : String,
    ) : Nil
      validate_fixed_width_single_callback_span_slot!(column_name, expected_stream_name, width, lane_label)
      nil
    end

    # :nodoc:
    # Validate one exact MRK4 stream even when its parent JSON column has
    # other callback streams. Every mark is checked before a caller can emit.
    def validate_fixed_width_stream_spans!(
      column_name : String,
      expected_stream_name : String,
      width : UInt64,
      lane_label : String,
    ) : Int32
      unless @mode.mrk4?
        raise UnsupportedFormatError.new("Compact #{lane_label} stream selection requires MRK4")
      end
      if width == 0_u64
        raise ArgumentError.new("Compact fixed-width stream width must be positive")
      end

      slot_count = @columns_substreams.slot_count_for(column_name)
      @budget.preflight_records(slot_count.to_i64)
      @budget.reserve_records(slot_count.to_i64)
      slot_index = @columns_substreams.unique_slot_index_for(column_name, expected_stream_name)
      validate_fixed_width_stream_mark_spans!(column_name, slot_index, expected_stream_name, width, lane_label)
      slot_index
    end

    # :nodoc:
    # Exact transient decoder-buffer upper bound for the frames a selected
    # mark may need. Whole ordinary frames decode into the result directly;
    # partial frames use their decoded size, and Multiple needs its 11-byte
    # nested-envelope overhead as well.
    def fixed_width_stream_workspace_bytes(
      column_name : String,
      slot_index : Int32,
      mark_index : Int,
      expected_stream_name : String,
      width : UInt64,
      lane_label : String,
    ) : UInt64
      start, finish, _ = validated_fixed_width_stream_mark_range(
        column_name,
        slot_index,
        mark_index,
        expected_stream_name,
        width,
        lane_label,
      )
      first, last = @mark_index.frame_index.touched_frame_bounds(start, finish)
      workspace_bytes = 0_u64
      frame_index = first
      while frame_index < last
        frame = @mark_index.frame_index.frames[frame_index]
        partial = frame.logical_start < start || frame.logical_end > finish
        if partial || frame.method == CompressedBlock::METHOD_MULTIPLE
          frame_bytes = frame.decompressed_size.to_u64
          if frame.method == CompressedBlock::METHOD_MULTIPLE
            frame_bytes = checked_add(frame_bytes, 11_u64)
          end
          workspace_bytes = frame_bytes if frame_bytes > workspace_bytes
        end
        frame_index += 1
      end
      workspace_bytes
    end

    # Conservative high-water bound for an indexed UInt64 mark reader's
    # reusable decoder workspace. The caller-owned destination handles whole
    # ordinary frames directly; charging every frame's decoded size (plus the
    # checked Multiple envelope) also covers partial-frame and nested decode
    # paths without depending on which mark a worker receives.
    def maximum_indexed_decode_workspace_bytes : UInt64
      workspace_bytes = 0_u64
      @mark_index.frame_index.frames.each do |frame|
        frame_bytes = frame.decompressed_size.to_u64
        if frame.method == CompressedBlock::METHOD_MULTIPLE
          frame_bytes = checked_add(frame_bytes, 11_u64)
        end
        workspace_bytes = frame_bytes if frame_bytes > workspace_bytes
      end
      workspace_bytes
    end

    # :nodoc:
    # Authenticate one exact fixed-width MRK4 stream mark into caller-owned
    # storage, preserving the ordinary frame checksum and transport path.
    def read_fixed_width_stream_mark_into(
      column_name : String,
      slot_index : Int32,
      mark_index : Int,
      expected_stream_name : String,
      width : UInt64,
      lane_label : String,
      destination : Bytes,
      workspace : CompressedBlock::DecodeWorkspace,
    ) : Nil
      start, finish, expected_bytes = validated_fixed_width_stream_mark_range(
        column_name,
        slot_index,
        mark_index,
        expected_stream_name,
        width,
        lane_label,
      )
      unless destination.size.to_u64 == expected_bytes
        raise CorruptPartError.new("Compact #{lane_label} destination width differs from its exact row width")
      end

      # The physical caller range and the transport range descriptor are
      # accounted separately, matching the existing direct UInt64 reader.
      @budget.preflight_records(2_i64)
      @budget.reserve_records(1_i64)
      @budget.preflight_file_bytes(@data_input.data_size)
      MMapDataSource.with_file(
        @data_input.data_path,
        @data_input.data_size,
        @budget.limits.max_file_bytes,
      ) do |data|
        @budget.reserve_file_bytes(@data_input.data_size)
        index = @mark_index.frame_index
        index.validate_data_geometry!(data, @budget.limits, @budget)
        CompressedMarkReader.read_range_into_indexed(
          data,
          index,
          start,
          finish,
          destination,
          workspace,
          @budget,
        )
      end
      nil
    end

    private def validate_fixed_width_single_callback_span_slot!(
      column_name : String,
      expected_stream_name : String,
      width : UInt64,
      lane_label : String,
    ) : Int32
      unless @mode.mrk4?
        raise UnsupportedFormatError.new("Compact fixed-width projection lane validation requires MRK4")
      end
      if width == 0_u64
        raise ArgumentError.new("Compact fixed-width projection lane width must be positive")
      end

      slot_count = @columns_substreams.slot_count_for(column_name)
      unless slot_count == 1
        raise CorruptPartError.new("Compact #{lane_label} span requires exactly one physical callback")
      end
      @budget.preflight_records(slot_count.to_i64)
      @budget.reserve_records(slot_count.to_i64)

      slots = @columns_substreams.slots_for(column_name)
      unless slots.size == 1
        raise CorruptPartError.new("Compact #{lane_label} span descriptor differs from its bounded slot count")
      end
      slot = slots[0]
      unless slot.stream_name == expected_stream_name
        raise CorruptPartError.new("Compact #{lane_label} callback identity differs from its expected span")
      end

      @mark_index.mark_count.times do |mark|
        rows = @mark_index.row_count_at(mark)
        if rows > UInt64::MAX // width
          raise CorruptPartError.new("Compact #{lane_label} span row width overflows")
        end
        expected_bytes = rows * width
        start = @mark_index.position_at(mark, slot.index)
        finish = if slot.index + 1 < @mark_index.slot_count
                   @mark_index.position_at(mark, slot.index + 1)
                 else
                   @mark_index.position_at(mark + 1, 0)
                 end
        if finish < start
          raise CorruptPartError.new("Compact #{lane_label} span has descending coordinates")
        end
        unless (finish - start).to_u64 == expected_bytes
          raise CorruptPartError.new("Compact #{lane_label} span differs from its exact row width")
        end
      end
      slot.index
    end

    def read_window(
      column_name : String,
      first_mark : Int,
      mark_count : Int,
    ) : CompactPartPhysicalWindow
      read_window_internal(column_name, first_mark, mark_count, @budget, nil)
    end

    # :nodoc:
    # Reads one fresh ordinary MRK4 mark and coalesces its complete physical
    # callback roster only when those lane intervals are adjacent.
    protected def read_coalesced_single_mark_window(
      column_name : String,
      mark_index : Int,
      retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
    ) : CompactPartPhysicalWindow
      unless @mode.mrk4?
        raise UnsupportedFormatError.new("coalesced Compact columnar windows require MRK4 marks")
      end
      read_window_internal(
        column_name,
        mark_index,
        1,
        @budget,
        nil,
        coalesce_all_adjacent_lanes: true,
        retained_mapping_cache: retained_mapping_cache,
      )
    end

    # Preserve the ordinary lane adjacency and range accounting rules while
    # reading from the scan's validated mapping.
    protected def read_indexed_columnar_mark_window(
      column_name : String,
      mark_index : Int,
      image : CompactUInt64ScanImage,
    ) : CompactPartPhysicalWindow
      unless @mode.mrk4?
        raise UnsupportedFormatError.new("indexed Compact columnar windows require MRK4 marks")
      end
      image.validate_context!(self)
      unless image.transport_budget.same?(@budget)
        raise ArgumentError.new("indexed Compact columnar windows require the admitted budget")
      end
      read_window_internal(column_name, mark_index, 1, @budget, @mark_index.frame_index, coalesce_all_adjacent_lanes: true, scan_image: image)
    end

    # Scoped scans bind adjacent indexed payloads without constructing a
    # physical window. Nonadjacent rosters use the ordinary window reader.
    protected def read_indexed_columnar_lanes(
      column_name : String, mark : Int32, image : CompactUInt64ScanImage,
      callbacks : Array(String), role_slots : Array(Int32), lanes : Array(Bytes),
    ) : {Bytes, UInt64}?
      unless @mode.mrk4? && image.transport_budget.same?(@budget)
        raise ArgumentError.new("indexed Compact lanes require the admitted image budget")
      end
      image.validate_context!(self)
      unless mark >= 0 && mark < @mark_index.mark_count
        raise ArgumentError.new("Compact mark selection is outside the grid")
      end
      slots = @columns_substreams.slots_for_physical_reader(column_name)
      return nil if slots.empty?
      first = @mark_index.position_at(mark, slots[0].index)
      finish = first
      slots.each do |slot|
        start, last = columnar_slot_range(mark, slot.index)
        raise CorruptPartError.new("Compact slot interval has descending logical coordinates") if last < start
        return nil unless start == finish
        finish = last
      end
      return nil if finish - first > Int32::MAX
      count = slots.size.to_i64
      @budget.preflight_records(1_i64 + 3_i64 * count)
      @budget.reserve_records(1_i64 + 2_i64 * count)
      @budget.reserve_records(count - 1_i64)
      payload = image.read_immutable_columnar_range(first, finish)
      {% if flag?(:nested_columnar_profile) %}
        binding_started = Time.instant
      {% end %}
      offset = @mark_index.row_offset_at(mark)
      rows = @mark_index.row_count_at(mark)
      if rows > UInt64::MAX - offset
        raise CorruptPartError.new("Compact window row offset overflows")
      end
      if rows > Int32::MAX.to_u64
        raise CorruptPartError.new("Compact parent rows exceed the BinaryBulk in-memory domain")
      end
      unless slots.size == callbacks.size && lanes.size == role_slots.size && slots.size == lanes.size
        raise CorruptPartError.new("Compact mrk4 callbacks differ from the selected serializer roster")
      end
      slots.each_with_index do |slot, index|
        unless slot.stream_name == callbacks[index]
          raise CorruptPartError.new("Compact mrk4 callbacks differ from the selected serializer roster")
        end
        start, last = columnar_slot_range(mark, slot.index)
        lanes[role_slots[index]] = coalesced_event_lane_view(payload, start, last, first)
      end
      {% if flag?(:nested_columnar_profile) %}
        if prof = NestedColumnarProfile.current?
          prof.physical_ns += NestedColumnarProfile.elapsed(binding_started)
        end
      {% end %}
      {payload, rows}
    end

    private def columnar_slot_range(mark : Int32, slot : Int32) : {Int64, Int64}
      start = @mark_index.position_at(mark, slot)
      finish = if slot + 1 < @mark_index.slot_count
                 @mark_index.position_at(mark, slot + 1)
               else
                 @mark_index.position_at(mark + 1, 0)
               end
      {start, finish}
    end

    # :nodoc:
    # Exact MRK4 array event reads bind their selected window to the frame
    # geometry admitted with this mark grid. Payload checksums remain lazy and
    # are still verified for every touched frame.
    def read_authenticated_single_mark_event_window(
      column_name : String,
      mark_index : Int,
      coalesce_adjacent_lane_count : Int32 = 4,
      retained_mapping : CompactRetainedDataMapping? = nil,
      scan_image : CompactUInt64ScanImage? = nil,
      decode_workspace : CompressedBlock::DecodeWorkspace? = nil,
      retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
    ) : CompactPartPhysicalWindow
      unless @mode.mrk4?
        raise UnsupportedFormatError.new("authenticated Compact event window requires MRK4 marks")
      end
      unless coalesce_adjacent_lane_count == 3 || coalesce_adjacent_lane_count == 4
        raise ArgumentError.new("authenticated Compact event window requires an exact three- or four-lane roster")
      end
      budget = @budget
      if scan_image
        unless retained_mapping.nil? && decode_workspace && scan_image.belongs_to_budget?(@budget)
          raise ArgumentError.new("indexed Compact event reads require the admitted image budget and a private decoder workspace")
        end
        scan_image.validate_context!(self)
        budget = scan_image.transport_budget
      elsif decode_workspace
        raise ArgumentError.new("Compact event decoder workspace requires a scan image")
      end
      read_window_internal(
        column_name,
        mark_index,
        1,
        budget,
        @mark_index.frame_index,
        retained_mapping,
        coalesce_adjacent_event_lane_count: coalesce_adjacent_lane_count,
        scan_image: scan_image,
        decode_workspace: decode_workspace,
        retained_mapping_cache: retained_mapping_cache,
      )
    end

    # :nodoc:
    # Exact nullable UInt64 scans can retain the one coalesced detached payload
    # directly. Return nil without touching the budget whenever the selected
    # physical binding or interval is outside that narrow shape; the caller
    # then uses the generic authenticated window path and its existing errors.
    def read_authenticated_nullable_uint64_lanes(
      column_name : String,
      mark_index : Int,
      observed_callback_roster : Array(String),
      slot_indexes : {Int32, Int32, Int32},
      retained_mapping : CompactRetainedDataMapping? = nil,
      scan_image : CompactUInt64ScanImage? = nil,
      decode_workspace : CompressedBlock::DecodeWorkspace? = nil,
      fingerprint_output : Pointer(CompressedFrameFingerprint?)? = nil,
    ) : CompactArrayNullableUInt64Lanes?
      unless @mode.mrk4?
        raise UnsupportedFormatError.new("authenticated Compact event window requires MRK4 marks")
      end
      if scan_image
        unless retained_mapping.nil? && decode_workspace && scan_image.belongs_to_budget?(@budget)
          raise ArgumentError.new("indexed Compact event reads require the admitted image budget and a private decoder workspace")
        end
        scan_image.validate_context!(self)
      elsif decode_workspace
        raise ArgumentError.new("Compact event decoder workspace requires a scan image")
      end

      return nil if mark_index < 0 || mark_index >= @mark_index.mark_count
      return nil unless observed_callback_roster.size == 3 &&
                        @columns_substreams.exact_three_slot_indexes_for_column?(column_name, slot_indexes)

      slots = @columns_substreams.slots_for_physical_reader(column_name)
      return nil unless slots.size == 3
      return nil unless slots[0].index == slot_indexes[0] &&
                        slots[1].index == slot_indexes[1] &&
                        slots[2].index == slot_indexes[2] &&
                        slot_indexes[1] == slot_indexes[0] + 1 &&
                        slot_indexes[2] == slot_indexes[1] + 1
      3.times do |index|
        unless @columns_substreams.slot_matches?(slot_indexes[index], column_name, observed_callback_roster[index])
          return nil
        end
      end

      ranges = nullable_uint64_coalesced_ranges(mark_index, slot_indexes) || return nil

      # Keep the old descriptor and range record order. The old window path
      # charged 7 descriptor records, prepaid the two discarded lane ranges,
      # and let the transport charge its one combined range.
      descriptor_charge = 7_i64
      budget = scan_image.try(&.transport_budget) || @budget
      budget.preflight_records(descriptor_charge + 3_i64)
      budget.reserve_records(descriptor_charge)
      budget.reserve_records(2_i64)

      lane_cache = scan_image.try(&.nullable_lane_cache)
      if cache = lane_cache
        if entry = cache.lookup(mark_index)
          unless entry.start == ranges[0] && entry.finish == ranges[5] &&
                 entry.lanes.column == column_name && entry.lanes.mark_index == mark_index
            raise CorruptPartError.new("Compact nullable lane cache identity differs from the validated mark grid")
          end
          unless CompressedMarkReader.verify_single_range_cached(
                   scan_image.not_nil!.data,
                   scan_image.not_nil!.frame_index,
                   ranges[0],
                   ranges[5],
                   budget,
                   entry.fingerprint,
                 )
            raise CorruptPartError.new("compressed frame checksum mismatch")
          end

          @mark_index.row_offset_at(mark_index)
          unless entry.lanes.row_count == @mark_index.row_count_at(mark_index)
            raise CorruptPartError.new("Compact cached nullable lanes differ from the validated mark grid")
          end
          return entry.lanes
        end
      end

      cache_fingerprint_output = if lane_cache && scan_image && fingerprint_output &&
                                    CompressedMarkReader.cacheable_single_frame_range?(
                                      scan_image.frame_index,
                                      ranges[0],
                                      ranges[5],
                                    )
                                   fingerprint_output
                                 else
                                   nil
                                 end

      payload = if mapping = retained_mapping
                  CompressedMarkReader.read_retained_range(
                    @data_input.data_path,
                    @data_input.data_size,
                    ranges[0],
                    ranges[5],
                    budget,
                    @mark_index.frame_index,
                    mapping,
                  )
                elsif image = scan_image
                  CompressedMarkReader.read_single_range_indexed(
                    image.data,
                    image.frame_index,
                    ranges[0],
                    ranges[5],
                    budget,
                    decode_workspace,
                    cache_fingerprint_output,
                  )
                else
                  range = [{ranges[0], ranges[5]}]
                  payloads = CompressedMarkReader.read_ranges(
                    @data_input.data_path,
                    @data_input.data_size,
                    range,
                    budget,
                    expected_frame_index: @mark_index.frame_index,
                    reuse_expected_frame_index: true,
                  )
                  unless payloads.size == 1
                    raise CorruptPartError.new("Compact coalesced reader returned an incomplete event extent")
                  end
                  payloads[0]
                end

      # Preserve the generic window's post-read row-offset validation even
      # though the specialized lane owner does not need a granule descriptor.
      @mark_index.row_offset_at(mark_index)
      row_count = @mark_index.row_count_at(mark_index)
      combined_start = ranges[0]
      CompactArrayNullableUInt64Lanes.from_owned_payload(
        column_name,
        mark_index.to_i32,
        row_count,
        payload,
        ranges[0] - combined_start,
        ranges[1] - ranges[0],
        ranges[2] - combined_start,
        ranges[3] - ranges[2],
        ranges[4] - combined_start,
        ranges[5] - ranges[4],
      )
    end

    # :nodoc:
    # The exact root LowCardinality scan path owns one operation budget and
    # reuses the frame descriptors retained with this admitted mark grid.
    def read_low_cardinality_scan_window(
      column_name : String,
      first_mark : Int,
      mark_count : Int,
      operation_budget : CompressedStreamBudget,
      retained_mapping : CompactRetainedDataMapping? = nil,
    ) : CompactPartPhysicalWindow
      unless operation_budget.limits.same?(@budget.limits)
        raise CorruptPartError.new("Compact scan budget differs from its admitted transport limits")
      end
      retained_mapping.try(&.validate_context!(@data_input.data_path, @data_input.data_size))
      read_window_internal(
        column_name,
        first_mark,
        mark_count,
        operation_budget,
        @mark_index.frame_index,
        retained_mapping,
      )
    end

    private def read_window_internal(
      column_name : String,
      first_mark : Int,
      mark_count : Int,
      budget : CompressedStreamBudget,
      expected_frame_index : CompressedFrameIndex?,
      retained_mapping : CompactRetainedDataMapping? = nil,
      coalesce_adjacent_event_lane_count : Int32? = nil,
      coalesce_all_adjacent_lanes : Bool = false,
      scan_image : CompactUInt64ScanImage? = nil,
      decode_workspace : CompressedBlock::DecodeWorkspace? = nil,
      retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
    ) : CompactPartPhysicalWindow
      raise ArgumentError.new("first mark must be nonnegative") if first_mark < 0
      raise ArgumentError.new("mark count must be nonnegative") if mark_count < 0
      if first_mark > @mark_index.mark_count || mark_count > @mark_index.mark_count - first_mark
        raise ArgumentError.new("Compact mark selection is outside the grid")
      end
      if first_mark > Int32::MAX || mark_count > Int32::MAX
        raise ArgumentError.new("Compact mark selection exceeds supported in-memory domain")
      end

      slots = @columns_substreams.slots_for_physical_reader(column_name)
      slot_count = slots.size
      shard_count = mark_count.to_i64 * slot_count.to_i64
      if shard_count > Int32::MAX || mark_count > Int32::MAX
        raise CorruptPartError.new("Compact window descriptor count exceeds supported in-memory domain")
      end
      # Keep the per-window slot record charge, including for an empty window.
      # read_ranges consumes its own range-record charge before making its
      # detached output descriptors.
      descriptor_charge = mark_count.to_i64 + shard_count + slot_count.to_i64
      if shard_count > Int64::MAX - descriptor_charge
        raise CorruptPartError.new("Compact window descriptor count overflows")
      end
      budget.preflight_records(descriptor_charge + shard_count)
      budget.reserve_records(descriptor_charge)

      ranges = Array({Int64, Int64}).new(shard_count.to_i)
      mark_count.times do |window_index|
        mark = first_mark + window_index
        slots.each do |slot|
          start = @mark_index.position_at(mark, slot.index)
          finish = if slot.index + 1 < @mark_index.slot_count
                     @mark_index.position_at(mark, slot.index + 1)
                   else
                     @mark_index.position_at(mark + 1, 0)
                   end
          if finish < start
            raise CorruptPartError.new("Compact slot interval has descending logical coordinates")
          end
          ranges << {start, finish}
        end
      end

      coalesced_range = if coalesce_all_adjacent_lanes
                          coalesced_adjacent_event_range(ranges, ranges.size.to_i32)
                        else
                          coalesce_adjacent_event_lane_count.try do |lane_count|
                            coalesced_adjacent_event_range(ranges, lane_count)
                          end
                        end
      if coalesced_range && !coalesce_all_adjacent_lanes
        # Preserve the exact event route's split range charge. Columnar
        # reads reserve all lane records together in read_single_range.
        budget.reserve_records(ranges.size.to_i64 - 1_i64)
      end

      if image = scan_image
        unless expected_frame_index && image.transport_budget.same?(budget)
          raise CorruptPartError.new("Compact indexed event image differs from its admitted range context")
        end
        image.validate_context!(self)
      end

      read_payloads = if range = coalesced_range
                        start, finish = range
                        if image = scan_image
                          if coalesce_all_adjacent_lanes
                            budget.reserve_records(ranges.size.to_i64 - 1_i64)
                            image.read_immutable_columnar_range(start, finish)
                          elsif coalesce_adjacent_event_lane_count == 4 && (cache = image.event_range_cache)
                            cache.read(first_mark, column_name, start, finish, budget, decode_workspace)
                          else
                            CompressedMarkReader.read_single_range_indexed(
                              image.data, image.frame_index, start, finish, budget, decode_workspace,
                            )
                          end
                        elsif mapping = retained_mapping
                          CompressedMarkReader.read_retained_range(
                            @data_input.data_path,
                            @data_input.data_size,
                            start,
                            finish,
                            budget,
                            @mark_index.frame_index,
                            mapping,
                          )
                        else
                          CompressedMarkReader.read_single_range(
                            @data_input.data_path,
                            @data_input.data_size,
                            start,
                            finish,
                            budget,
                            expected_frame_index: expected_frame_index,
                            reuse_expected_frame_index: !expected_frame_index.nil?,
                            retained_mapping_cache: retained_mapping_cache,
                            range_record_count: coalesce_all_adjacent_lanes ? ranges.size : 1_i32,
                          )
                        end
                      elsif image = scan_image
                        if coalesce_all_adjacent_lanes
                          image.read_immutable_columnar_ranges(ranges)
                        else
                          CompressedMarkReader.read_ranges_indexed(
                            image.data,
                            image.frame_index,
                            ranges,
                            budget,
                            workspace: decode_workspace,
                          )
                        end
                      else
                        CompressedMarkReader.read_ranges(
                          @data_input.data_path,
                          @data_input.data_size,
                          ranges,
                          budget,
                          expected_frame_index: expected_frame_index,
                          reuse_expected_frame_index: !expected_frame_index.nil?,
                          retained_mapping: retained_mapping,
                          retained_mapping_cache: retained_mapping_cache,
                        )
                      end
      if read_payloads.is_a?(Array(Bytes)) && read_payloads.size != ranges.size
        raise CorruptPartError.new("Compact physical reader returned an incomplete shard set")
      end

      window_row_offset = @mark_index.row_offset_at(first_mark)
      row_offset = window_row_offset
      granules = Array(CompactPartPhysicalGranule).new(mark_count)
      shard_index = 0
      mark_count.times do |window_index|
        mark = first_mark + window_index
        row_count = @mark_index.row_count_at(mark)
        shards = Array(CompactPartPhysicalShard).new(slots.size)
        slots.each do |slot|
          start, finish = ranges[shard_index]
          bytes = if read_payloads.is_a?(Bytes)
                    coalesced_event_lane_view(read_payloads, start, finish, ranges[0][0])
                  else
                    read_payloads[shard_index]
                  end
          shards << CompactPartPhysicalShard.from_owned_bytes(
            slot.index,
            slot.stream_name,
            start,
            finish,
            bytes
          )
          shard_index += 1
        end
        granules << CompactPartPhysicalGranule.from_owned_shards(
          mark.to_i32,
          row_offset,
          row_count,
          shards,
        )
        if row_count > UInt64::MAX - row_offset
          raise CorruptPartError.new("Compact window row offset overflows")
        end
        row_offset += row_count
      end

      CompactPartPhysicalWindow.from_owned_granules(
        @mode,
        column_name,
        first_mark.to_i32,
        window_row_offset,
        granules
      )
    end

    private def logical_span_size(mark_index : Int, slot_index : Int) : UInt64
      start = @mark_index.position_at(mark_index, slot_index)
      finish = if slot_index + 1 < @mark_index.slot_count
                 @mark_index.position_at(mark_index, slot_index + 1)
               else
                 @mark_index.position_at(mark_index + 1, 0)
               end
      if finish < start
        raise CorruptPartError.new("Compact selected logical span has descending coordinates")
      end
      (finish - start).to_u64
    end

    private def nullable_uint64_coalesced_ranges(
      mark_index : Int,
      slot_indexes : {Int32, Int32, Int32},
    ) : Tuple(Int64, Int64, Int64, Int64, Int64, Int64)?
      ranges = uninitialized Int64[6]
      3.times do |index|
        slot_index = slot_indexes[index]
        start = @mark_index.position_at(mark_index, slot_index)
        finish = if slot_index + 1 < @mark_index.slot_count
                   @mark_index.position_at(mark_index, slot_index + 1)
                 else
                   @mark_index.position_at(mark_index + 1, 0)
                 end
        return nil if finish < start
        ranges[index * 2] = start
        ranges[index * 2 + 1] = finish
      end
      return nil unless ranges[2] == ranges[1] && ranges[4] == ranges[3]
      return nil if ranges[5] - ranges[0] > Int32::MAX.to_i64

      {
        ranges[0], ranges[1], ranges[2],
        ranges[3], ranges[4], ranges[5],
      }
    rescue ex : ArgumentError | CorruptPartError
      nil
    end

    private def coalesced_adjacent_event_range(
      ranges : Array({Int64, Int64}),
      expected_lane_count : Int32,
    ) : {Int64, Int64}?
      return nil if ranges.empty? || ranges.size != expected_lane_count
      # Ranges follow the physical slot roster and the admitted mark grid.
      combined_start = ranges[0][0]
      combined_end = combined_start
      ranges.each do |range|
        unless range[0] == combined_end && range[1] >= range[0]
          return nil
        end
        combined_end = range[1]
      end
      return nil if combined_end - combined_start > Int32::MAX.to_i64
      {combined_start, combined_end}
    end

    private def coalesced_event_lane_view(
      combined_payload : Bytes,
      start : Int64,
      finish : Int64,
      combined_start : Int64,
    ) : Bytes
      offset = start - combined_start
      size = finish - start
      if offset < 0 || size < 0 || offset > combined_payload.size.to_i64 ||
         size > combined_payload.size.to_i64 - offset
        raise CorruptPartError.new("Compact event lane exceeds its coalesced extent")
      end
      if combined_payload.empty?
        Bytes.new(0, read_only: true)
      else
        Bytes.new(combined_payload.to_unsafe + offset.to_i, size.to_i, read_only: true)
      end
    end

    # Reads complete mark windows for several selected columns through one
    # `read_ranges` call and one mmap. Advanced root JSON plans use this to bind
    # the JSON schedule and ordinary UInt64 companion bytes to the same
    # authenticated source image.
    def read_complete_windows_with_fingerprints(
      column_names : Array(String),
    ) : Tuple(Hash(String, CompactPartPhysicalWindow), Array(CompressedFrameFingerprint))
      read_complete_windows_with_fingerprints_for_capture(column_names, nil)
    end

    # Transfers fresh read_ranges output owners into this authenticated capture.
    # Public window and shard accessors continue to return detached snapshots.
    protected def read_complete_windows_with_fingerprints_for_capture(
      column_names : Array(String),
      workspace : CompressedBlock::DecodeWorkspace?,
    ) : Tuple(Hash(String, CompactPartPhysicalWindow), Array(CompressedFrameFingerprint))
      unless @mode.mrk4?
        raise UnsupportedFormatError.new("shared Compact source plans require MRK4 marks")
      end
      if column_names.empty?
        raise ArgumentError.new("Compact shared source plan has no selected columns")
      end

      seen = Set(String).new
      selected_slots = Hash(String, Array(CompactPhysicalSlot)).new(initial_capacity: column_names.size)
      shard_count = 0_i64
      descriptor_count = 0_i64
      column_names.each do |name|
        if name.empty? || !seen.add?(name)
          raise ArgumentError.new("Compact shared source plan columns are empty or duplicated")
        end
        slots = @columns_substreams.slots_for(name)
        if slots.empty?
          raise CorruptPartError.new("Compact shared source plan column has no physical slots")
        end
        selected_slots[String.new(name.to_slice)] = slots
        column_shards = @mark_index.mark_count.to_i64 * slots.size.to_i64
        if column_shards > Int32::MAX || shard_count > Int64::MAX - column_shards
          raise CorruptPartError.new("Compact shared source plan shard count exceeds its bound")
        end
        shard_count += column_shards
        next_descriptors = @mark_index.mark_count.to_i64 + column_shards + slots.size.to_i64
        if next_descriptors > Int64::MAX - descriptor_count
          raise CorruptPartError.new("Compact shared source plan descriptor count overflows")
        end
        descriptor_count += next_descriptors
      end
      if shard_count > Int32::MAX
        raise CorruptPartError.new("Compact shared source plan exceeds the in-memory shard bound")
      end
      @budget.preflight_records(descriptor_count + shard_count)
      @budget.reserve_records(descriptor_count)

      ranges = Array({Int64, Int64}).new(shard_count.to_i)
      column_names.each do |name|
        slots = selected_slots[name]
        @mark_index.mark_count.times do |mark|
          slots.each do |slot|
            start = @mark_index.position_at(mark, slot.index)
            finish = if slot.index + 1 < @mark_index.slot_count
                       @mark_index.position_at(mark, slot.index + 1)
                     else
                       @mark_index.position_at(mark + 1, 0)
                     end
            if finish < start
              raise CorruptPartError.new("Compact shared source plan slot has descending coordinates")
            end
            ranges << {start, finish}
          end
        end
      end

      fingerprints = [] of CompressedFrameFingerprint
      shard_bytes = CompressedMarkReader.read_ranges(
        @data_input.data_path,
        @data_input.data_size,
        ranges,
        @budget,
        fingerprints,
        @mark_index.frame_index,
        workspace: workspace,
      )
      unless shard_bytes.size == ranges.size
        raise CorruptPartError.new("Compact shared source plan returned an incomplete shard set")
      end

      windows = Hash(String, CompactPartPhysicalWindow).new(initial_capacity: column_names.size)
      range_index = 0
      column_names.each do |name|
        slots = selected_slots[name]
        granules = Array(CompactPartPhysicalGranule).new(@mark_index.mark_count)
        row_offset = 0_u64
        @mark_index.mark_count.times do |mark|
          rows = @mark_index.row_count_at(mark)
          shards = Array(CompactPartPhysicalShard).new(slots.size)
          slots.each do |slot|
            start, finish = ranges[range_index]
            shards << CompactPartPhysicalShard.from_owned_bytes(
              slot.index,
              slot.stream_name,
              start,
              finish,
              shard_bytes[range_index],
            )
            range_index += 1
          end
          granules << CompactPartPhysicalGranule.from_owned_shards(mark.to_i32, row_offset, rows, shards)
          if rows > UInt64::MAX - row_offset
            raise CorruptPartError.new("Compact shared source plan row offset overflows")
          end
          row_offset += rows
        end
        unless row_offset == @row_count
          raise CorruptPartError.new("Compact shared source plan row grid differs from the part row count")
        end
        windows[String.new(name.to_slice)] = CompactPartPhysicalWindow.from_owned_granules(
          @mode,
          name,
          0,
          0_u64,
          granules,
        )
      end
      {windows, fingerprints}
    end

    # Metadata-only logical byte census for a sorted sparse MRK4 selection.
    # Used to reserve the physical capture workspace before any detached
    # selected shard buffers are allocated.
    def selected_logical_bytes_for(column_name : String, mark_indices : Array(Int32)) : UInt64
      unless @mode.mrk4? && !column_name.empty? && !mark_indices.empty?
        raise UnsupportedFormatError.new("selected Compact byte census requires MRK4 marks")
      end
      if mark_indices.size > @mark_index.mark_count
        raise ArgumentError.new("selected Compact byte census exceeds the mark grid")
      end
      slots = @columns_substreams.slots_for(column_name)
      if slots.empty?
        raise CorruptPartError.new("Compact selected byte census column has no physical slots")
      end
      total = 0_u64
      previous_mark = -1_i32
      mark_indices.each do |mark|
        unless mark > previous_mark && mark < @mark_index.mark_count
          raise ArgumentError.new("selected Compact byte census marks are unordered or outside the grid")
        end
        slots.each do |slot|
          start = @mark_index.position_at(mark, slot.index)
          finish = if slot.index + 1 < @mark_index.slot_count
                     @mark_index.position_at(mark, slot.index + 1)
                   else
                     @mark_index.position_at(mark + 1, 0)
                   end
          if finish < start
            raise CorruptPartError.new("Compact selected byte census span has descending coordinates")
          end
          width = (finish - start).to_u64
          if width > UInt64::MAX - total
            raise CorruptPartError.new("Compact selected byte census overflows UInt64")
          end
          total += width
        end
        previous_mark = mark
      end
      total
    end

    # Reads only the named column's selected absolute MRK4 marks. Mark indices
    # must be strictly increasing so ranges, detached granules, and the
    # returned map retain a stable physical ordinal. Each touched compressed
    # frame is authenticated and decoded once for this selected read.
    def read_selected_window_with_fingerprints(
      column_name : String,
      mark_indices : Array(Int32),
    ) : Tuple(Hash(Int32, CompactPartPhysicalGranule), Array(CompressedFrameFingerprint))
      read_selected_window_with_fingerprints_internal(column_name, mark_indices, nil, false, [] of String)
    end

    # Private root-mark capture route. It may transfer fresh read_ranges
    # outputs into the sparse snapshot, while public calls remain detached.
    protected def read_selected_window_for_capture(
      column_name : String,
      mark_indices : Array(Int32),
      workspace : CompressedBlock::DecodeWorkspace?,
      omit_stream_names : Array(String) = [] of String,
    ) : Tuple(Hash(Int32, CompactPartPhysicalGranule), Array(CompressedFrameFingerprint))
      read_selected_window_with_fingerprints_internal(
        column_name,
        mark_indices,
        workspace,
        true,
        omit_stream_names,
      )
    end

    private def read_selected_window_with_fingerprints_internal(
      column_name : String,
      mark_indices : Array(Int32),
      workspace : CompressedBlock::DecodeWorkspace?,
      take_ownership : Bool,
      omit_stream_names : Array(String),
    ) : Tuple(Hash(Int32, CompactPartPhysicalGranule), Array(CompressedFrameFingerprint))
      unless @mode.mrk4?
        raise UnsupportedFormatError.new("selected Compact source plans require MRK4 marks")
      end
      if column_name.empty? || mark_indices.empty?
        raise ArgumentError.new("Compact selected source window is empty")
      end
      if mark_indices.size > @mark_index.mark_count || mark_indices.size > Int32::MAX
        raise CorruptPartError.new("Compact selected source mark count exceeds its bound")
      end

      previous_mark = -1_i32
      mark_indices.each do |mark|
        unless mark > previous_mark && mark < @mark_index.mark_count
          raise ArgumentError.new("Compact selected source marks are unordered, duplicated, or outside the grid")
        end
        previous_mark = mark
      end

      slots = @columns_substreams.slots_for(column_name)
      if slots.empty?
        raise CorruptPartError.new("Compact selected source column has no physical slots")
      end
      shard_count = mark_indices.size.to_i64 * slots.size.to_i64
      if shard_count > Int32::MAX
        raise CorruptPartError.new("Compact selected source shard count exceeds its bound")
      end
      descriptor_count = mark_indices.size.to_i64 + shard_count + slots.size.to_i64
      if shard_count > Int64::MAX - descriptor_count
        raise CorruptPartError.new("Compact selected source descriptor count overflows")
      end
      @budget.preflight_records(descriptor_count + shard_count)
      @budget.reserve_records(descriptor_count)

      omitted_slot_indexes = [] of Int32
      read_ranges = [] of {Int64, Int64}
      unless omit_stream_names.empty?
        omitted_names = Set(String).new
        omit_stream_names.each do |name|
          if name.empty? || !omitted_names.add?(name)
            raise ArgumentError.new("Compact selected capture has an empty or duplicate omitted stream name")
          end
        end
        found_omitted_names = Set(String).new
        slots.each do |slot|
          if stream_name = slot.stream_name
            if omitted_names.includes?(stream_name)
              found_omitted_names << stream_name
              omitted_slot_indexes << slot.index
            end
          end
        end
        unless found_omitted_names == omitted_names
          raise CorruptPartError.new("Compact selected capture omission differs from its exact physical roster")
        end
      end
      mark_indices.each do |mark|
        slots.each do |slot|
          start = @mark_index.position_at(mark, slot.index)
          finish = if slot.index + 1 < @mark_index.slot_count
                     @mark_index.position_at(mark, slot.index + 1)
                   else
                     @mark_index.position_at(mark + 1, 0)
                   end
          if finish < start
            raise CorruptPartError.new("Compact selected source slot has descending logical coordinates")
          end
          if !omitted_slot_indexes.includes?(slot.index)
            read_ranges << {start, finish}
          end
        end
      end

      fingerprints = [] of CompressedFrameFingerprint
      shard_bytes = if read_ranges.empty?
                      [] of Bytes
                    else
                      CompressedMarkReader.read_ranges(
                        @data_input.data_path,
                        @data_input.data_size,
                        read_ranges,
                        @budget,
                        fingerprints,
                        @mark_index.frame_index,
                        workspace: workspace,
                      )
                    end
      unless shard_bytes.size == read_ranges.size
        raise CorruptPartError.new("Compact selected source window returned an incomplete consumed shard set")
      end

      selected = Hash(Int32, CompactPartPhysicalGranule).new(initial_capacity: mark_indices.size)
      range_index = 0
      mark_indices.each do |mark|
        row_offset = @mark_index.row_offset_at(mark)
        rows = @mark_index.row_count_at(mark)
        shards = Array(CompactPartPhysicalShard).new(slots.size)
        slots.each do |slot|
          start = @mark_index.position_at(mark, slot.index)
          finish = if slot.index + 1 < @mark_index.slot_count
                     @mark_index.position_at(mark, slot.index + 1)
                   else
                     @mark_index.position_at(mark + 1, 0)
                   end
          if finish < start
            raise CorruptPartError.new("Compact selected source slot has descending logical coordinates")
          end
          if omitted_slot_indexes.includes?(slot.index)
            shards << CompactPartPhysicalShard.without_payload(
              slot.index,
              slot.stream_name,
              start,
              finish,
            )
          else
            bytes = shard_bytes[range_index]
            shards << if take_ownership
              CompactPartPhysicalShard.from_owned_bytes(
                slot.index,
                slot.stream_name,
                start,
                finish,
                bytes,
              )
            else
              CompactPartPhysicalShard.new(
                slot.index,
                slot.stream_name,
                start,
                finish,
                bytes,
              )
            end
            range_index += 1
          end
        end
        selected[mark] = if take_ownership
                           CompactPartPhysicalGranule.from_owned_shards(mark, row_offset, rows, shards)
                         else
                           CompactPartPhysicalGranule.new(mark, row_offset, rows, shards)
                         end
      end
      {selected, fingerprints}
    end

    # Reads one admitted ordinary UInt64 mark without constructing detached
    # shard/granule/window copies. The caller supplies the slot index retained
    # during reader admission; this method rebinds it to the retained physical
    # roster, checks the exact selected-mark width, and authenticates only that
    # range through the normal compressed-frame reader.
    def read_uint64_mark(
      column_name : String,
      slot_index : Int32,
      mark_index : Int,
      expected_stream_name : String?,
      scan_image : CompactUInt64ScanImage? = nil,
      retained_mapping : CompactRetainedDataMapping? = nil,
      retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
    ) : Bytes
      budget = scan_image.try(&.transport_budget) || @budget
      start, finish, expected_bytes = validated_uint64_mark_range(
        column_name,
        slot_index,
        mark_index,
        expected_stream_name,
      )

      # Retain the input range and transport output descriptor charges even
      # when the scalar reader does not allocate range or result arrays.
      reserve_uint64_mark_range_records!(budget)
      if image = scan_image
        image.validate_context!(self)
        bytes = CompressedMarkReader.read_range_indexed(
          image.data,
          image.frame_index,
          start,
          finish,
          budget,
        )
        unless bytes.size.to_u64 == expected_bytes
          raise CorruptPartError.new("Compact UInt64 reader returned an invalid selected mark width")
        end
        return bytes
      end
      if mapping = retained_mapping
        unless @mode.mrk4?
          raise UnsupportedFormatError.new("retained Compact pair mapping requires MRK4 marks")
        end
        bytes = CompressedMarkReader.read_retained_range(
          @data_input.data_path,
          @data_input.data_size,
          start,
          finish,
          budget,
          @mark_index.frame_index,
          mapping,
        )
        unless bytes.size.to_u64 == expected_bytes
          raise CorruptPartError.new("Compact UInt64 reader returned an invalid selected mark")
        end
        return bytes
      end

      bytes = CompressedMarkReader.read_single_range(
        @data_input.data_path,
        @data_input.data_size,
        start,
        finish,
        budget,
        retained_mapping_cache: retained_mapping_cache,
      )
      unless bytes.size.to_u64 == expected_bytes
        raise CorruptPartError.new("Compact UInt64 reader returned an invalid selected mark")
      end
      bytes
    end

    # Authenticates one admitted ordinary UInt64 mark directly into a
    # caller-owned, aligned destination. The caller keeps this workspace alive
    # until all callback acknowledgements for the mark have returned.
    def read_uint64_mark_into(
      column_name : String,
      slot_index : Int32,
      mark_index : Int,
      expected_stream_name : String?,
      destination : Bytes,
      workspace : CompressedBlock::DecodeWorkspace,
      scan_image : CompactUInt64ScanImage? = nil,
    ) : Nil
      budget = scan_image.try(&.transport_budget) || @budget
      start, finish, expected_bytes = validated_uint64_mark_range(
        column_name,
        slot_index,
        mark_index,
        expected_stream_name,
      )
      unless destination.size.to_u64 == expected_bytes
        raise CorruptPartError.new("Compact UInt64 destination width differs from its exact row width")
      end

      # Match read_ranges' operation-level accounting: one caller range and
      # one transport range descriptor, plus the same touched frame headers.
      reserve_uint64_mark_range_records!(budget)
      if image = scan_image
        image.validate_context!(self)
        CompressedMarkReader.read_range_into_indexed(
          image.data,
          image.frame_index,
          start,
          finish,
          destination,
          workspace,
          budget,
        )
        return nil
      end
      CompressedMarkReader.read_range_into(
        @data_input.data_path,
        @data_input.data_size,
        start,
        finish,
        destination,
        workspace,
        budget,
      )
      nil
    end

    private def validate_fixed_width_stream_mark_spans!(
      column_name : String,
      slot_index : Int32,
      expected_stream_name : String,
      width : UInt64,
      lane_label : String,
    ) : Nil
      @mark_index.mark_count.times do |mark_index|
        validated_fixed_width_stream_mark_range(
          column_name,
          slot_index,
          mark_index,
          expected_stream_name,
          width,
          lane_label,
        )
      end
      nil
    end

    private def validated_fixed_width_stream_mark_range(
      column_name : String,
      slot_index : Int32,
      mark_index : Int,
      expected_stream_name : String,
      width : UInt64,
      lane_label : String,
    ) : {Int64, Int64, UInt64}
      unless @mode.mrk4?
        raise UnsupportedFormatError.new("Compact #{lane_label} stream selection requires MRK4")
      end
      if width == 0_u64
        raise ArgumentError.new("Compact fixed-width stream width must be positive")
      end
      unless mark_index >= 0 && mark_index < @mark_index.mark_count
        raise ArgumentError.new("Compact #{lane_label} mark selection is outside the grid")
      end
      unless @columns_substreams.slot_matches?(slot_index, column_name, expected_stream_name)
        raise CorruptPartError.new("Compact #{lane_label} slot identity differs from its admitted roster")
      end

      rows = @mark_index.row_count_at(mark_index)
      if rows > UInt64::MAX // width
        raise CorruptPartError.new("Compact #{lane_label} mark width overflows")
      end
      expected_bytes = rows * width
      if expected_bytes > Int32::MAX.to_u64
        raise CorruptPartError.new("Compact #{lane_label} mark exceeds its in-memory bound")
      end
      start = @mark_index.position_at(mark_index, slot_index)
      finish = if slot_index + 1 < @mark_index.slot_count
                 @mark_index.position_at(mark_index, slot_index + 1)
               else
                 @mark_index.position_at(mark_index + 1, 0)
               end
      if finish < start
        raise CorruptPartError.new("Compact #{lane_label} mark has descending coordinates")
      end
      unless (finish - start).to_u64 == expected_bytes
        raise CorruptPartError.new("Compact #{lane_label} mark span differs from its exact row width")
      end
      {start, finish, expected_bytes}
    end

    private def validated_uint64_mark_range(
      column_name : String,
      slot_index : Int32,
      mark_index : Int,
      expected_stream_name : String?,
    ) : {Int64, Int64, UInt64}
      unless mark_index >= 0 && mark_index < @mark_index.mark_count
        raise ArgumentError.new("Compact UInt64 mark selection is outside the grid")
      end
      case @mode
      when CompactMarkFormat::Mrk3
        unless expected_stream_name.nil?
          raise CorruptPartError.new("Compact MRK3 UInt64 callback cannot have a name")
        end
      when CompactMarkFormat::Mrk4
        unless expected_stream_name
          raise CorruptPartError.new("Compact MRK4 UInt64 callback has no expected name")
        end
      end
      unless @columns_substreams.slot_matches?(slot_index, column_name, expected_stream_name)
        raise CorruptPartError.new("Compact UInt64 slot identity differs from its admitted roster")
      end

      rows = @mark_index.row_count_at(mark_index)
      if rows > UInt64::MAX // sizeof(UInt64).to_u64
        raise CorruptPartError.new("Compact UInt64 mark width overflows")
      end
      expected_bytes = rows * sizeof(UInt64).to_u64
      if expected_bytes > Int32::MAX.to_u64
        raise CorruptPartError.new("Compact UInt64 mark exceeds its in-memory bound")
      end
      start = @mark_index.position_at(mark_index, slot_index)
      finish = if slot_index + 1 < @mark_index.slot_count
                 @mark_index.position_at(mark_index, slot_index + 1)
               else
                 @mark_index.position_at(mark_index + 1, 0)
               end
      if finish < start
        raise CorruptPartError.new("Compact UInt64 mark has descending coordinates")
      end
      unless (finish - start).to_u64 == expected_bytes
        raise CorruptPartError.new("Compact UInt64 mark span differs from its exact row width")
      end
      {start, finish, expected_bytes}
    end

    private def reserve_uint64_mark_range_records!(budget : CompressedStreamBudget = @budget) : Nil
      budget.preflight_records(2_i64)
      budget.reserve_records(1_i64)
      nil
    end

    private def raise_invalid_mrk3_site! : Nil
      raise CorruptPartError.new("Compact MRK3 prepared site is not bound to its selected root mark slot")
    end

    private def grid_contains_interval?(slot_index : Int, start : Int64, finish : Int64) : Bool
      return false if start < 0 || finish < start
      @mark_index.mark_count.times do |mark|
        saved_start = @mark_index.position_at(mark, slot_index)
        saved_finish = if slot_index + 1 < @mark_index.slot_count
                         @mark_index.position_at(mark, slot_index + 1)
                       else
                         @mark_index.position_at(mark + 1, 0)
                       end
        return true if saved_start == start && saved_finish == finish
      end
      false
    end

    private def checked_add(left : UInt64, right : UInt64) : UInt64
      if right > UInt64::MAX - left
        raise CorruptPartError.new("Compact physical context workspace estimate overflows UInt64")
      end
      left + right
    end
  end
end
