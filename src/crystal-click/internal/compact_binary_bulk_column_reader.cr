require "./compact_columnar_mmap_session"

module CrystalClick
  # Binds one selected Compact physical column to normalized BinaryBulk lanes.
  # A caller can read owned values or an admitted columnar mark.
  class CompactBinaryBulkColumnReader
    getter row_count : UInt64
    getter mark_count : Int32
    getter ordinary_profile : BinaryBulkProfile
    getter logical_read_bytes : UInt64

    @part_path : String
    @column_name : String
    @type : BinaryDataType
    @projection_aggregate_descriptor : WidePartProjectionAggregateDescriptor?
    @projection_aggregate_key_names : Array(String)?
    @limits : BinaryCodecLimits
    @transport_limits : CompressedStreamLimits
    @codec_budget : BinaryCodecBudget?
    @transport_budget : CompressedStreamBudget?
    @context : CompactPartPhysicalContext
    @normalizer : CompactBinaryBulkNormalizer
    @mark_row_counts : Array(UInt64)
    @schema_declaration : String
    @source_declaration : String
    @physical_stream_names : Array(String)
    @selected_checksum_names : Array(String)
    @ordinary_uint64_slot_index : Int32?
    @nullable_uint64_array_mark_slot_indexes : {Int32, Int32, Int32}?
    @array_tuple_uint64_string_mark_slot_indexes : {Int32, Int32, Int32, Int32}?
    @columnar_plan : CompactColumnarPlan?

    def self.open(
      part_path : String,
      column_name : String,
      expected_type : BinaryDataType,
      limits : BinaryCodecLimits = BinaryBulkCodec::DEFAULT_LIMITS,
      transport_limits : CompressedStreamLimits = CompressedStreamLimits.new,
      codec_budget : BinaryCodecBudget? = nil,
      transport_budget : CompressedStreamBudget? = nil,
      context : CompactPartPhysicalContext? = nil,
      *,
      columnar : Bool = false,
    ) : CompactBinaryBulkColumnReader
      if shared_context = context
        effective_budget = transport_budget || shared_context.transport_budget
        expected_data_path = File.join(File.expand_path(part_path), "data.bin")
        unless File.expand_path(shared_context.data_path) == expected_data_path &&
               shared_context.transport_budget.same?(effective_budget)
          raise CorruptPartError.new("shared Compact physical context does not match its part and transport budget")
        end
        transport_budget = effective_budget
      end
      new(
        part_path,
        column_name,
        expected_type,
        limits,
        transport_limits,
        codec_budget,
        transport_budget,
        nil,
        context,
        columnar: columnar,
      )
    end

    # Narrow stock projection route for the literal count() state column. This
    # retains BinaryBulk's nominal Count decoder while keeping Count outside
    # the ordinary static typed-carrier admission.
    def self.open_projection_count(
      part_path : String,
      limits : BinaryCodecLimits = BinaryBulkCodec::DEFAULT_LIMITS,
      transport_limits : CompressedStreamLimits = CompressedStreamLimits.new,
      codec_budget : BinaryCodecBudget? = nil,
      transport_budget : CompressedStreamBudget? = nil,
      admission_session : CompactProjectionAggregateReaderAdmissionSession? = nil,
    ) : CompactBinaryBulkColumnReader
      open_projection_state(
        part_path,
        "count()",
        WidePartProjectionAggregateDescriptor.count,
        true,
        limits,
        transport_limits,
        codec_budget,
        transport_budget,
        admission_session,
      )
    end

    # Narrow projection route for a canonical non-Count UInt64 aggregate
    # state. The physical roster is inspected before the selected reader is
    # constructed, then retained context is shared so metadata is charged once.
    def self.open_projection_aggregate(
      part_path : String,
      column_name : String,
      limits : BinaryCodecLimits = BinaryBulkCodec::DEFAULT_LIMITS,
      transport_limits : CompressedStreamLimits = CompressedStreamLimits.new,
      codec_budget : BinaryCodecBudget? = nil,
      transport_budget : CompressedStreamBudget? = nil,
    ) : CompactBinaryBulkColumnReader
      open_projection_state(
        part_path,
        column_name,
        nil,
        false,
        limits,
        transport_limits,
        codec_budget,
        transport_budget,
      )
    end

    # :nodoc:
    # Reuses the already-resolved descriptor when the table has it from its
    # bounded columns.txt admission. The public writer/readback seam above
    # remains name-based and resolves its descriptor from the physical child.
    def self.open_projection_aggregate_with_descriptor(
      part_path : String,
      descriptor : WidePartProjectionAggregateDescriptor,
      limits : BinaryCodecLimits = BinaryBulkCodec::DEFAULT_LIMITS,
      transport_limits : CompressedStreamLimits = CompressedStreamLimits.new,
      codec_budget : BinaryCodecBudget? = nil,
      transport_budget : CompressedStreamBudget? = nil,
      admission_session : CompactProjectionAggregateReaderAdmissionSession? = nil,
    ) : CompactBinaryBulkColumnReader
      unless !descriptor.count? && (descriptor.sum? || descriptor.minmax?)
        raise UnsupportedFormatError.new("Compact projection aggregate reader admits only UInt64 sum/min/max states")
      end
      open_projection_state(
        part_path,
        descriptor.column_name,
        descriptor,
        false,
        limits,
        transport_limits,
        codec_budget,
        transport_budget,
        admission_session,
      )
    end

    private def self.open_projection_state(
      part_path : String,
      column_name : String,
      requested_descriptor : WidePartProjectionAggregateDescriptor?,
      allow_count : Bool,
      limits : BinaryCodecLimits,
      transport_limits : CompressedStreamLimits,
      codec_budget : BinaryCodecBudget?,
      transport_budget : CompressedStreamBudget?,
      admission_session : CompactProjectionAggregateReaderAdmissionSession? = nil,
    ) : CompactBinaryBulkColumnReader
      if column_name.empty? || column_name.bytesize > WidePartTable::MAX_COLUMN_NAME_BYTES
        raise ArgumentError.new("Compact BinaryBulk column name is empty or exceeds its bound")
      end
      effective_transport_budget = transport_budget || CompressedStreamBudget.new(transport_limits)
      StorageReadBudgetValidator.validate!(
        codec_budget,
        effective_transport_budget,
        limits,
        transport_limits,
        "Compact BinaryBulk reader codec budget differs from its read limits",
        "Compact BinaryBulk reader transport budget differs from its read limits",
      )
      context = CompactPartPhysicalContext.open(part_path, effective_transport_budget)
      unless context.mode == CompactMarkFormat::Mrk4
        raise UnsupportedFormatError.new("Compact projection aggregates require MRK4 child marks")
      end
      type_name = context.columns.find { |name, _type| name == column_name }.try(&.[1]) ||
                  raise CorruptPartError.new("Compact selected aggregate is absent from columns.txt")
      descriptor = requested_descriptor || WidePartProjectionAggregateDescriptor.for_column(column_name, type_name) ||
                   raise UnsupportedFormatError.new("Compact projection aggregate has no canonical descriptor")
      unless descriptor.column_name == column_name && descriptor.type_name == type_name
        raise CorruptPartError.new("Compact selected aggregate differs from its canonical physical declaration")
      end
      if descriptor.count?
        unless allow_count && column_name == "count()"
          raise UnsupportedFormatError.new("Compact projection aggregate reader admits only UInt64 sum/min/max states")
        end
      elsif !(descriptor.sum? || descriptor.minmax?)
        raise UnsupportedFormatError.new("Compact projection aggregate reader admits only UInt64 sum/min/max states")
      end

      new(
        part_path,
        column_name,
        descriptor.type,
        limits,
        transport_limits,
        codec_budget,
        effective_transport_budget,
        descriptor,
        context,
        admission_session,
      )
    end

    private def initialize(
      part_path : String,
      column_name : String,
      @type : BinaryDataType,
      @limits : BinaryCodecLimits,
      @transport_limits : CompressedStreamLimits,
      codec_budget : BinaryCodecBudget?,
      transport_budget : CompressedStreamBudget?,
      @projection_aggregate_descriptor : WidePartProjectionAggregateDescriptor? = nil,
      context : CompactPartPhysicalContext? = nil,
      admission_session : CompactProjectionAggregateReaderAdmissionSession? = nil,
      columnar : Bool = false,
    )
      StorageReadBudgetValidator.validate!(
        codec_budget,
        transport_budget,
        @limits,
        @transport_limits,
        "Compact BinaryBulk reader codec budget differs from its read limits",
        "Compact BinaryBulk reader transport budget differs from its read limits",
      )
      @projection_aggregate_key_names = nil
      @ordinary_uint64_slot_index = nil
      @nullable_uint64_array_mark_slot_indexes = nil
      @array_tuple_uint64_string_mark_slot_indexes = nil
      @codec_budget = codec_budget
      @transport_budget = transport_budget

      if column_name.empty? || column_name.bytesize > WidePartTable::MAX_COLUMN_NAME_BYTES
        raise ArgumentError.new("Compact BinaryBulk column name is empty or exceeds its bound")
      end
      @part_path = File.expand_path(part_path)
      @column_name = String.new(column_name.to_slice)

      name_budget = codec_budget || BinaryCodecBudget.new(@limits)
      name_bounds = BinaryTypeNameBudget.measure(@type, name_budget)
      canonical = BinaryTypeNameBudget.materialize(@type, name_budget, name_bounds)
      name_budget.ensure_wire_bytes(canonical.bytesize.to_u64)
      name_budget.charge_wire_bytes(canonical.bytesize.to_u64)
      @schema_declaration = String.new(canonical.to_slice)

      if descriptor = @projection_aggregate_descriptor
        unless descriptor.column_name == column_name && descriptor.type == @type && canonical == descriptor.type_name
          raise UnsupportedFormatError.new("Compact projection reader differs from its canonical aggregate descriptor")
        end
        if descriptor.count?
          plan = WideAggregateCountStoragePlan.for_type(@type) ||
                 raise(UnsupportedFormatError.new("Compact projection reader requires an exact AggregateFunction(count) descriptor"))
          unless descriptor.column_name == "count()" && plan.type_name == WideAggregateCountStoragePlan::NO_ARGUMENT_TYPE_NAME &&
                 canonical == plan.type_name
            raise UnsupportedFormatError.new("Compact projection reader admits only the literal count() AggregateFunction(count) child")
          end
        else
          unless descriptor.sum? || descriptor.minmax?
            raise UnsupportedFormatError.new("Compact projection reader admits only UInt64 sum/min/max states")
          end
          aggregate_declaration = BinaryAggregateFunctionBulkColumnDeclaration.new(@type, @limits)
          unless aggregate_declaration.declaration == canonical
            raise CorruptPartError.new("Compact projection aggregate declaration differs from its canonical descriptor")
          end
        end
      else
        declaration = StaticBinaryBulkColumnDeclaration.new(@type, @limits)
        unless declaration.declaration == canonical
          raise CorruptPartError.new("Compact selected declaration differs from its canonical descriptor")
        end
      end
      unless columnar || @projection_aggregate_descriptor || BinaryValueTypedBatchAdapter.admitted?(@type)
        raise UnsupportedFormatError.new("Compact selected type has no established typed batch carrier")
      end

      operation_transport_budget = transport_budget || CompressedStreamBudget.new(@transport_limits)
      @transport_budget = operation_transport_budget
      @context = context || CompactPartPhysicalContext.open(@part_path, operation_transport_budget)
      if !@projection_aggregate_descriptor.nil? && @context.mode != CompactMarkFormat::Mrk4
        raise UnsupportedFormatError.new("Compact projection aggregates require MRK4 child marks")
      end
      if columnar && (!@context.mode.mrk4? || @projection_aggregate_descriptor)
        raise UnsupportedFormatError.new("columnar marks require an ordinary Compact MRK4 column")
      end
      if @context.row_count == 0_u64 || @context.row_count > WidePartTable::MAX_TOTAL_ROWS
        raise CorruptPartError.new("Compact row count is outside the typed reader bound")
      end

      physical_columns = @context.columns
      selected_type = physical_columns.find { |name, _| name == @column_name }.try(&.[1])
      unless selected_type == canonical
        raise CorruptPartError.new("Compact selected declaration differs from columns.txt")
      end

      profile = CompactSerializationProfile.open(
        @part_path,
        physical_columns,
        @column_name,
        @type,
        @context.row_count,
        operation_transport_budget,
      )
      @ordinary_profile = profile.ordinary_profile
      @columnar_plan = CompactColumnarPlan.new(@type, @ordinary_profile, @limits) if columnar
      @normalizer = CompactBinaryBulkNormalizer.new(
        @type,
        @column_name,
        @ordinary_profile,
        @limits,
        columnar_plan: @columnar_plan,
      )

      roster = @context.physical_roster
      selected_slots = roster.select { |slot| slot.column_name == @column_name }
      if selected_slots.empty?
        raise CorruptPartError.new("Compact selected column has no physical callback slots")
      end
      case @context.mode
      when CompactMarkFormat::Mrk3
        unless selected_slots.size == 1 && selected_slots[0].stream_name.nil?
          raise CorruptPartError.new("Compact mrk3 column is not one unlabelled callback tape")
        end
        @physical_stream_names = [String.new(@column_name.to_slice)]
      when CompactMarkFormat::Mrk4
        expected_callbacks = @normalizer.expected_physical_callback_roster
        observed_callbacks = selected_slots.map do |slot|
          slot.stream_name || raise(CorruptPartError.new("Compact mrk4 callback has no stream name"))
        end
        unless observed_callbacks == expected_callbacks
          raise CorruptPartError.new("Compact selected callback roster differs from its recursive physical plan")
        end
        @physical_stream_names = copy_strings(observed_callbacks)
        if array_nullable_uint64_mark_direct?
          unless selected_slots.size == 3
            raise CorruptPartError.new("Compact nullable UInt64 array has an invalid callback roster")
          end
          # For this exact recursive type, the normalizer's validated callback
          # order is root.sizes, root.elements.nulls, then
          # root.elements.nested.data. Keep only the observed slot indexes;
          # the callback-roster equality above binds those positions to the
          # physical aliases retained in @physical_stream_names.
          @nullable_uint64_array_mark_slot_indexes = {
            selected_slots[0].index,
            selected_slots[1].index,
            selected_slots[2].index,
          }
        end
        if @projection_aggregate_descriptor.nil? &&
           @schema_declaration == WideTypePlan::TYPE_ARRAY_TUPLE_UINT64_STRING &&
           @ordinary_profile.with_size_stream?
          unless selected_slots.size == 4
            raise CorruptPartError.new("Compact Array(Tuple) has an invalid callback roster")
          end
          # The exact event profile's four ordered callbacks are already bound
          # against the recursive roster above. Keep their physical slots so
          # per-mark scans need not rebuild a physical serializer plan.
          @array_tuple_uint64_string_mark_slot_indexes = {
            selected_slots[0].index,
            selected_slots[1].index,
            selected_slots[2].index,
            selected_slots[3].index,
          }
        end
      else
        raise UnsupportedFormatError.new("unsupported Compact mark format for typed BinaryBulk reading")
      end
      if @schema_declaration == "UInt64" && @projection_aggregate_descriptor.nil?
        unless selected_slots.size == 1
          raise CorruptPartError.new("Compact ordinary UInt64 does not have one physical callback")
        end
        @ordinary_uint64_slot_index = selected_slots[0].index
      end

      @mark_row_counts = @context.mark_row_counts
      if @mark_row_counts.empty? || @mark_row_counts.size > WidePartTable::MAX_MARKS_PER_READER
        raise CorruptPartError.new("Compact mark count is outside the typed reader bound")
      end
      if @mark_row_counts.any? { |rows| rows == 0_u64 || rows > WidePartTable::MAX_MARK_ROWS }
        raise CorruptPartError.new("Compact mark rows are outside the typed reader bound")
      end
      total_rows = 0_u64
      @mark_row_counts.each do |rows|
        if rows > WidePartTable::MAX_TOTAL_ROWS - total_rows
          raise CorruptPartError.new("Compact mark row count exceeds the typed reader bound")
        end
        total_rows += rows
      end
      unless total_rows == @context.row_count
        raise CorruptPartError.new("Compact mark grid differs from the selected part row count")
      end

      @row_count = @context.row_count
      @mark_count = @mark_row_counts.size.to_i32
      @source_declaration = String.new(canonical.to_slice)
      @selected_checksum_names = ["data.bin", @context.marks_name]
      @logical_read_bytes = @context.logical_bytes_for(@column_name)
      if descriptor = @projection_aggregate_descriptor
        @projection_aggregate_key_names = CompactProjectionAggregateReaderAdmission.validate_projection_aggregate!(
          @part_path,
          @column_name,
          descriptor,
          self,
          operation_transport_budget,
          admission_session,
        )
      end
    end

    def schema_declaration : String
      String.new(@schema_declaration.to_slice)
    end

    def source_declaration : String
      String.new(@source_declaration.to_slice)
    end

    def mark_row_counts : Array(UInt64)
      @mark_row_counts.dup
    end

    def physical_stream_names : Array(String)
      copy_strings(@physical_stream_names)
    end

    # :nodoc:
    # Cached observed callback positions for the exact direct MRK4
    # Array(Nullable(UInt64)) reader, in sizes/null/data order.
    def nullable_uint64_array_mark_slot_indexes : {Int32, Int32, Int32}?
      return nil unless array_nullable_uint64_mark_direct?
      @nullable_uint64_array_mark_slot_indexes
    end

    def selected_checksum_names : Array(String)
      copy_strings(@selected_checksum_names)
    end

    # :nodoc:
    # Reuse the reader's existing physical context only for the exact ordinary
    # MRK4 event lane; no additional context is opened for a scan.
    def authenticated_array_tuple_event_scan_context : CompactPartPhysicalContext?
      return nil unless @projection_aggregate_descriptor.nil? &&
                        @schema_declaration == WideTypePlan::TYPE_ARRAY_TUPLE_UINT64_STRING &&
                        @ordinary_profile.with_size_stream? && @context.mode.mrk4?
      @context
    end

    # :nodoc:
    # The exact key extent and event extent preflighted by an opt-in owned
    # event snapshot, using the same reader bindings consumed by live reads.
    def compact_snapshot_ordinary_uint64_range(mark_index : Int) : {Int64, Int64}
      slot_index, expected_stream_name = ordinary_uint64_read_target
      @context.compact_snapshot_uint64_range(@column_name, slot_index, expected_stream_name, mark_index)
    end

    # :nodoc:
    def compact_snapshot_ordinary_uint64_context : CompactPartPhysicalContext
      ordinary_uint64_read_target
      @context
    end

    # :nodoc:
    def compact_snapshot_event_range(mark_index : Int) : {Int64, Int64}
      unless authenticated_array_tuple_event_scan_context
        raise UnsupportedFormatError.new("Compact event snapshot requires the exact ordinary MRK4 WithSizeStream reader")
      end
      @context.compact_snapshot_event_range(@column_name, @physical_stream_names, mark_index)
    end

    # :nodoc:
    # Existing one-mark physical-window upper bound used by optional
    # explicit-snapshot raw-range-cache admission.
    def compact_snapshot_event_physical_workspace_bytes : UInt64
      unless authenticated_array_tuple_event_scan_context
        raise UnsupportedFormatError.new("Compact event snapshot requires the exact ordinary MRK4 WithSizeStream reader")
      end
      physical_window_workspace_bytes(1_i32, @logical_read_bytes)
    end

    # :nodoc:
    def compact_snapshot_event_normalization_workspace_upper_bound(
      physical_workspace_bytes : UInt64,
      logical_bytes : UInt64,
    ) : UInt64?
      return nil unless authenticated_array_tuple_event_scan_context
      @normalizer.event_snapshot_normalization_workspace_upper_bound(physical_workspace_bytes, logical_bytes)
    end

    # :nodoc:
    def compact_snapshot_event_role_names : Array(String)?
      return nil unless authenticated_array_tuple_event_scan_context
      @normalizer.event_snapshot_role_names
    end

    # :nodoc:
    # Shared Compact metadata is exposed only to the projection admission
    # owner; callers still receive detached key rosters.
    def projection_aggregate_physical_context : CompactPartPhysicalContext
      @context
    end

    def projection_aggregate_limits : BinaryCodecLimits
      @limits
    end

    # Detached hidden UInt64 sibling roster for the projection-only Count
    # route. Ordinary Compact columns return nil.
    def aggregate_count_key_names : Array(String)?
      descriptor = @projection_aggregate_descriptor
      return nil unless descriptor && descriptor.count?
      @projection_aggregate_key_names.try { |names| copy_strings(names) }
    end

    # Detached key roster for any admitted Compact aggregate projection state.
    # Count keeps its historical accessor above; this covers count-free typed
    # scans that still need to compare mixed Wide/Compact group identities.
    def projection_aggregate_key_names : Array(String)?
      @projection_aggregate_key_names.try { |names| copy_strings(names) }
    end

    # Validates the projection's hidden leading key against the same Compact
    # columns, callback roster, and global mark grid already retained for the
    # Count state. The key is not selected for materialization.
    def projection_count_sibling_key_names! : Array(String)
      descriptor = @projection_aggregate_descriptor
      unless descriptor && descriptor.count? && @context.mode == CompactMarkFormat::Mrk4 &&
             @column_name == "count()" && @type == BinaryDataType.aggregate_count
        raise UnsupportedFormatError.new("Compact sibling key inspection requires the exact projection Count reader")
      end

      CompactProjectionAggregateReaderAdmission.validate_projection_roster!(@context, descriptor, @limits)
    end

    # :nodoc:
    # Used by CompactPartTable only for a selected ordinary UInt64 key in a
    # projection child. It validates a cidx candidate without publishing a
    # hidden aggregate roster on the ordinary reader.
    def validate_projection_aggregate_candidate!(session : CompactProjectionAggregateReaderAdmissionSession) : Nil
      return nil unless @projection_aggregate_descriptor.nil?
      CompactProjectionAggregateReaderAdmission.validate_projection_candidate!(
        @part_path,
        @column_name,
        @context,
        @limits,
        @transport_budget || raise(ArgumentError.new("Compact reader lost its borrowed transport budget")),
        session,
      )
    end

    # Retained physical mark-coordinate and parent-row arrays. The mark index
    # stores every global slot coordinate plus the explicit terminal record.
    def retained_grid_workspace_bytes : UInt64
      @context.retained_grid_workspace_bytes
    end

    # Logical charge for actual Compact reader owners and copied metadata.
    # This is intentionally an estimate of retained structures, not RSS.
    def retained_workspace_bytes : UInt64
      bytes = instance_sizeof(CompactBinaryBulkColumnReader).to_u64
      bytes = checked_add(bytes, @context.retained_workspace_bytes)
      bytes = checked_add(bytes, retained_grid_workspace_bytes)
      bytes = checked_add(bytes, @normalizer.retained_workspace_bytes)
      if plan = @columnar_plan
        bytes = checked_add(bytes, plan.retained_workspace_bytes)
      end
      bytes = checked_add(bytes, string_owner_bytes(@part_path))
      bytes = checked_add(bytes, string_owner_bytes(@column_name))
      bytes = checked_add(bytes, string_owner_bytes(@schema_declaration))
      bytes = checked_add(bytes, string_owner_bytes(@source_declaration))
      bytes = checked_add(bytes, string_array_bytes(@physical_stream_names))
      bytes = checked_add(bytes, string_array_bytes(@selected_checksum_names))
      if key_names = @projection_aggregate_key_names
        bytes = checked_add(bytes, string_array_bytes(key_names))
      end
      bytes = checked_add(bytes, instance_sizeof(Array(UInt64)).to_u64)
      checked_add(bytes, checked_multiply(@mark_row_counts.size.to_u64, sizeof(UInt64).to_u64))
    end

    # :nodoc:
    # Reads one selected mark of an already-admitted ordinary UInt64 column.
    # The fast path is intentionally limited to the table's default codec
    # bounds; custom limits keep using the BinaryValue decoder and its budget.
    def read_ordinary_uint64_mark(
      mark_index : Int,
      scan_image : CompactUInt64ScanImage? = nil,
      retained_mapping : CompactRetainedDataMapping? = nil,
      retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
    ) : Bytes
      slot_index, expected_stream_name = ordinary_uint64_read_target
      @context.read_uint64_mark(
        @column_name,
        slot_index,
        mark_index,
        expected_stream_name,
        scan_image,
        retained_mapping,
        retained_mapping_cache,
      )
    end

    # :nodoc:
    # Writes the selected ordinary UInt64 mark directly into scan-owned typed
    # storage after the same admission and physical-roster checks as the
    # detached path above.
    def read_ordinary_uint64_mark_into(
      mark_index : Int,
      destination : Bytes,
      workspace : CompressedBlock::DecodeWorkspace,
      scan_image : CompactUInt64ScanImage? = nil,
    ) : Nil
      slot_index, expected_stream_name = ordinary_uint64_read_target
      @context.read_uint64_mark_into(
        @column_name,
        slot_index,
        mark_index,
        expected_stream_name,
        destination,
        workspace,
        scan_image,
      )
      nil
    end

    private def ordinary_uint64_read_target : {Int32, String?}
      unless @schema_declaration == "UInt64" && @projection_aggregate_descriptor.nil?
        raise UnsupportedFormatError.new("Compact direct UInt64 reading requires an ordinary exact UInt64 column")
      end
      unless @codec_budget.nil? && @limits.same?(BinaryBulkCodec::DEFAULT_LIMITS)
        raise UnsupportedFormatError.new("Compact direct UInt64 reading requires default codec limits")
      end
      slot_index = @ordinary_uint64_slot_index ||
                   raise CorruptPartError.new("Compact ordinary UInt64 reader lost its admitted physical slot")
      expected_stream_name = if @context.mode.mrk4?
                               unless @physical_stream_names.size == 1
                                 raise CorruptPartError.new("Compact UInt64 reader has an invalid callback roster")
                               end
                               @physical_stream_names[0]
                             else
                               nil
                             end
      {slot_index, expected_stream_name}
    end

    # Returns selected marks → parent rows → exact-type BinaryValues. LC forces
    # complete-grid normalization/replay so a window cannot conceal an invalid
    # per-granule dictionary schedule.
    def read_marks(first_mark : Int, mark_count : Int) : Array(Array(BinaryValue))
      no_workspace_observer = ->(_workspace_bytes : UInt64) { nil }
      read_marks(first_mark, mark_count, no_workspace_observer)
    end

    # The observer receives a conservative logical upper bound before each
    # Compact-owned transient allocation phase. It is passed on this call
    # stack, rather than retained on the reader or normalizer, so nested reads
    # cannot reset shared accounting state.
    def read_marks(
      first_mark : Int,
      mark_count : Int,
      workspace_observer : Proc(UInt64, Nil),
    ) : Array(Array(BinaryValue))
      validate_selection!(first_mark, mark_count)
      codec_budget = @codec_budget || BinaryCodecBudget.new(@limits)
      transport_budget = @transport_budget || CompressedStreamBudget.new(@transport_limits)
      replay_complete = @type.contains_low_cardinality?
      read_first = replay_complete ? 0 : first_mark
      read_count = replay_complete ? @mark_count : mark_count
      normalized, rows, _ = read_normalized_window(read_first, read_count, codec_budget, workspace_observer)

      decoded = BinaryBulkDecoder.decode(
        @type,
        normalized,
        rows,
        codec_budget,
        replay_complete ? first_mark : 0,
        mark_count,
        @ordinary_profile,
      )
      unless decoded.size == mark_count
        raise CorruptPartError.new("Compact BinaryBulk decoder returned the wrong physical mark count")
      end
      decoded.each_with_index do |mark_values, index|
        unless mark_values.size.to_u64 == @mark_row_counts[first_mark + index]
          raise CorruptPartError.new("Compact BinaryBulk decoder returned the wrong parent row count")
        end
        mark_values.each do |value|
          unless value.type == @type
            raise CorruptPartError.new("Compact BinaryBulk decoder returned a mismatched value type")
          end
          if @projection_aggregate_descriptor.try(&.count?) && value.count_state == 0_u64
            raise CorruptPartError.new("Compact projection AggregateFunction(count) state is zero")
          end
        end
      end
      decoded
    end

    # Read one ordinary MRK4 mark from a reader opened with `columnar: true`.
    # The returned views retain the normalized lanes and can outlive this reader.
    def read_columnar_mark(mark_index : Int) : CompactColumnarMark
      read_columnar_mark_with_cache(mark_index, nil)
    end

    # Reads ordinary MRK4 marks with a scoped mapping cache. By default each
    # mark checks the live path and frame geometry. With immutable: true the
    # caller guarantees data.bin remains immutable throughout the scan, and
    # geometry is checked once against the retained mapping. Touched payloads
    # are authenticated in both modes. Yielded marks own their normalized lanes.
    # Reentry creates a separate scope against the same cumulative budget.
    def each_columnar_mark(
      first_mark : Int,
      mark_count : Int,
      *,
      immutable : Bool = false,
      & : CompactColumnarMark ->
    ) : Nil
      validate_selection!(first_mark, mark_count)
      @columnar_plan || raise(UnsupportedFormatError.new("reader was not opened for columnar marks"))
      first_index = first_mark.to_i32
      workspace = CompactColumnarScanWorkspace.new
      if immutable
        # The caller guarantees that data.bin remains immutable for this
        # lexical scan. Detach the index before validating the mapping so
        # externally retained index arrays cannot change checked geometry.
        return nil if mark_count == 0
        CompactUInt64ScanImage.with_context(@context, @context.transport_budget, detach_index: true) do |image|
          mark_count.to_i32.times do |offset|
            yield read_columnar_mark_with_cache(first_index + offset, nil, image, workspace)
          end
        end
        return nil
      end
      cache = CompactRetainedDataMappingCache.new(@context.data_path, @context.data_size, @context.transport_budget, @context.frame_index)
      loop_error = nil.as(Exception?)
      begin
        mark_count.to_i32.times do |offset|
          yield read_columnar_mark_with_cache(first_index + offset, cache, nil, workspace)
        end
      rescue ex
        loop_error = ex
        raise ex
      ensure
        begin
          cache.close
        rescue cleanup_error : Error
          if original = loop_error
            raise MMapCleanupError.new(original, cleanup_error)
          end
          raise cleanup_error
        end
      end
      nil
    end

    # Reuse one read-only mapping for serial scans of an immutable data.bin.
    # The source must remain immutable throughout the scope. Each scan binds
    # fresh geometry and authenticates touched frames with its own workspace.
    def with_reused_columnar_mmap(& : CompactColumnarMMapSession -> T) : T forall T
      @columnar_plan || raise(UnsupportedFormatError.new("reader was not opened for columnar marks"))
      context = @context
      budget = context.transport_budget
      data_path = context.data_path
      stamp = CompactScanSourceStamp.read(data_path)
      {% if flag?(:nested_columnar_profile) %}
        mapping_started = Time.instant
      {% end %}
      mapping = CompactRetainedDataMapping.new(data_path, context.data_size, budget, without_following: true)
      original_error = nil.as(Exception?)
      begin
        {% if flag?(:nested_columnar_profile) %}
          if prof = NestedColumnarProfile.current?
            prof.mapping_ns += NestedColumnarProfile.elapsed(mapping_started)
            prof.mapping_calls += 1
          end
        {% end %}
        unless stamp.matches?(CompactScanSourceStamp.read(data_path))
          raise CorruptPartError.new("Compact data source changed while opening mmap session")
        end
        open_scan = ->(first : Int32, count : Int32) do
          validate_selection!(first, count)
          if count > 0
            CompactUInt64ScanImage.new(context, budget, expected_source_info: stamp.info,
              retained_mapping: mapping, detach_index: true, expected_source_stamp: stamp)
          else
            nil
          end
        end
        read_mark = ->(index : Int32, image : CompactUInt64ScanImage, workspace : CompactColumnarScanWorkspace) do
          read_columnar_mark_with_cache(index, nil, image, workspace)
        end
        finish_scan = -> do
          unless stamp.matches?(CompactScanSourceStamp.read(data_path))
            raise CorruptPartError.new("Compact data source changed during mmap session")
          end
          nil
        end
        CompactColumnarMMapSession.with_scan(open_scan, read_mark, finish_scan) { |session| yield session }
      rescue ex
        original_error = ex
        raise ex
      ensure
        begin
          mapping.close
        rescue cleanup_error : Error
          if original = original_error
            raise MMapCleanupError.new(original, cleanup_error)
          end
          raise cleanup_error
        end
      end
    end

    private def read_columnar_mark_with_cache(
      mark_index : Int,
      retained_mapping_cache : CompactRetainedDataMappingCache?,
      scan_image : CompactUInt64ScanImage? = nil,
      workspace : CompactColumnarScanWorkspace? = nil,
    ) : CompactColumnarMark
      validate_selection!(mark_index, 1)
      plan = @columnar_plan || raise(UnsupportedFormatError.new("reader was not opened for columnar marks"))
      codec_budget = @codec_budget || BinaryCodecBudget.new(@limits)
      mark_index = mark_index.to_i32
      if scan_image && workspace && workspace.reusable?
        roster = workspace.reserve_lanes(plan.role_count)
        lanes = roster.lanes
        if result = @normalizer.bind_reusable_columnar_mark(@context, @column_name, mark_index, scan_image, codec_budget, plan, lanes)
          payload, rows = result
          roster.payload = payload
          unless rows == @mark_row_counts[mark_index]
            raise CorruptPartError.new("Compact normalized parent grid differs from the validated mark grid")
          end
          return roster.decode(plan, rows, codec_budget, workspace)
        end
      end
      window = if image = scan_image
                 @context.read_indexed_columnar_mark_window(@column_name, mark_index, image)
               else
                 @context.read_coalesced_single_mark_window(
                   @column_name,
                   mark_index,
                   retained_mapping_cache: retained_mapping_cache,
                 )
               end
      lanes, rows = @normalizer.bind_columnar_mark(window, codec_budget, plan)
      unless rows == @mark_row_counts[mark_index]
        raise CorruptPartError.new("Compact normalized parent grid differs from the validated mark grid")
      end
      plan.decode_mark(lanes, window, rows, codec_budget, workspace)
    end

    # This fast path is deliberately limited to a single ordinary MRK4 mark
    # with the repository's default codec limits and internally owned codec
    # budget. MRK3 and caller-supplied budgets keep the recursive decoder's
    # established semantics.
    def array_nullable_uint64_mark_direct? : Bool
      @context.mode.mrk4? && @schema_declaration == "Array(Nullable(UInt64))" &&
        @projection_aggregate_descriptor.nil? && @codec_budget.nil? &&
        @limits.same?(BinaryBulkCodec::DEFAULT_LIMITS)
    end

    # :nodoc:
    # One-mark physical and normalizer workspace for the parallel scan.
    def parallel_nullable_uint64_mark_workspace_bytes(logical_bytes : UInt64) : UInt64?
      return nil unless array_nullable_uint64_mark_direct?
      physical_bytes = parallel_nullable_uint64_physical_workspace_bytes(logical_bytes)
      bytes = @normalizer.nullable_uint64_workspace_upper_bound(physical_bytes, logical_bytes) || return nil
      bytes = checked_add(bytes, instance_sizeof(CompactPartPhysicalWindow).to_u64)
      checked_add(bytes, instance_sizeof(BinaryCodecBudget).to_u64)
    end

    private def parallel_nullable_uint64_physical_workspace_bytes(logical_bytes : UInt64) : UInt64
      bytes = physical_window_workspace_bytes(1_i32, 0_u64)
      checked_add(bytes, logical_bytes)
    end

    # Read one exact Array(Nullable(UInt64)) mark into an immutable flat view
    # over the authenticated normalized lanes. Keep the legacy BinaryValue
    # logical owner charge and aggregate typed-carrier preflight unchanged;
    # legacy nested rows are materialized only if an old accessor requests them.
    def read_array_nullable_uint64_typed_mark(
      mark_index : Int,
      workspace_observer : Proc(UInt64, Nil),
      legacy_owner_charge : Proc(UInt64, UInt64, Nil),
      typed_output_preflight : Proc(UInt64, Nil),
      retained_mapping : CompactRetainedDataMapping? = nil,
      scan_image : CompactUInt64ScanImage? = nil,
      decode_workspace : CompressedBlock::DecodeWorkspace? = nil,
    ) : CompactArrayNullableUInt64Mark
      unless array_nullable_uint64_mark_direct?
        raise UnsupportedFormatError.new("Compact direct reader requires an ordinary MRK4 Array(Nullable(UInt64)) mark")
      end
      validate_selection!(mark_index, 1)
      if scan_image
        unless retained_mapping.nil? && decode_workspace
          raise ArgumentError.new("indexed nullable-array reads require a private decoder workspace")
        end
      elsif decode_workspace
        raise ArgumentError.new("nullable-array decoder workspace requires a scan image")
      end

      codec_budget = BinaryCodecBudget.new(@limits)
      mark_logical_bytes = scan_image ? @context.logical_bytes_for_mark(
        @column_name,
        mark_index,
        @nullable_uint64_array_mark_slot_indexes ||
        raise(CorruptPartError.new("Compact nullable UInt64 reader lost its admitted mark slots")),
      ) : nil
      logical_read_bytes = mark_logical_bytes || @logical_read_bytes
      workspace_observer.call(logical_read_bytes)
      physical_workspace = if scan_image
                             parallel_nullable_uint64_physical_workspace_bytes(logical_read_bytes)
                           else
                             physical_window_workspace_bytes(1_i32, logical_read_bytes)
                           end
      workspace_observer.call(physical_workspace)
      slot_indexes = @nullable_uint64_array_mark_slot_indexes ||
                     raise(CorruptPartError.new("Compact nullable UInt64 reader lost its admitted mark slots"))
      lane_cache = scan_image.try(&.nullable_lane_cache)
      cache_fingerprint = nil.as(CompressedFrameFingerprint?)
      cache_fingerprint_output = nil.as(Pointer(CompressedFrameFingerprint?)?)
      if lane_cache
        cache_fingerprint_output = pointerof(cache_fingerprint)
      end
      source = @context.read_authenticated_nullable_uint64_lanes(
        @column_name,
        mark_index,
        @physical_stream_names,
        slot_indexes,
        retained_mapping: retained_mapping,
        scan_image: scan_image,
        decode_workspace: decode_workspace,
        fingerprint_output: cache_fingerprint_output,
      ) || @context.read_authenticated_single_mark_event_window(
        @column_name,
        mark_index,
        3_i32,
        retained_mapping: retained_mapping,
        scan_image: scan_image,
        decode_workspace: decode_workspace,
      )
      authenticated = @normalizer.normalize_authenticated_array_nullable_uint64_lanes(
        source,
        codec_budget,
        workspace_observer,
        physical_workspace,
        mark_index.to_i32,
        @physical_stream_names,
        slot_indexes,
      )
      unless authenticated[:row_count] == @mark_row_counts[mark_index]
        raise CorruptPartError.new("Compact normalized parent grid differs from the validated mark grid")
      end
      nullable_mark = CompactArrayNullableUInt64Mark.materialize_authenticated_typed(
        @type,
        authenticated,
        codec_budget,
        legacy_owner_charge,
        typed_output_preflight,
      )
      if lane_cache
        if cached_lanes = source.as?(CompactArrayNullableUInt64Lanes)
          if fingerprint = cache_fingerprint
            lane_cache.store(mark_index, cached_lanes, fingerprint)
          end
        end
      end
      nullable_mark
    end

    # Read one exact Array(Tuple(a UInt64, b String)) mark into owned flat
    # offset, value, and payload buffers. The observer sees the physical
    # window, normalized lanes, and flat result before output allocation.
    def read_array_tuple_uint64_string_mark(
      mark_index : Int,
      workspace_observer : Proc(UInt64, Nil),
    ) : CompactArrayTupleUInt64StringMark
      normalized, rows, codec_budget, physical_workspace = read_array_tuple_uint64_string_normalized_mark(
        mark_index,
        workspace_observer,
      )
      CompactArrayTupleUInt64StringMark.decode(
        @type,
        normalized,
        rows,
        @ordinary_profile,
        codec_budget,
        workspace_observer,
        physical_workspace,
      )
    end

    # :nodoc:
    # Return either the direct nested carrier or a flat fallback. On fallback,
    # the normalized streams leave this method's scope before the table converts
    # the returned flat owner into nested rows.
    def read_array_tuple_uint64_string_typed_mark(
      mark_index : Int,
      workspace_fits : Proc(UInt64, Bool),
      workspace_observer : Proc(UInt64, Nil),
      retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
    ) : {Array(Array(Tuple(UInt64, String))) | CompactArrayTupleUInt64StringMark, UInt64}
      normalized, rows, codec_budget, physical_workspace = read_array_tuple_uint64_string_normalized_mark(
        mark_index,
        workspace_observer,
        retained_mapping_cache,
      )
      CompactArrayTupleUInt64StringMark.materialize_typed_or_flat(
        @type,
        normalized,
        rows,
        @ordinary_profile,
        codec_budget,
        physical_workspace,
        workspace_fits,
        workspace_observer,
      )
    end

    # :nodoc:
    # Return a callback-scoped cursor over validated detached MRK4 event lanes.
    # The existing typed reader remains the default owned materialization path.
    def read_array_tuple_uint64_string_view_mark(
      mark_index : Int,
      workspace_observer : Proc(UInt64, Nil),
      retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
      scan_image : CompactUInt64ScanImage? = nil,
      decode_workspace : CompressedBlock::DecodeWorkspace? = nil,
    ) : {CompactArrayTupleUInt64StringView, UInt64}
      if slot_indexes = @array_tuple_uint64_string_mark_slot_indexes
        return read_array_tuple_uint64_string_direct_view_mark(
          mark_index,
          workspace_observer,
          retained_mapping_cache,
          scan_image,
          decode_workspace,
          slot_indexes,
        )
      end

      normalized, rows, codec_budget, physical_workspace = read_array_tuple_uint64_string_normalized_mark(
        mark_index,
        workspace_observer,
        retained_mapping_cache,
        scan_image,
        decode_workspace,
      )
      CompactArrayTupleUInt64StringMark.borrow_typed_view(
        @type,
        normalized,
        rows,
        @ordinary_profile,
        codec_budget,
        physical_workspace,
        workspace_observer,
      )
    end

    private def read_array_tuple_uint64_string_direct_view_mark(
      mark_index : Int,
      workspace_observer : Proc(UInt64, Nil),
      retained_mapping_cache : CompactRetainedDataMappingCache?,
      scan_image : CompactUInt64ScanImage?,
      decode_workspace : CompressedBlock::DecodeWorkspace?,
      slot_indexes : {Int32, Int32, Int32, Int32},
    ) : {CompactArrayTupleUInt64StringView, UInt64}
      unless @projection_aggregate_descriptor.nil? &&
             @schema_declaration == WideTypePlan::TYPE_ARRAY_TUPLE_UINT64_STRING
        raise UnsupportedFormatError.new("Compact flat reader requires exact Array(Tuple(a UInt64, b String))")
      end
      validate_selection!(mark_index, 1)

      codec_budget = @codec_budget || BinaryCodecBudget.new(@limits)
      workspace_observer.call(@logical_read_bytes)
      physical_workspace = physical_window_workspace_bytes(1_i32, @logical_read_bytes)
      workspace_observer.call(physical_workspace)
      window = @context.read_authenticated_single_mark_event_window(
        @column_name,
        mark_index,
        4_i32,
        retained_mapping_cache: retained_mapping_cache,
        scan_image: scan_image,
        decode_workspace: decode_workspace,
      )
      lanes = @normalizer.normalize_authenticated_array_tuple_uint64_string_lanes(
        window,
        codec_budget,
        workspace_observer,
        physical_workspace,
        mark_index.to_i32,
        @physical_stream_names,
        slot_indexes,
      )
      unless lanes[:row_count] == @mark_row_counts[mark_index]
        raise CorruptPartError.new("Compact normalized parent grid differs from the validated mark grid")
      end

      CompactArrayTupleUInt64StringMark.borrow_authenticated_typed_view(
        @type,
        lanes,
        @ordinary_profile,
        codec_budget,
        physical_workspace,
        workspace_observer,
      )
    end

    private def read_array_tuple_uint64_string_normalized_mark(
      mark_index : Int,
      workspace_observer : Proc(UInt64, Nil),
      retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
      scan_image : CompactUInt64ScanImage? = nil,
      decode_workspace : CompressedBlock::DecodeWorkspace? = nil,
    ) : {BinaryBulkStreams, Array(UInt64), BinaryCodecBudget, UInt64}
      unless @projection_aggregate_descriptor.nil? &&
             @schema_declaration == WideTypePlan::TYPE_ARRAY_TUPLE_UINT64_STRING
        raise UnsupportedFormatError.new("Compact flat reader requires exact Array(Tuple(a UInt64, b String))")
      end
      validate_selection!(mark_index, 1)

      codec_budget = @codec_budget || BinaryCodecBudget.new(@limits)
      authenticated_event_selection = if @context.mode.mrk4? && @ordinary_profile.with_size_stream?
                                        CompactAuthenticatedSingleMarkEventSelection::ArrayTupleUInt64String
                                      else
                                        nil
                                      end
      normalized, rows, physical_workspace = read_normalized_window(
        mark_index,
        1,
        codec_budget,
        workspace_observer,
        retained_mapping_cache: retained_mapping_cache,
        authenticated_event_selection: authenticated_event_selection,
        scan_image: scan_image,
        decode_workspace: decode_workspace,
      )
      {normalized, rows, codec_budget, physical_workspace}
    end

    # Convenience overload for callers that do not impose an aggregate
    # workspace observer.
    def read_array_tuple_uint64_string_mark(mark_index : Int) : CompactArrayTupleUInt64StringMark
      no_workspace_observer = ->(_workspace_bytes : UInt64) { nil }
      read_array_tuple_uint64_string_mark(mark_index, no_workspace_observer)
    end

    private def read_normalized_window(
      first_mark : Int,
      mark_count : Int,
      codec_budget : BinaryCodecBudget,
      workspace_observer : Proc(UInt64, Nil),
      transport_budget : CompressedStreamBudget? = nil,
      retained_mapping : CompactRetainedDataMapping? = nil,
      authenticated_event_selection : CompactAuthenticatedSingleMarkEventSelection? = nil,
      scan_image : CompactUInt64ScanImage? = nil,
      decode_workspace : CompressedBlock::DecodeWorkspace? = nil,
      workspace_logical_read_bytes : UInt64? = nil,
      retained_mapping_cache : CompactRetainedDataMappingCache? = nil,
    ) : {BinaryBulkStreams, Array(UInt64), UInt64}
      selection = authenticated_event_selection
      if selection
        unless mark_count == 1 && @context.mode.mrk4? &&
               @projection_aggregate_descriptor.nil? && transport_budget.nil?
          raise ArgumentError.new("authenticated event borrowing requires one admitted MRK4 array mark")
        end
        case selection
        when .array_tuple_u_int64_string?
          unless @ordinary_profile.with_size_stream? &&
                 @schema_declaration == WideTypePlan::TYPE_ARRAY_TUPLE_UINT64_STRING
            raise ArgumentError.new("authenticated event borrowing is limited to one MRK4 Array(Tuple(UInt64, String)) v1 mark")
          end
        when .array_nullable_u_int64?
          unless array_nullable_uint64_mark_direct?
            raise UnsupportedFormatError.new("Compact direct reader requires an ordinary MRK4 Array(Nullable(UInt64)) mark")
          end
        end
      end
      # Bound the raw window and detached shards that coexist during normalization.
      workspace_observer.call(workspace_logical_read_bytes || @logical_read_bytes)
      physical_workspace = if scan_image && selection.try(&.array_nullable_u_int64?)
                             parallel_nullable_uint64_physical_workspace_bytes(
                               workspace_logical_read_bytes || @logical_read_bytes,
                             )
                           else
                             physical_window_workspace_bytes(
                               mark_count.to_i32,
                               workspace_logical_read_bytes || @logical_read_bytes,
                             )
                           end
      workspace_observer.call(physical_workspace)
      window = if operation_budget = transport_budget
                 @context.read_low_cardinality_scan_window(
                   @column_name,
                   first_mark,
                   mark_count,
                   operation_budget,
                   retained_mapping,
                 )
               elsif selection
                 lane_count = selection.array_tuple_u_int64_string? ? 4_i32 : 3_i32
                 @context.read_authenticated_single_mark_event_window(
                   @column_name,
                   first_mark,
                   lane_count,
                   retained_mapping: retained_mapping,
                   scan_image: scan_image,
                   decode_workspace: decode_workspace,
                   retained_mapping_cache: retained_mapping_cache,
                 )
               else
                 @context.read_window(@column_name, first_mark, mark_count)
               end
      normalized, rows = if selection
                           case selection
                           when .array_tuple_u_int64_string?
                             @normalizer.normalize_authenticated_single_mark_events(
                               window,
                               codec_budget,
                               workspace_observer,
                               physical_workspace,
                             )
                           when .array_nullable_u_int64?
                             @normalizer.normalize_authenticated_single_mark_events_for_selection(
                               window,
                               codec_budget,
                               workspace_observer,
                               physical_workspace,
                               selection,
                             )
                           else
                             raise ArgumentError.new("unknown authenticated event selection")
                           end
                         else
                           @normalizer.normalize(window, codec_budget, workspace_observer, physical_workspace)
                         end
      unless rows == selected_rows(first_mark, mark_count)
        raise CorruptPartError.new("Compact normalized parent grid differs from the validated mark grid")
      end
      {normalized, rows, physical_workspace}
    end

    private def physical_window_workspace_bytes(
      mark_count : Int32,
      logical_read_bytes : UInt64 = @logical_read_bytes,
    ) : UInt64
      marks = mark_count.to_u64
      slots = @physical_stream_names.size.to_u64
      shards = checked_multiply(marks, slots)

      # Keep this conservative across retained-window and detached-normalizer
      # paths. Four full payload copies bound the peak construction/consumption
      # chain, including transient allocator overlap, without claiming RSS.
      bytes = checked_multiply(logical_read_bytes, 4_u64)

      shard_owner = checked_add(
        instance_sizeof(CompactPartPhysicalShard).to_u64,
        checked_add(sizeof(Pointer(CompactPartPhysicalShard)).to_u64, instance_sizeof(String).to_u64),
      )
      bytes = checked_add(bytes, checked_multiply(checked_multiply(shards, shard_owner), 4_u64))

      granule_owner = checked_add(
        instance_sizeof(CompactPartPhysicalGranule).to_u64,
        checked_add(instance_sizeof(Array(CompactPartPhysicalShard)).to_u64,
          sizeof(Pointer(CompactPartPhysicalGranule)).to_u64),
      )
      bytes = checked_add(bytes, checked_multiply(checked_multiply(marks, granule_owner), 4_u64))
      bytes = checked_add(
        bytes,
        checked_multiply(
          checked_multiply(shards, sizeof(Pointer(CompactPartPhysicalShard)).to_u64),
          4_u64,
        ),
      )

      # Slot/name snapshots are created even for a zero-mark window.
      bytes = checked_add(
        bytes,
        checked_multiply(slots, checked_add(instance_sizeof(CompactPhysicalSlot).to_u64,
          sizeof(Pointer(CompactPhysicalSlot)).to_u64)),
      )
      @physical_stream_names.each do |name|
        bytes = checked_add(bytes, checked_multiply(string_owner_bytes(name), marks + 1_u64))
      end
      bytes
    end

    # Static Compact's exact root LC<String> plan is limited to a scan whose
    # other selected lanes are direct UInt64 carriers. Besides retained plan
    # state, this upper bound reserves the largest possible lazy gather: one
    # logical payload term for the index lane, one for selected String bytes,
    # and per-key cache slots/String headers. The table charges result row
    # references separately before gathering. This lets workspace fallback
    # happen before any full-grid payload read.
    def low_cardinality_string_scan_plan_workspace_upper_bound : UInt64
      require_low_cardinality_string_scan_profile!
      marks = @mark_count.to_u64
      key_cap = @limits.max_nodes.to_u64 < @limits.max_elements.to_u64 ? @limits.max_nodes.to_u64 : @limits.max_elements.to_u64
      key_cap = @logical_read_bytes if @logical_read_bytes < key_cap
      bytes = checked_multiply(@logical_read_bytes, 2_u64)
      bytes = checked_add(bytes, checked_multiply(marks, 128_u64))
      per_key_peak = sizeof(Bytes).to_u64
      per_key_peak = checked_add(per_key_peak, sizeof(Pointer(String?)).to_u64)
      per_key_peak = checked_add(per_key_peak, (instance_sizeof(String) + 1).to_u64)
      bytes = checked_add(bytes, checked_multiply(key_cap, per_key_peak))
      checked_add(bytes, 1_024_u64)
    end

    # Conservative peak for the complete physical window and normalizer lane
    # builders. The caller combines this with retained plan state before
    # reading, so a workspace-only ineligibility falls back without charging
    # a second transport attempt.
    def low_cardinality_string_scan_build_workspace_upper_bound : UInt64?
      require_low_cardinality_string_scan_profile!
      setup_workspace = @normalizer.setup_workspace_upper_bound || return nil
      normalizer_peak = physical_window_workspace_bytes(@mark_count)
      normalizer_peak = checked_add(normalizer_peak, checked_multiply(@logical_read_bytes, 5_u64))
      normalizer_peak = checked_add(normalizer_peak, checked_multiply(@mark_count.to_u64, 256_u64))
      normalizer_peak = checked_add(normalizer_peak, setup_workspace)
      normalizer_peak = checked_add(normalizer_peak, 4_096_u64)

      plan_peak = checked_add(
        low_cardinality_string_scan_plan_workspace_upper_bound,
        checked_add(
          checked_add(@logical_read_bytes, setup_workspace),
          checked_add(
            checked_add(
              checked_multiply(@mark_count.to_u64, 256_u64),
              checked_multiply(key_count_upper_bound, 64_u64),
            ),
            4_096_u64,
          ),
        ),
      )
      normalizer_peak > plan_peak ? normalizer_peak : plan_peak
    end

    # Upper bound for one lazily materialized LC mark after the complete plan
    # has been published. Dictionary entries and copied key bytes are bounded
    # by the complete normalized input; row references and copied String
    # headers are bounded by the largest parent mark.
    def low_cardinality_string_scan_mark_workspace_upper_bound : UInt64
      require_low_cardinality_string_scan_profile!
      rows = @mark_row_counts.max || 0_u64
      key_count = key_count_upper_bound
      materialized_key_count = rows < key_count ? rows : key_count

      bytes = instance_sizeof(Array(String)).to_u64
      bytes = checked_add(bytes, checked_multiply(rows, sizeof(Pointer(String)).to_u64))
      bytes = checked_add(bytes, sizeof(Slice(String?)).to_u64)
      bytes = checked_add(bytes, checked_multiply(key_count, sizeof(Pointer(String?)).to_u64))
      bytes = checked_add(bytes,
        checked_multiply(materialized_key_count, (instance_sizeof(String) + 1).to_u64))
      checked_add(bytes, @logical_read_bytes)
    end

    private def key_count_upper_bound : UInt64
      count = @limits.max_nodes.to_u64 < @limits.max_elements.to_u64 ? @limits.max_nodes.to_u64 : @limits.max_elements.to_u64
      @logical_read_bytes < count ? @logical_read_bytes : count
    end

    # Prepare the complete schedule from one authenticated physical snapshot.
    # The returned plan owns the normalized index lane and borrows its key
    # slices. Later mark callbacks do not re-open or reparse the LC lanes.
    def low_cardinality_string_scan_context : CompactPartPhysicalContext
      require_low_cardinality_string_scan_profile!
      @context
    end

    def prepare_low_cardinality_string_scan_plan(
      workspace_observer : Proc(UInt64, Nil),
      transport_budget : CompressedStreamBudget? = nil,
      retained_mapping : CompactRetainedDataMapping? = nil,
    ) : {BinaryLowCardinalityStringScanPlan, File::Info}
      require_low_cardinality_string_scan_profile!
      source_info = data_file_info
      if mapping = retained_mapping
        mapping.validate_context!(@context.data_path, @context.data_size)
        mapping.validate_expected_source_info!(source_info)
      end
      codec_budget = BinaryCodecBudget.new(@limits)
      normalized, rows, _ = read_normalized_window(
        0,
        @mark_count,
        codec_budget,
        workspace_observer,
        transport_budget,
        retained_mapping,
      )
      unless rows == @mark_row_counts
        raise CorruptPartError.new("Compact LowCardinality scan plan has a mismatched parent mark grid")
      end
      plan = BinaryLowCardinalityStorageDecoder.prepare_root_string_scan_plan(
        @type,
        normalized,
        rows,
        codec_budget,
      )
      current_info = data_file_info
      unless source_info.same_file?(current_info) &&
             source_info.size == current_info.size &&
             source_info.modification_time == current_info.modification_time
        raise CorruptPartError.new("Compact data source changed while preparing LowCardinality scan plan")
      end
      retained_mapping.try(&.validate_expected_source_info!(source_info))
      {plan, source_info}
    end

    # Recheck the data file at callback boundaries while this scan-local plan
    # borrows its authenticated snapshot. Full frame checksums were verified
    # during preparation; size and mtime detect ordinary in-place/replacement
    # changes without decompressing the complete grid again.
    def validate_low_cardinality_string_scan_source!(expected_info : File::Info) : Nil
      current_info = data_file_info
      unless expected_info.same_file?(current_info) &&
             expected_info.size == current_info.size &&
             expected_info.modification_time == current_info.modification_time
        raise CorruptPartError.new("Compact data source changed during LowCardinality scan")
      end
      nil
    end

    private def validate_selection!(first_mark : Int, mark_count : Int) : Nil
      first = first_mark.to_i128
      count = mark_count.to_i128
      total = @mark_count.to_i128
      if first < 0 || first > total || count < 0 || count > total - first
        raise ArgumentError.new("Compact selected mark range is outside the physical grid")
      end
      nil
    end

    private def require_low_cardinality_string_scan_profile! : Nil
      unless @projection_aggregate_descriptor.nil? &&
             @schema_declaration == "LowCardinality(String)" &&
             @type.name == "LowCardinality(String)"
        raise UnsupportedFormatError.new("Compact scan plan requires exact root LowCardinality(String)")
      end
      nil
    end

    private def data_file_info : File::Info
      path = @context.data_path
      info = File.info?(path, follow_symlinks: false) ||
             raise(CorruptPartError.new("Compact data source is missing or inaccessible"))
      unless info.type.file? && info.size == @context.data_size
        raise CorruptPartError.new("Compact data source size or file type changed during LowCardinality scan")
      end
      info
    rescue ex : IO::Error
      raise CorruptPartError.new(ex.message || "cannot inspect Compact data source")
    end

    private def selected_rows(first_mark : Int, count : Int) : Array(UInt64)
      Array(UInt64).new(count) { |index| @mark_row_counts[first_mark + index] }
    end

    private def copy_strings(values : Array(String)) : Array(String)
      values.map { |value| String.new(value.to_slice) }
    end

    private def string_array_bytes(values : Array(String)) : UInt64
      bytes = instance_sizeof(Array(String)).to_u64
      bytes = checked_add(bytes, checked_multiply(values.size.to_u64, sizeof(Pointer(String)).to_u64))
      values.each { |value| bytes = checked_add(bytes, string_owner_bytes(value)) }
      bytes
    end

    private def string_owner_bytes(value : String) : UInt64
      checked_add(instance_sizeof(String).to_u64, checked_add(value.bytesize.to_u64, 1_u64))
    end

    private def checked_add(left : UInt64, right : UInt64) : UInt64
      raise BoundsError.new("Compact reader workspace charge overflows UInt64") if right > UInt64::MAX - left
      left + right
    end

    private def checked_multiply(left : UInt64, right : UInt64) : UInt64
      if left > 0_u64 && right > UInt64::MAX // left
        raise BoundsError.new("Compact reader workspace charge overflows UInt64")
      end
      left * right
    end
  end
end
