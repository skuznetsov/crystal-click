module CrystalClick
  # :nodoc:
  # Part-local mark coordinates carried by the grouped nullable-pair plan.
  struct CompactNullablePairMarkSelection
    getter mark_index : Int32
    getter part_row_offset : UInt64
    getter row_count : UInt64

    def initialize(@mark_index : Int32, @part_row_offset : UInt64, @row_count : UInt64)
    end
  end

  # :nodoc:
  # One decoded mark retained by the nullable-pair worker until the group's
  # last callback is acknowledged. The enclosing group result retains the key
  # slab workspace; this value retains the independent nullable owner.
  struct CompactNullablePairScanMark
    getter mark_index : Int32
    getter mark_start : UInt64
    getter row_count : UInt64
    getter key_values : Slice(UInt64)
    getter nullable_values : CompactArrayNullableUInt64Mark

    def initialize(
      @mark_index : Int32,
      @mark_start : UInt64,
      @row_count : UInt64,
      @key_values : Slice(UInt64),
      @nullable_values : CompactArrayNullableUInt64Mark,
    )
    end
  end

  # :nodoc:
  # A bounded worker handoff. The shared workspace keeps every key slice valid
  # until the caller has delivered the group's final public batch and ACKed.
  struct CompactNullablePairGroupResult
    getter marks : Array(CompactNullablePairScanMark)
    getter workspace : CompactUInt64ScanWorkspace
    getter error : Exception?

    def initialize(
      @marks : Array(CompactNullablePairScanMark),
      @workspace : CompactUInt64ScanWorkspace,
      @error : Exception?,
    )
    end
  end

  # :nodoc:
  # Part-wide maxima are computed once before candidate group widths are
  # evaluated. This keeps dense-grid admission linear in the part's marks.
  struct CompactNullablePairGroupWorkspaceBounds
    getter positive_mark_count : Int32
    getter part_shared_retained_bytes : UInt64
    getter max_mark_rows : UInt64
    getter decoder_bytes : UInt64
    getter max_mark_retained_bytes : UInt64
    getter semantic_mark_limit : UInt64

    def initialize(
      @positive_mark_count : Int32,
      @part_shared_retained_bytes : UInt64,
      @max_mark_rows : UInt64,
      @decoder_bytes : UInt64,
      @max_mark_retained_bytes : UInt64,
      @semantic_mark_limit : UInt64,
    )
    end
  end

  # :nodoc:
  # Per-mark output estimates used by the nullable-pair admission and decode
  # paths. Legacy graph and adapter estimates remain semantic cap checks;
  # nested output is the typed owner charged to the grouped live workspace.
  struct CompactNullablePairMarkOutputWorkspaceBounds
    getter nested_output_bytes : UInt64
    getter legacy_logical_bytes : UInt64
    getter carrier_bytes : UInt64

    def initialize(
      @nested_output_bytes : UInt64,
      @legacy_logical_bytes : UInt64,
      @carrier_bytes : UInt64,
    )
    end
  end

  class CompactPartTable
    # :nodoc:
    # Exact internal parallel profile: one ordinary UInt64 and one ordinary
    # MRK4 Array(Nullable(UInt64)) reader sharing their admitted physical grid.
    def parallel_nullable_pair_scan_context : CompactPartPhysicalContext?
      {% if IO::ByteFormat::SystemEndian == IO::ByteFormat::LittleEndian %}
        return nil unless nullable_pair_reader_indexes
        @array_nullable_uint64_pair_scan_context
      {% else %}
        nil
      {% end %}
    end

    protected def nullable_pair_snapshot_storage_bytes : UInt64
      context = parallel_nullable_pair_scan_context ||
                raise(UnsupportedFormatError.new("Compact part is outside the exact nullable-pair snapshot profile"))
      CompactNullablePairSnapshotImage.storage_bytes(context.data_size)
    end

    protected def capture_nullable_pair_snapshot : CompactNullablePairSnapshotImage
      context = parallel_nullable_pair_scan_context ||
                raise(UnsupportedFormatError.new("Compact part is outside the exact nullable-pair snapshot profile"))
      charges = @nullable_pair_scan_admission_charges ||
                raise(CorruptPartError.new("Compact nullable-pair snapshot lacks its admission charges"))
      indexes = nullable_pair_reader_indexes ||
                raise(CorruptPartError.new("Compact nullable-pair snapshot lost its reader binding"))
      nullable_column_name_bytes = @readers[indexes[1]][0].bytesize.to_i32
      CompactNullablePairSnapshotImage.capture(context, charges, nullable_column_name_bytes)
    end

    # :nodoc:
    # Retained selected readers and table-owned metadata shared by all workers
    # for this part. Repeated shared-context estimates are intentional and
    # conservative; overflow saturates so the dispatcher chooses serial work.
    def parallel_nullable_pair_shared_retained_bytes : UInt64
      return UInt64::MAX unless nullable_pair_reader_indexes
      batch_column_types = @batch_column_types || return UInt64::MAX
      total = instance_sizeof(CompactPartTable).to_u64
      @readers.each do |entry|
        total = nullable_pair_bound_add(total, entry[3].retained_workspace_bytes)
      end
      total = nullable_pair_bound_add(total, nullable_pair_string_bytes(@part_path))
      total = nullable_pair_bound_add(total, nullable_pair_string_bytes(@emit_part_name))
      total = nullable_pair_bound_add(total, nullable_pair_string_bytes(@emit_part_path))
      total = nullable_pair_bound_add(total, instance_sizeof(CompressedStreamBudget).to_u64)
      total = nullable_pair_bound_add(total, array_storage_bytes(@columns.size, instance_sizeof(String).to_u64))
      @columns.each { |name| total = nullable_pair_bound_add(total, nullable_pair_string_bytes(name)) }
      total = nullable_pair_bound_add(total, array_storage_bytes(batch_column_types.size, instance_sizeof(String).to_u64))
      total = nullable_pair_bound_add(total, array_storage_bytes(@column_types.size, sizeof(Tuple(String, String)).to_u64))
      @column_types.each do |column, type|
        total = nullable_pair_bound_add(total, nullable_pair_string_bytes(column))
        total = nullable_pair_bound_add(total, nullable_pair_string_bytes(type))
      end
      total = nullable_pair_bound_add(total, array_storage_bytes(@column_sources.size, sizeof(Tuple(String, String, String)).to_u64))
      @column_sources.each do |column, source, type|
        total = nullable_pair_bound_add(total, nullable_pair_string_bytes(column))
        total = nullable_pair_bound_add(total, nullable_pair_string_bytes(source))
        total = nullable_pair_bound_add(total, nullable_pair_string_bytes(type))
      end
      total = nullable_pair_bound_add(total, array_storage_bytes(@readers.size, sizeof(SelectedReader).to_u64))
      @readers.each do |column, source_type, type, _reader|
        total = nullable_pair_bound_add(total, nullable_pair_string_bytes(column))
        total = nullable_pair_bound_add(total, nullable_pair_string_bytes(source_type))
        total = nullable_pair_bound_add(total, nullable_pair_type_workspace_bytes(type))
      end
      total = nullable_pair_bound_add(total, array_storage_bytes(@direct_uint64_readers.size, sizeof(Bool).to_u64))
      total = nullable_pair_bound_add(total, array_storage_bytes(@column_reader_slots.size, sizeof(Tuple(Symbol, Int32)).to_u64))
      total = nullable_pair_bound_add(total, array_storage_bytes(@mark_row_counts.size, sizeof(UInt64).to_u64))
      total = nullable_pair_bound_add(total, array_storage_bytes(@json_readers.size, instance_sizeof(CompactJsonColumnAdapter).to_u64))
      total = nullable_pair_bound_add(total, array_storage_bytes(@json_uint32_path_readers.size, instance_sizeof(CompactJsonUInt32PathReader).to_u64))
    rescue ex : Error
      UInt64::MAX
    end

    # :nodoc:
    # Conservative peak for one bounded group handoff. The slab is charged at
    # the part's maximum possible group width so a worker can reuse a larger
    # earlier group allocation without exceeding the estimate. Each nullable
    # mark owner and payload slot is charged until the group's final ACK.
    def parallel_nullable_pair_group_worker_peak_bytes(
      group_width : Int,
      bounds : CompactNullablePairGroupWorkspaceBounds,
    ) : UInt64
      return UInt64::MAX if group_width < 1 || bounds.max_mark_rows == 0_u64
      slab_bytes = nullable_pair_bound_multiply(bounds.max_mark_rows, group_width.to_u64)
      slab_bytes = nullable_pair_bound_multiply(slab_bytes, sizeof(UInt64).to_u64)
      decode_bytes = nullable_pair_bound_multiply(bounds.decoder_bytes, 2_u64)
      retained_owner_bytes = nullable_pair_bound_multiply(bounds.max_mark_retained_bytes, group_width.to_u64)
      peak = nullable_pair_bound_add(instance_sizeof(CompactUInt64ScanWorkspace).to_u64,
        instance_sizeof(CompressedBlock::DecodeWorkspace).to_u64)
      peak = nullable_pair_bound_add(peak, slab_bytes)
      peak = nullable_pair_bound_add(peak, decode_bytes)
      peak = nullable_pair_bound_add(peak, retained_owner_bytes)
      peak = nullable_pair_bound_add(peak, instance_sizeof(Array(CompactNullablePairScanMark)).to_u64)
      peak = nullable_pair_bound_add(peak,
        nullable_pair_bound_multiply(group_width.to_u64, sizeof(CompactNullablePairScanMark).to_u64))
      peak = nullable_pair_bound_add(peak, sizeof(CompactNullablePairGroupResult).to_u64)
      peak
    rescue ex : Error
      UInt64::MAX
    end

    # :nodoc:
    # One part-wide census used to bound all candidate group widths. The
    # complete frame-index maximum and mark loop run once per part.
    def parallel_nullable_pair_group_scan_bounds : CompactNullablePairGroupWorkspaceBounds?
      context = parallel_nullable_pair_scan_context || return nil
      indexes = nullable_pair_reader_indexes || return nil
      nullable_reader = @readers[indexes[1]][3].as(CompactBinaryBulkColumnReader)
      nullable_slot_indexes = nullable_reader.nullable_uint64_array_mark_slot_indexes || return nil
      array_type = @readers[indexes[1]][2]
      positive_mark_count = 0_i32
      max_mark_rows = 0_u64
      max_mark_retained_bytes = 0_u64
      max_mark_semantic_owner_bytes = 0_u64
      part_shared_retained_bytes = parallel_nullable_pair_shared_retained_bytes
      return nil if part_shared_retained_bytes == UInt64::MAX
      @mark_row_counts.each_with_index do |rows, mark_index|
        next if rows == 0_u64
        positive_mark_count += 1
        max_mark_rows = rows if rows > max_mark_rows
        bounds = context.nullable_uint64_array_mark_bounds(
          @readers[indexes[1]][0],
          mark_index,
          rows,
          nullable_slot_indexes,
        ) || return nil
        nullable_workspace = nullable_reader.parallel_nullable_uint64_mark_workspace_bytes(bounds[0]) ||
                             return nil
        mark_output_bounds = nullable_pair_mark_output_workspace_bytes(array_type, rows, bounds[1]) || return nil
        retained = nullable_pair_bound_add(nullable_workspace, mark_output_bounds.nested_output_bytes)
        max_mark_retained_bytes = retained if retained > max_mark_retained_bytes
        semantic_owner = nullable_pair_bound_add(nullable_workspace, mark_output_bounds.legacy_logical_bytes)
        max_output_owner = mark_output_bounds.nested_output_bytes > mark_output_bounds.carrier_bytes ? mark_output_bounds.nested_output_bytes : mark_output_bounds.carrier_bytes
        semantic_owner = nullable_pair_bound_add(semantic_owner, max_output_owner)
        max_mark_semantic_owner_bytes = semantic_owner if semantic_owner > max_mark_semantic_owner_bytes
      end
      decoder_bytes = context.maximum_indexed_decode_workspace_bytes
      semantic_fixed_bytes = nullable_pair_bound_add(
        part_shared_retained_bytes,
        instance_sizeof(CompactUInt64ScanWorkspace).to_u64,
      )
      semantic_fixed_bytes = nullable_pair_bound_add(
        semantic_fixed_bytes,
        instance_sizeof(CompressedBlock::DecodeWorkspace).to_u64,
      )
      semantic_fixed_bytes = nullable_pair_bound_add(
        semantic_fixed_bytes,
        nullable_pair_bound_multiply(max_mark_rows, sizeof(UInt64).to_u64),
      )
      semantic_fixed_bytes = nullable_pair_bound_add(
        semantic_fixed_bytes,
        nullable_pair_bound_multiply(decoder_bytes, 2_u64),
      )
      mark_cap = WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
      # The one-mark per-worker slab was historically a selected-mark
      # high-water. Use the part maximum once at admission and fall back before
      # dispatch if that conservative horizon leaves no semantic mark budget.
      return nil if semantic_fixed_bytes >= mark_cap
      semantic_mark_limit = mark_cap - semantic_fixed_bytes
      return nil if max_mark_semantic_owner_bytes > semantic_mark_limit
      CompactNullablePairGroupWorkspaceBounds.new(
        positive_mark_count,
        part_shared_retained_bytes,
        max_mark_rows,
        decoder_bytes,
        max_mark_retained_bytes,
        semantic_mark_limit,
      )
    rescue ex : Error
      nil
    end

    # :nodoc:
    # One public batch is assembled on the caller thread at a time; nullable
    # view backing is included separately from the conservative legacy sidecar bound.
    def parallel_nullable_pair_callback_batch_workspace_bytes : UInt64
      bytes = parallel_batch_workspace_upper_bound
      bytes = nullable_pair_bound_add(bytes, instance_sizeof(Hash(String, CompactArrayNullableUInt64View)).to_u64)
      bytes = nullable_pair_bound_add(bytes, parallel_hash_backing_workspace_upper_bound(
        1_u64,
        sizeof(Hash::Entry(String, CompactArrayNullableUInt64View)).to_u64,
      ))
      bytes = nullable_pair_bound_add(bytes,
        array_storage_bytes(@readers.size, sizeof(CompactBinaryMarkCarrier).to_u64))
      nullable_pair_bound_add(bytes,
        array_storage_bytes(@json_readers.size, sizeof(CompactJsonColumnMark).to_u64))
    rescue ex : Error
      UInt64::MAX
    end

    # :nodoc:
    # Ordered MRK4 exact UInt64 + nullable UInt64 pair route. The supplied
    # workspace and image remain caller-owned; no normalized lane owner is
    # recycled while a callback batch can still retain its view.
    def scan_parallel_nullable_pair_mark_indices(
      marks : Array(CompactNullablePairMarkSelection),
      batch_rows : Int,
      workspace : CompactUInt64ScanWorkspace,
      scan_image : CompactUInt64ScanImage,
      shared_bytes : UInt64,
      semantic_mark_limit : UInt64,
      max_decode_bytes : UInt64,
      & : CompactNullablePairScanMark -> Nil
    ) : Nil
      validate_batch_rows(batch_rows)
      context = parallel_nullable_pair_scan_context ||
                raise(UnsupportedFormatError.new("Compact table is outside the exact nullable-pair scan profile"))
      indexes = nullable_pair_reader_indexes ||
                raise(CorruptPartError.new("Compact nullable-pair table lost its selected readers"))
      scan_image.validate_context!(context)
      unless scan_image.belongs_to_budget?(@transport_budget)
        raise(CorruptPartError.new("Compact nullable-pair image has a different transport budget"))
      end
      previous = -1_i32
      group_rows = 0_u64
      expected_row_offset = 0_u64
      marks.each do |mark|
        unless mark.mark_index > previous && mark.mark_index < @mark_row_counts.size &&
               mark.row_count > 0_u64 && @mark_row_counts[mark.mark_index] == mark.row_count
          raise BoundsError.new("parallel Compact nullable-pair marks are unordered or outside the grid")
        end
        if previous >= 0_i32 && mark.part_row_offset != expected_row_offset
          raise BoundsError.new("parallel Compact nullable-pair marks are not row-contiguous")
        end
        group_rows = nullable_pair_bound_add(group_rows, mark.row_count)
        if group_rows == UInt64::MAX || group_rows > Int32::MAX.to_u64
          raise CorruptPartError.new("Compact nullable-pair group key slab exceeds its in-memory bound")
        end
        previous = mark.mark_index
        expected_row_offset = nullable_pair_bound_add(mark.part_row_offset, mark.row_count)
        raise CorruptPartError.new("Compact nullable-pair mark row offset overflows") if expected_row_offset == UInt64::MAX
      end
      raise BoundsError.new("parallel Compact nullable-pair mark list is empty") if marks.empty?
      required_slab_bytes = nullable_pair_bound_multiply(group_rows, sizeof(UInt64).to_u64)
      if required_slab_bytes > workspace.retained_slab_bytes
        workspace.prepare_capacity!(group_rows)
      end

      uint64_reader = @readers[indexes[0]][3].as(CompactBinaryBulkColumnReader)
      nullable_reader = @readers[indexes[1]][3].as(CompactBinaryBulkColumnReader)
      nullable_slot_indexes = nullable_reader.nullable_uint64_array_mark_slot_indexes ||
                              raise(CorruptPartError.new("Compact nullable-array reader lost its admitted mark slots"))
      slab_row_offset = 0_u64
      retained_owner_bytes = 0_u64
      group_payload_bytes = nullable_pair_bound_add(
        instance_sizeof(Array(CompactNullablePairScanMark)).to_u64,
        nullable_pair_bound_multiply(marks.size.to_u64, sizeof(CompactNullablePairScanMark).to_u64),
      )
      mark_cap = WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
      marks.each do |selection|
        mark_index = selection.mark_index
        rows = selection.row_count
        mark_start = selection.part_row_offset

        physical_bounds = context.nullable_uint64_array_mark_bounds(
          @readers[indexes[1]][0],
          mark_index,
          rows,
          nullable_slot_indexes,
        ) || raise(CorruptPartError.new("Compact nullable-array mark lengths differ from the admitted exact profile"))
        nullable_workspace = nullable_reader.parallel_nullable_uint64_mark_workspace_bytes(physical_bounds[0]) ||
                             raise(CorruptPartError.new("Compact nullable-array mark workspace is not bounded"))
        mark_output_bounds = nullable_pair_mark_output_workspace_bytes(
          @readers[indexes[1]][2],
          rows,
          physical_bounds[1],
        ) || raise(CorruptPartError.new("Compact nullable-array mark output is not bounded"))
        mark_output_workspace = mark_output_bounds.nested_output_bytes
        slab_bytes = workspace.retained_slab_bytes
        fixed_bytes = nullable_pair_bound_add(shared_bytes, workspace.retained_header_bytes)
        fixed_bytes = nullable_pair_bound_add(fixed_bytes, slab_bytes)
        fixed_bytes = nullable_pair_bound_add(fixed_bytes, max_decode_bytes)
        fixed_bytes = nullable_pair_bound_add(fixed_bytes, group_payload_bytes)
        fixed_bytes = nullable_pair_bound_add(fixed_bytes, retained_owner_bytes)
        if fixed_bytes >= mark_cap
          raise CorruptPartError.new("Compact nullable-pair worker exceeds aggregate materialization limit")
        end
        physical_mark_limit = mark_cap - fixed_bytes
        current_owner_bytes = nullable_pair_bound_add(nullable_workspace, mark_output_workspace)
        if current_owner_bytes > physical_mark_limit
          raise CorruptPartError.new("Compact nullable-pair selected mark exceeds aggregate materialization limit")
        end

        # One group slab retains every decoded key lane until the final group
        # acknowledgement. Each mark writes to its disjoint planned range.
        values = workspace.values_for_group_mark(rows, slab_row_offset)
        slab_row_offset = nullable_pair_bound_add(slab_row_offset, rows)
        raise CorruptPartError.new("Compact nullable-pair group slab offset overflows") if slab_row_offset == UInt64::MAX
        destination = Bytes.new(
          values.to_unsafe.unsafe_as(Pointer(UInt8)),
          values.size * sizeof(UInt64),
        )
        # The guarded source stamp is checked once before either decoder for
        # this mark. Indexed decoders still authenticate every touched frame.
        scan_image.validate_unchanged_source!
        uint64_reader.read_ordinary_uint64_mark_into(
          mark_index,
          destination,
          workspace.transport_workspace,
          scan_image,
        )

        # Preserve each mark's original virtual BinaryValue and adapter cap.
        # Group-held physical owners are accounted separately and do not charge
        # hypothetical legacy owners from earlier marks in this group.
        charge = ObjectValuesMaterializationBudget.new(logical_limit: semantic_mark_limit)
        begin
          charge.reserve_binary_values_base(rows, 0_u64)
        rescue ex : BoundsError
          raise CorruptPartError.new("Compact nullable-pair selected mark exceeds aggregate materialization limit")
        end
        peak_workspace = 0_u64
        workspace_observer = ->(current : UInt64) do
          if current > nullable_workspace
            raise CorruptPartError.new("Compact nullable-array workspace exceeds its preflight")
          end
          begin
            charge.ensure_workspace(current)
          rescue ex : BoundsError
            raise CorruptPartError.new("Compact nullable-pair selected mark exceeds aggregate materialization limit")
          end
          peak_workspace = current if current > peak_workspace
          nil
        end
        legacy_owner_charge = ->(elements : UInt64, present : UInt64) do
          begin
            charge.charge_binary_array_nullable_uint64_mark(
              @readers[indexes[1]][2], rows, elements, present, peak_workspace,
            )
          rescue ex : BoundsError
            raise CorruptPartError.new("Compact nullable-pair selected mark exceeds aggregate materialization limit")
          end
          nil
        end
        typed_output_preflight = ->(output_bytes : UInt64) do
          if output_bytes > mark_output_workspace
            raise CorruptPartError.new("Compact nullable-array output exceeds its preflight")
          end
          begin
            charge.ensure_workspace(nullable_pair_bound_add(peak_workspace, output_bytes))
          rescue ex : BoundsError
            raise CorruptPartError.new("Compact nullable-pair selected mark exceeds aggregate materialization limit")
          end
          nil
        end
        nullable_mark = nullable_reader.read_array_nullable_uint64_typed_mark(
          mark_index,
          workspace_observer,
          legacy_owner_charge,
          typed_output_preflight,
          scan_image: scan_image,
          decode_workspace: workspace.transport_workspace,
        )
        legacy_owner_bytes = nullable_pair_bound_add(charge.retained_logical_bytes, peak_workspace)
        legacy_owner_bytes = nullable_pair_bound_add(legacy_owner_bytes, nullable_mark.carrier_estimate_bytes)
        if legacy_owner_bytes > semantic_mark_limit
          raise CorruptPartError.new("Compact nullable-pair selected mark exceeds aggregate materialization limit")
        end
        owner_bytes = nullable_pair_bound_add(peak_workspace, mark_output_workspace)
        if owner_bytes > physical_mark_limit
          raise CorruptPartError.new("Compact nullable-pair selected mark exceeds aggregate materialization limit")
        end
        retained_owner_bytes = nullable_pair_bound_add(retained_owner_bytes, owner_bytes)
        if retained_owner_bytes == UInt64::MAX
          raise CorruptPartError.new("Compact nullable-pair group owner estimate overflows")
        end

        yield CompactNullablePairScanMark.new(mark_index.to_i32, mark_start, rows, values, nullable_mark)
      end
      unless slab_row_offset == group_rows
        raise CorruptPartError.new("Compact nullable-pair worker did not cover its selected mark grid")
      end
      nil
    end

    # :nodoc:
    # Recreate the original public batch boundaries on the caller thread from
    # one retained mark payload. No batch collection is built for the group.
    def emit_parallel_nullable_pair_mark_batches(
      mark : CompactNullablePairScanMark,
      batch_rows : Int,
      & : WidePartTableBatch -> Nil
    ) : Nil
      validate_batch_rows(batch_rows)
      indexes = nullable_pair_reader_indexes ||
                raise(CorruptPartError.new("Compact nullable-pair table lost its selected readers"))
      unless mark.row_count == mark.nullable_values.row_count.to_u64 && mark.row_count == mark.key_values.size.to_u64
        raise CorruptPartError.new("Compact nullable-pair retained mark payload differs from its selected rows")
      end

      cursor = 0_u64
      while cursor < mark.row_count
        slice_rows = (mark.row_count - cursor) < batch_rows.to_u64 ? (mark.row_count - cursor) : batch_rows.to_u64
        emit_compact_nullable_pair_batch(
          mark.mark_index,
          mark.mark_start,
          cursor,
          slice_rows,
          indexes[0],
          mark.key_values,
          indexes[1],
          mark.nullable_values,
        ) { |batch| yield batch }
        cursor += slice_rows
      end
      nil
    end

    private def nullable_pair_reader_indexes : {Int32, Int32}?
      @nullable_pair_reader_indexes
    end

    private def compute_nullable_pair_reader_indexes : {Int32, Int32}?
      return nil unless @part_count == 1 && @columns.size == 2 && @readers.size == 2
      return nil unless @emit_part_path == @part_path && @direct_uint64_readers.size == 2
      return nil unless @column_reader_slots.size == 2
      return nil unless @column_reader_slots.each_with_index.all? { |slot, index| slot[0] == :binary && slot[1] == index }

      context = @array_nullable_uint64_pair_scan_context
      return nil unless context && context.mode.mrk4? && context.data_path == File.join(@part_path, "data.bin")

      key_index = nil.as(Int32?)
      nullable_index = nil.as(Int32?)
      @readers.each_with_index do |entry, index|
        column, source_type, type, reader = entry
        if @direct_uint64_readers[index] && source_type == "UInt64" && type.name == "UInt64" &&
           reader.is_a?(CompactBinaryBulkColumnReader)
          key_index = index.to_i32
        elsif !@direct_uint64_readers[index] && source_type == "Array(Nullable(UInt64))" &&
              type.name == "Array(Nullable(UInt64))" && reader.is_a?(CompactBinaryBulkColumnReader) &&
              reader.array_nullable_uint64_mark_direct?
          nullable_index = index.to_i32
        else
          return nil
        end
        return nil if column.empty?
      end
      return nil unless key_index && nullable_index
      return nil if key_index == nullable_index
      {key_index.not_nil!, nullable_index.not_nil!}
    end

    # Metadata-only all-present reservation. A failure, including node or
    # element ceilings, makes the pair profile inadmissible before dispatch;
    # the serial decoder remains responsible for reporting selected data.
    private def nullable_pair_mark_output_workspace_bytes(
      type : BinaryDataType,
      rows : UInt64,
      elements : UInt64,
    ) : CompactNullablePairMarkOutputWorkspaceBounds?
      return nil if rows == 0_u64 || rows > WidePartTable::MAX_MARK_ROWS.to_u64
      budget = ObjectValuesMaterializationBudget.new(
        logical_limit: WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64,
      )
      begin
        budget.reserve_binary_values_base(rows)
        budget.charge_binary_array_nullable_uint64_mark(type, rows, elements, elements)
      rescue ex : BoundsError
        return nil
      end
      slices = nullable_pair_bound_add(rows, WidePartTable::MAX_BATCH_ROWS.to_u64 - 1_u64)
      return nil if slices == UInt64::MAX
      slices //= WidePartTable::MAX_BATCH_ROWS.to_u64
      carrier = BinaryValueTypedBatchAdapter.estimated_array_nullable_uint64_materialization_bytes(
        rows,
        elements,
        elements,
        slices,
      ) || return nil
      nested = CompactArrayNullableUInt64Mark.nested_output_workspace_bytes(rows, elements)
      total = nullable_pair_bound_add(budget.retained_logical_bytes, nested)
      total = nullable_pair_bound_add(total, carrier)
      return nil if total == UInt64::MAX || total > WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
      CompactNullablePairMarkOutputWorkspaceBounds.new(
        nested,
        budget.retained_logical_bytes,
        carrier,
      )
    end

    private def nullable_pair_type_workspace_bytes(type : BinaryDataType) : UInt64
      # Exact admitted descriptors are shallow: the nullable array has three
      # immutable descriptor nodes; UInt64 has one. Count each descriptor's
      # child/field-name array headers and child pointers as well.
      name = type.name
      node_count = name == "Array(Nullable(UInt64))" ? 3_u64 : 1_u64
      child_count = node_count == 3_u64 ? 2_u64 : 0_u64
      bytes = nullable_pair_bound_multiply(node_count, instance_sizeof(BinaryDataType).to_u64)
      bytes = nullable_pair_bound_add(bytes,
        nullable_pair_bound_multiply(node_count * 2_u64, instance_sizeof(Array(UInt8)).to_u64))
      bytes = nullable_pair_bound_add(bytes,
        nullable_pair_bound_multiply(child_count, sizeof(Pointer(BinaryDataType)).to_u64))
      nullable_pair_bound_add(bytes, nullable_pair_string_bytes(name))
    end

    private def nullable_pair_string_bytes(value : String) : UInt64
      nullable_pair_bound_add(
        instance_sizeof(String).to_u64,
        nullable_pair_bound_add(value.bytesize.to_u64, 1_u64),
      )
    end

    private def array_storage_bytes(count : Int, element_bytes : UInt64) : UInt64
      bytes = nullable_pair_bound_multiply(count.to_u64, element_bytes)
      nullable_pair_bound_add(instance_sizeof(Array(UInt8)).to_u64, bytes)
    end

    private def nullable_pair_bound_add(left : UInt64, right : UInt64) : UInt64
      return UInt64::MAX if right > UInt64::MAX - left
      left + right
    end

    private def nullable_pair_bound_multiply(left : UInt64, right : UInt64) : UInt64
      return UInt64::MAX if left > 0_u64 && right > UInt64::MAX // left
      left * right
    end
  end
end
