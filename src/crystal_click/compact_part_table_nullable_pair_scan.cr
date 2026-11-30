module CrystalClick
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

    # :nodoc:
    # Retained selected readers and table-owned metadata shared by all workers
    # for this part. Repeated shared-context estimates are intentional and
    # conservative; overflow saturates so the dispatcher chooses serial work.
    def parallel_nullable_pair_shared_retained_bytes : UInt64
      return UInt64::MAX unless nullable_pair_reader_indexes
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
    # Conservative per-worker peak across a fresh workspace scoped to one
    # part. The dispatcher multiplies this by active workers and adds shared
    # retained owners. Invalid metadata bounds and overflow saturate to signal
    # an ordinary serial fallback.
    def parallel_nullable_pair_worker_peak_bytes : UInt64
      context = parallel_nullable_pair_scan_context || return UInt64::MAX
      indexes = nullable_pair_reader_indexes || return UInt64::MAX
      nullable_reader = @readers[indexes[1]][3].as(CompactBinaryBulkColumnReader)
      nullable_slot_indexes = nullable_reader.nullable_uint64_array_mark_slot_indexes || return UInt64::MAX
      max_rows = 0_u64
      max_mark_output = 0_u64
      @mark_row_counts.each_with_index do |rows, mark_index|
        max_rows = rows if rows > max_rows
        bounds = context.nullable_uint64_array_mark_bounds(
          @readers[indexes[1]][0],
          mark_index,
          rows,
          nullable_slot_indexes,
        ) ||
                 return UInt64::MAX
        normalization = nullable_reader.parallel_nullable_uint64_mark_workspace_bytes(bounds[0]) ||
                        return UInt64::MAX
        output = nullable_pair_mark_output_workspace_bytes(@readers[indexes[1]][2], rows, bounds[1]) ||
                 return UInt64::MAX
        mark_bytes = nullable_pair_bound_add(normalization, output)
        return UInt64::MAX if mark_bytes == UInt64::MAX
        max_mark_output = mark_bytes if mark_bytes > max_mark_output
      end

      workspace = nullable_pair_bound_add(
        instance_sizeof(CompactUInt64ScanWorkspace).to_u64,
        instance_sizeof(CompressedBlock::DecodeWorkspace).to_u64,
      )
      workspace = nullable_pair_bound_add(workspace,
        nullable_pair_bound_multiply(max_rows, sizeof(UInt64).to_u64))
      decode = context.maximum_indexed_decode_workspace_bytes
      workspace = nullable_pair_bound_add(workspace, nullable_pair_bound_multiply(decode, 2_u64))
      workspace = nullable_pair_bound_add(workspace, max_mark_output)
      workspace = nullable_pair_bound_add(workspace, direct_mark_workspace_bytes)
      workspace = nullable_pair_bound_add(workspace, parallel_batch_workspace_upper_bound)
      # The nullable view lives in a lazy hash outside the eager batch sidecar.
      workspace = nullable_pair_bound_add(workspace,
        instance_sizeof(Hash(String, CompactArrayNullableUInt64View)).to_u64)
      workspace = nullable_pair_bound_add(workspace, parallel_hash_backing_workspace_upper_bound(
        1_u64,
        sizeof(Hash::Entry(String, CompactArrayNullableUInt64View)).to_u64,
      ))
      workspace = nullable_pair_bound_add(workspace, instance_sizeof(Array(CompactJsonColumnMark)).to_u64)
      workspace
    rescue ex : Error
      UInt64::MAX
    end

    # :nodoc:
    # Ordered MRK4 exact UInt64 + nullable UInt64 pair route. The supplied
    # workspace and image remain caller-owned; no normalized lane owner is
    # recycled while a callback batch can still retain its view.
    def scan_parallel_nullable_pair_mark_indices(
      marks : Array(Int32),
      batch_rows : Int,
      workspace : CompactUInt64ScanWorkspace,
      scan_image : CompactUInt64ScanImage,
      & : WidePartTableBatch -> Nil
    ) : Nil
      validate_batch_rows(batch_rows)
      context = parallel_nullable_pair_scan_context ||
                raise(UnsupportedFormatError.new("Compact table is outside the exact nullable-pair scan profile"))
      indexes = nullable_pair_reader_indexes ||
                raise(CorruptPartError.new("Compact nullable-pair table lost its selected readers"))
      scan_image.validate_context!(context)
      unless scan_image.transport_budget.same?(@transport_budget)
        raise(CorruptPartError.new("Compact nullable-pair image has a different transport budget"))
      end
      previous = -1_i32
      marks.each do |mark|
        unless mark > previous && mark < @mark_row_counts.size
          raise BoundsError.new("parallel Compact nullable-pair marks are unordered or outside the grid")
        end
        previous = mark
      end
      raise BoundsError.new("parallel Compact nullable-pair mark list is empty") if marks.empty?

      uint64_reader = @readers[indexes[0]][3].as(CompactBinaryBulkColumnReader)
      nullable_reader = @readers[indexes[1]][3].as(CompactBinaryBulkColumnReader)
      nullable_slot_indexes = nullable_reader.nullable_uint64_array_mark_slot_indexes ||
                              raise(CorruptPartError.new("Compact nullable-array reader lost its admitted mark slots"))
      # These are part-wide charges. The index maximum is a full descriptor
      # sweep; hoist it out of the per-mark loop and retain one shared-table
      # estimate for the part.
      shared_bytes = parallel_nullable_pair_shared_retained_bytes
      max_decode_bytes = nullable_pair_bound_multiply(
        context.maximum_indexed_decode_workspace_bytes,
        2_u64,
      )
      key_destination_slot = 0_i32
      selected_cursor = 0
      part_row_offset = 0_u64
      @mark_row_counts.each_with_index do |rows, mark_index|
        if rows > UInt64::MAX - part_row_offset
          raise CorruptPartError.new("Compact nullable-pair row offset overflows")
        end
        mark_start = part_row_offset
        part_row_offset += rows
        next if selected_cursor >= marks.size || marks[selected_cursor] != mark_index
        selected_cursor += 1

        physical_bounds = context.nullable_uint64_array_mark_bounds(
          @readers[indexes[1]][0],
          mark_index,
          rows,
          nullable_slot_indexes,
        ) || raise(CorruptPartError.new("Compact nullable-array mark lengths differ from the admitted exact profile"))
        nullable_workspace = nullable_reader.parallel_nullable_uint64_mark_workspace_bytes(physical_bounds[0]) ||
                             raise(CorruptPartError.new("Compact nullable-array mark workspace is not bounded"))
        mark_output_workspace = nullable_pair_mark_output_workspace_bytes(
          @readers[indexes[1]][2],
          rows,
          physical_bounds[1],
        ) || raise(CorruptPartError.new("Compact nullable-array mark output is not bounded"))
        required_slab_bytes = nullable_pair_bound_multiply(rows, sizeof(UInt64).to_u64)
        slab_bytes = workspace.retained_slab_bytes
        if required_slab_bytes > slab_bytes
          slab_bytes = required_slab_bytes
        end
        fixed_bytes = nullable_pair_bound_add(shared_bytes, workspace.retained_header_bytes)
        fixed_bytes = nullable_pair_bound_add(fixed_bytes, slab_bytes)
        fixed_bytes = nullable_pair_bound_add(fixed_bytes, max_decode_bytes)
        mark_cap = WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
        if fixed_bytes >= mark_cap
          raise CorruptPartError.new("Compact nullable-pair worker exceeds aggregate materialization limit")
        end
        mark_limit = mark_cap - fixed_bytes
        if nullable_workspace > mark_limit || mark_output_workspace > mark_limit - nullable_workspace
          raise CorruptPartError.new("Compact nullable-pair selected mark exceeds aggregate materialization limit")
        end

        # The supplied workspace belongs to this worker/part. Keep its slab
        # high-water allocation instead of resizing for every smaller mark.
        workspace.prepare_capacity!(rows) if workspace.retained_slab_bytes < required_slab_bytes
        values = workspace.values_for(rows, key_destination_slot, 1)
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

        charge = ObjectValuesMaterializationBudget.new(logical_limit: mark_limit)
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
        owner_bytes = nullable_pair_bound_add(charge.retained_logical_bytes, peak_workspace)
        owner_bytes = nullable_pair_bound_add(owner_bytes, nullable_mark.carrier_estimate_bytes)
        if owner_bytes > mark_limit
          raise CorruptPartError.new("Compact nullable-pair selected mark exceeds aggregate materialization limit")
        end

        values_by_column = Array(CompactBinaryMarkCarrier).new(@readers.size, [] of BinaryValue)
        values_by_column[indexes[0]] = values
        values_by_column[indexes[1]] = nullable_mark
        json_carriers = [] of CompactJsonColumnMark
        cursor = 0_u64
        while cursor < rows
          slice_rows = (rows - cursor) < batch_rows.to_u64 ? (rows - cursor) : batch_rows.to_u64
          emit_batch(
            mark_index,
            mark_start,
            cursor,
            slice_rows,
            values_by_column,
            json_carriers,
            EMPTY_JSON_UINT32_PATH_VALUES,
          ) { |batch| yield batch }
          cursor += slice_rows
        end
      end
      unless selected_cursor == marks.size && part_row_offset == @total_row_count
        raise CorruptPartError.new("Compact nullable-pair worker did not cover its selected mark grid")
      end
      nil
    end

    private def nullable_pair_reader_indexes : {Int32, Int32}?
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
    ) : UInt64?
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
      # The legacy BinaryValue graph and adapter are checked per mark, but
      # this scan only holds the flat typed mark and possible lazy nested rows.
      nested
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
