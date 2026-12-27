module CrystalClick
  # Direct reader for one static root JSON column in a plain Compact part.
  # The bounded checkpoints admit named mrk4 MAP/ADVANCED_CHUNKED events and
  # one unlabelled mrk3 MAP root tape. Each validates the complete selected
  # mark grid at EOF before decoding any ObjectDocument value.
  class CompactStaticJsonBulkColumnReader
    getter row_count : UInt64
    getter mark_count : Int32
    getter ordinary_profile : BinaryBulkProfile
    getter logical_read_bytes : UInt64

    @part_path : String
    @column_name : String
    @type : BinaryDataType
    @limits : BinaryCodecLimits
    @transport_limits : CompressedStreamLimits
    @codec_budget : BinaryCodecBudget?
    @transport_budget : CompressedStreamBudget?
    @context : CompactPartPhysicalContext
    @serialization_profile : CompactSerializationProfile
    @manifest : CompactStaticJsonSiteManifest
    @mark_row_counts : Array(UInt64)
    @schema_declaration : String
    @source_declaration : String
    @physical_stream_names : Array(String)
    @selected_checksum_names : Array(String)
    @admission_source_files : Array(CompactStaticJsonPartFileFingerprint)
    @prepared_context : CompactStaticJsonPreparedContext?
    @frozen_event_names : Array(String)?
    @advanced_layout : Bool?

    def self.open(
      part_path : String,
      column_name : String,
      expected_type : BinaryDataType,
      limits : BinaryCodecLimits = BinaryBulkCodec::DEFAULT_LIMITS,
      transport_limits : CompressedStreamLimits = CompressedStreamLimits.new,
      codec_budget : BinaryCodecBudget? = nil,
      transport_budget : CompressedStreamBudget? = nil,
    ) : CompactStaticJsonBulkColumnReader
      new(part_path, column_name, expected_type, limits, transport_limits, codec_budget, transport_budget)
    end

    private def initialize(
      part_path : String,
      column_name : String,
      @type : BinaryDataType,
      @limits : BinaryCodecLimits,
      @transport_limits : CompressedStreamLimits,
      codec_budget : BinaryCodecBudget?,
      transport_budget : CompressedStreamBudget?,
    )
      StorageReadBudgetValidator.validate!(
        codec_budget,
        transport_budget,
        @limits,
        @transport_limits,
        "Compact static JSON codec budget differs from its read limits",
        "Compact static JSON transport budget differs from its read limits",
      )
      @codec_budget = codec_budget
      @transport_budget = transport_budget

      unless @type.tag == BinaryDataType::TAG_JSON
        raise UnsupportedFormatError.new("Compact static JSON reader requires a root JSON declaration")
      end
      if column_name.empty? || column_name.bytesize > WidePartTable::MAX_COLUMN_NAME_BYTES
        raise ArgumentError.new("Compact static JSON column name is empty or exceeds its bound")
      end

      @part_path = File.expand_path(part_path)
      @column_name = String.new(column_name.to_slice)
      name_budget = codec_budget || BinaryCodecBudget.new(@limits)
      name_bounds = BinaryTypeNameBudget.measure(@type, name_budget)
      canonical = BinaryTypeNameBudget.materialize(@type, name_budget, name_bounds)
      name_budget.ensure_wire_bytes(canonical.bytesize.to_u64)
      name_budget.charge_wire_bytes(canonical.bytesize.to_u64)
      @schema_declaration = String.new(canonical.to_slice)
      @source_declaration = String.new(canonical.to_slice)

      operation_transport_budget = transport_budget || CompressedStreamBudget.new(@transport_limits)
      @transport_budget = operation_transport_budget
      @context = CompactPartPhysicalContext.open(@part_path, operation_transport_budget)
      unless @context.mode.mrk3? || @context.mode.mrk4?
        raise UnsupportedFormatError.new("Compact static JSON reader requires plain mrk3 or mrk4 marks")
      end
      if @context.row_count == 0_u64 || @context.row_count > WidePartTable::MAX_TOTAL_ROWS
        raise CorruptPartError.new("Compact static JSON row count is outside the typed reader bound")
      end

      physical_columns = @context.columns
      source_type = physical_columns.find { |name, _| name == @column_name }.try(&.[1])
      unless source_type == canonical
        raise CorruptPartError.new("Compact static JSON declaration differs from columns.txt")
      end

      @serialization_profile = CompactSerializationProfile.open(
        @part_path,
        physical_columns,
        @column_name,
        @type,
        @context.row_count,
        operation_transport_budget,
      )
      @ordinary_profile = @serialization_profile.ordinary_profile
      @manifest = CompactStaticJsonSiteManifest.new(@column_name, @type)

      selected_slots = @context.physical_roster.select { |slot| slot.column_name == @column_name }
      if selected_slots.empty?
        raise CorruptPartError.new("Compact static JSON column has no physical callback slots")
      end
      if @context.mode.mrk4?
        names = selected_slots.map do |slot|
          slot.stream_name || raise(CorruptPartError.new("Compact mrk4 static JSON callback has no stream name"))
        end
        seen_names = Set(String).new
        names.each do |name|
          unless seen_names.add?(name)
            raise CorruptPartError.new("Compact static JSON physical callback roster is duplicated")
          end
        end
        @physical_stream_names = copy_strings(names)
      else
        unless selected_slots.size == 1 && selected_slots[0].stream_name.nil?
          raise CorruptPartError.new("Compact mrk3 JSON column is not one unlabelled physical tape")
        end
        @physical_stream_names = [] of String
      end

      @mark_row_counts = @context.mark_row_counts
      if @mark_row_counts.empty? || @mark_row_counts.size > WidePartTable::MAX_MARKS_PER_READER
        raise CorruptPartError.new("Compact static JSON mark count is outside the reader bound")
      end
      total_rows = 0_u64
      @mark_row_counts.each do |rows|
        if rows == 0_u64 || rows > WidePartTable::MAX_MARK_ROWS ||
           rows > WidePartTable::MAX_TOTAL_ROWS - total_rows
          raise CorruptPartError.new("Compact static JSON mark rows are outside the reader bound")
        end
        total_rows += rows
      end
      unless total_rows == @context.row_count
        raise CorruptPartError.new("Compact static JSON mark grid differs from its part row count")
      end

      @row_count = @context.row_count
      @mark_count = @mark_row_counts.size.to_i32
      @selected_checksum_names = ["data.bin", @context.marks_name]
      @logical_read_bytes = @context.logical_bytes_for(@column_name)
      @admission_source_files = if @context.mode.mrk4? && advanced_shared_plan_candidate?
                                  CompactStaticJsonAdvancedPartPlan.capture_source_files(
                                    @part_path,
                                    @context.marks_name,
                                    @transport_limits,
                                  )
                                else
                                  [] of CompactStaticJsonPartFileFingerprint
                                end
      @prepared_context = nil
      @frozen_event_names = nil
      @advanced_layout = nil
    end

    def schema_declaration : String
      String.new(@schema_declaration.to_slice)
    end

    # :nodoc:
    def codec_limits : BinaryCodecLimits
      @limits
    end

    # Build the one shared Advanced MRK4 plan for this exact reader selection.
    # Other layouts complete their established legacy full-grid validation
    # and return nil so callers keep the old route.
    def prepare_advanced_part_plan(
      workspace_observer : Proc(UInt64, Nil),
      extra_uint64_columns : Array(String),
    ) : CompactStaticJsonAdvancedPartPlan?
      unless @context.mode.mrk4? && @codec_budget.nil? && advanced_shared_plan_candidate?
        # Preserve the serial schedule gate and its existing prepared state
        # for ordinary layouts and readers with a caller-owned codec budget.
        budget = @codec_budget || BinaryCodecBudget.new(@limits)
        read_marks_with_budget(0, 0, budget, workspace_observer)
        return nil
      end

      names = extra_uint64_columns.map { |name| String.new(name.to_slice) }
      if names.uniq.size != names.size || names.any?(&.empty?)
        raise ArgumentError.new("Compact Advanced plan companion selection is empty or duplicated")
      end
      names.each do |name|
        declaration = @context.columns.find { |column, _type| column == name }.try(&.[1])
        unless declaration == "UInt64"
          raise UnsupportedFormatError.new("Compact Advanced plan companion must be a UInt64 column")
        end
        @context.validate_uint64_single_callback_spans!(name, PhysicalStreamName.escape(name))
      end

      capture_workspace = shared_capture_workspace_bytes(names)
      workspace_observer.call(checked_add(retained_workspace_bytes, capture_workspace))
      capture = CompactPartPhysicalWindowCapture.read_complete_columns(@context, @column_name, names)
      budget = BinaryCodecBudget.new(@limits)
      owners = ensure_prepared!(budget, workspace_observer, publish_advanced_state: false, window_capture: capture)
      unless owners
        # MAP is outside the shared-plan route. The complete pass above also
        # published the legacy prepared context; preserve that exact path.
        return nil
      end

      current_files = CompactStaticJsonAdvancedPartPlan.capture_source_files(
        @part_path,
        @context.marks_name,
        @transport_limits,
      )
      unless same_source_file_fingerprints?(@admission_source_files, current_files)
        raise CorruptPartError.new("Compact Advanced plan metadata changed since reader admission")
      end
      plan = CompactStaticJsonAdvancedPartPlan.build(
        self,
        @part_path,
        @context.data_path,
        @context.data_size,
        @transport_limits,
        @context.frame_index,
        current_files,
        capture,
        owners,
        @mark_row_counts,
        names,
        budget,
      )
      plan.validate_source!
      workspace_observer.call(checked_add(retained_workspace_bytes, plan.retained_workspace_bytes))
      plan
    end

    # :nodoc:
    # Evaluates a direct root UInt64 predicate before reading any root JSON
    # spans. Only matching absolute marks enter sparse JSON preparation.
    def prepare_filtered_advanced_json_scan(
      workspace_observer : Proc(UInt64, Nil),
      filter_column : String,
      predicate : Proc(UInt64, Bool),
      verify_copy_data : Bool = false,
      copy_workspace : ObjectSharedAdvancedCopyWorkspace? = nil,
    ) : CompactFilteredJsonPartPlan
      unless @context.mode.mrk4? && @codec_budget.nil? && advanced_shared_plan_candidate?
        raise UnsupportedFormatError.new("filtered Compact JSON scans require an Advanced MRK4 root Object")
      end
      if filter_column.empty? || filter_column == @column_name
        raise ArgumentError.new("filtered Compact JSON scan requires a distinct UInt64 column")
      end
      unless @context.columns.find { |column, _type| column == filter_column }.try(&.[1]) == "UInt64"
        raise UnsupportedFormatError.new("filtered Compact JSON predicate column must be UInt64")
      end
      @context.validate_uint64_single_callback_spans!(filter_column, PhysicalStreamName.escape(filter_column))

      current_files = CompactStaticJsonAdvancedPartPlan.capture_source_files(
        @part_path,
        @context.marks_name,
        @transport_limits,
      )
      unless same_source_file_fingerprints?(@admission_source_files, current_files)
        raise CorruptPartError.new("Compact filtered JSON metadata changed since reader admission")
      end

      base_workspace = retained_workspace_bytes
      decode_workspace = nil.as(CompressedBlock::DecodeWorkspace?)
      decode_workspace = CompressedBlock::DecodeWorkspace.new
      decode_workspace_workspace = decode_workspace_workspace_bytes(decode_workspace)
      filter_logical_bytes = @context.logical_bytes_for(filter_column)
      workspace_observer.call(checked_add(
        checked_add(base_workspace, decode_workspace_workspace),
        filter_capture_workspace_bytes(filter_column, filter_logical_bytes),
      ))
      filter_capture = CompactPartPhysicalWindowCapture.read_complete_columns_for_reader(
        @context,
        filter_column,
        [] of String,
        decode_workspace.not_nil!,
      )
      filter_capture_workspace = filter_capture.retained_workspace_bytes
      decode_workspace_workspace = decode_workspace_workspace_bytes(decode_workspace)
      workspace_observer.call(checked_add(
        checked_add(base_workspace, filter_capture_workspace),
        decode_workspace_workspace,
      ))

      mark_indices = [] of Int32
      row_indices = [] of Array(Int32)
      part_row_offsets = [] of UInt64
      selected_rows = 0_u64
      selected_mark_rows = 0_u64
      current_offset = 0_u64
      @mark_count.times do |mark|
        rows = @mark_row_counts[mark]
        unless filter_capture.root_mark_shard_count_at(mark) == 1
          raise CorruptPartError.new("Compact UInt64 filter capture has more than one physical slot")
        end
        key_bytes = filter_capture.root_mark_shard_bytes_for_reader(mark, 0)
        expected_bytes = checked_multiply(rows, sizeof(UInt64).to_u64)
        unless key_bytes.size.to_u64 == expected_bytes
          raise CorruptPartError.new("Compact UInt64 filter mark width differs from its row grid")
        end
        unless filter_capture.root_mark_row_offset(mark) == current_offset
          raise CorruptPartError.new("Compact UInt64 filter capture differs from its row-offset grid")
        end

        matching_rows = [] of Int32
        rows.to_i.times do |row|
          value = IO::ByteFormat::LittleEndian.decode(
            UInt64,
            key_bytes[row * sizeof(UInt64), sizeof(UInt64)],
          )
          if predicate.call(value)
            projected_mark_count = mark_indices.size + (matching_rows.empty? ? 1 : 0)
            projected_row_count = checked_add(selected_rows, matching_rows.size.to_u64 + 1_u64)
            workspace_observer.call(checked_add(
              checked_add(
                checked_add(base_workspace, filter_capture_workspace),
                decode_workspace_workspace,
              ),
              filtered_selection_workspace_bytes(projected_mark_count.to_u64, projected_row_count, 0_u64),
            ))
            matching_rows << row.to_i32
          end
        end
        unless matching_rows.empty?
          mark_indices << mark.to_i32
          row_indices << matching_rows
          part_row_offsets << current_offset
          selected_rows = checked_add(selected_rows, matching_rows.size.to_u64)
          selected_mark_rows = checked_add(selected_mark_rows, rows)
        end
        if rows > UInt64::MAX - current_offset
          raise CorruptPartError.new("Compact filtered JSON row offset overflows")
        end
        current_offset += rows
      end
      unless current_offset == @row_count
        raise CorruptPartError.new("Compact filtered JSON key grid differs from the part row count")
      end

      key_frames = filter_capture.authenticated_frames
      validate_filtered_source!(key_frames)
      if mark_indices.empty?
        plan = CompactFilteredJsonPartPlan.new(
          self,
          nil,
          filter_column,
          mark_indices,
          row_indices,
          part_row_offsets,
          filter_capture,
        )
        active_workspace = checked_add(base_workspace, plan.retained_workspace_bytes)
        active_workspace = checked_add(active_workspace, filter_capture_workspace)
        active_workspace = checked_add(active_workspace, decode_workspace_workspace)
        active_workspace = checked_add(active_workspace,
          filtered_selection_workspace_bytes(0_u64, 0_u64, 0_u64))
        active_workspace = checked_add(active_workspace,
          source_file_fingerprint_array_workspace_bytes(current_files))
        workspace_observer.call(active_workspace)
        decode_workspace = nil
        return plan
      end

      selected_logical_bytes = @context.selected_logical_bytes_for(@column_name, mark_indices)
      json_capture_workspace = physical_window_workspace_bytes_for(
        selected_logical_bytes,
        @physical_stream_names.size.to_u64,
        @physical_stream_names,
        mark_indices.size.to_u64,
      )
      json_capture_workspace = checked_add(
        json_capture_workspace,
        frame_fingerprint_workspace_bytes(@context.frame_index.frames.size.to_u64),
      )
      selection_workspace = filtered_selection_workspace_bytes(mark_indices.size.to_u64, selected_rows, 0_u64)
      workspace_observer.call(checked_add(
        checked_add(retained_workspace_bytes, decode_workspace_workspace),
        checked_add(
          filter_capture.retained_workspace_bytes,
          checked_add(selection_workspace, json_capture_workspace),
        ),
      ))

      omitted_data_names = verify_copy_data ? [] of String : CompactPartPhysicalWindowCapture.root_advanced_data_stream_names(@manifest.physical_prefix)
      json_capture = CompactPartPhysicalWindowCapture.read_selected_column_for_reader(
        @context,
        @column_name,
        mark_indices,
        decode_workspace.not_nil!,
        omit_stream_names: omitted_data_names,
      )
      decode_workspace_workspace = decode_workspace_workspace_bytes(decode_workspace)
      workspace_observer.call(checked_add(
        checked_add(
          checked_add(retained_workspace_bytes, filter_capture_workspace),
          decode_workspace_workspace,
        ),
        checked_add(
          json_capture.retained_workspace_bytes,
          selection_workspace,
        ),
      ))
      decode_workspace = nil
      sparse_extra_workspace = checked_add(filter_capture_workspace, selection_workspace)
      sparse_observer = ->(workspace : UInt64) do
        workspace_observer.call(checked_add(workspace, sparse_extra_workspace))
        nil
      end
      budget = BinaryCodecBudget.new(@limits)
      owners = ensure_prepared!(
        budget,
        sparse_observer,
        publish_advanced_state: false,
        window_capture: json_capture,
        selected_mark_indices: mark_indices,
        verify_copy_data: verify_copy_data,
        copy_workspace: copy_workspace,
      )
      unless owners
        raise UnsupportedFormatError.new("selected Compact JSON mark does not use the Advanced shared layout")
      end

      plan_build_workspace = checked_add(base_workspace, filter_capture_workspace)
      plan_build_workspace = checked_add(plan_build_workspace, json_capture_workspace)
      plan_build_workspace = checked_add(plan_build_workspace, selection_workspace)
      plan_build_workspace = checked_add(plan_build_workspace, advanced_request_workspace_bytes(owners))
      plan_build_workspace = checked_add(plan_build_workspace,
        source_file_fingerprint_array_workspace_bytes(current_files))
      plan_build_workspace = checked_add(plan_build_workspace, selection_workspace)
      plan_build_workspace = checked_add(plan_build_workspace,
        filtered_advanced_plan_build_workspace_bytes(
          owners.size.to_u64,
          mark_indices.size.to_u64,
          selected_mark_rows,
          current_files,
          @context.frame_index.frames.size.to_u64,
          filter_column,
        ))
      workspace_observer.call(plan_build_workspace)

      json_plan = CompactStaticJsonAdvancedPartPlan.build(
        self,
        @part_path,
        @context.data_path,
        @context.data_size,
        @transport_limits,
        @context.frame_index,
        current_files,
        json_capture,
        owners,
        @mark_row_counts,
        [filter_column] of String,
        budget,
        mark_indices,
        filter_capture,
      )
      json_plan.validate_source!
      plan = CompactFilteredJsonPartPlan.new(
        self,
        json_plan,
        filter_column,
        mark_indices,
        row_indices,
        part_row_offsets,
        filter_capture,
      )
      active_workspace = checked_add(base_workspace, plan.retained_workspace_bytes)
      active_workspace = checked_add(active_workspace, filter_capture_workspace)
      active_workspace = checked_add(active_workspace, json_capture_workspace)
      active_workspace = checked_add(active_workspace, selection_workspace)
      active_workspace = checked_add(active_workspace, owner_reference_array_workspace_bytes(owners))
      active_workspace = checked_add(active_workspace,
        source_file_fingerprint_array_workspace_bytes(current_files))
      workspace_observer.call(active_workspace)
      plan
    end

    # :nodoc:
    def validate_advanced_part_plan!(
      plan : CompactStaticJsonAdvancedPartPlan,
      extra_uint64_columns : Array(String),
    ) : Nil
      plan.validate_reader!(self)
      unless plan.companion_columns == extra_uint64_columns
        raise CorruptPartError.new("Compact Advanced plan differs from its companion selection")
      end
      nil
    end

    # :nodoc:
    # Binds a key-only receipt to this root reader and exact physical context.
    def validate_filter_capture!(
      capture : CompactPartPhysicalWindowCapture,
      filter_column : String,
    ) : Nil
      capture.validate_physical!(@context)
      unless !capture.sparse? && capture.column_name == filter_column &&
             @context.columns.find { |column, _type| column == filter_column }.try(&.[1]) == "UInt64"
        raise CorruptPartError.new("Compact filtered source capture differs from its admitted UInt64 column")
      end
      @context.validate_uint64_single_callback_spans!(filter_column, PhysicalStreamName.escape(filter_column))
      nil
    end

    # :nodoc:
    # Revalidates the admitted metadata and only the authenticated frame set
    # that determined the filter result.
    def validate_filtered_source!(frames : Array(CompressedFrameFingerprint)) : Nil
      current_files = CompactStaticJsonAdvancedPartPlan.capture_source_files(
        @part_path,
        @context.marks_name,
        @transport_limits,
      )
      unless same_source_file_fingerprints?(@admission_source_files, current_files)
        raise CorruptPartError.new("Compact filtered JSON source metadata changed after predicate evaluation")
      end
      CompressedMarkReader.validate_frame_fingerprints!(
        @context.data_path,
        @context.data_size,
        frames,
        @transport_limits,
        @context.frame_index,
      )
      nil
    end

    def source_declaration : String
      String.new(@source_declaration.to_slice)
    end

    def mark_row_counts : Array(UInt64)
      @mark_row_counts.dup
    end

    def mark_row_count_at(mark_index : Int) : UInt64
      unless mark_index >= 0 && mark_index < @mark_count
        raise ArgumentError.new("Compact static JSON mark is outside the physical grid")
      end
      @mark_row_counts[mark_index]
    end

    def physical_stream_names : Array(String)
      copy_strings(@physical_stream_names)
    end

    def selected_checksum_names : Array(String)
      copy_strings(@selected_checksum_names)
    end

    def prepared_context : CompactStaticJsonPreparedContext
      @prepared_context || raise(ArgumentError.new("Compact static JSON reader has not completed EOF-first preparation"))
    end

    # :nodoc:
    # Internal scan reservation seam. Only Advanced is eligible because its
    # selected-mark read reauthenticates the whole source grid before decode.
    def prepared_advanced_context : CompactStaticJsonPreparedContext?
      return nil unless @advanced_layout == true
      @prepared_context
    end

    def retained_grid_workspace_bytes : UInt64
      @context.retained_grid_workspace_bytes
    end

    # Logical retained-owner estimate, not allocator capacity or RSS. During
    # preparation/decoding the observer receives conservative physical-window,
    # framer, prefix/stream and output estimates at named phase boundaries,
    # not a complete decoder-internal transient peak or predecode byte ceiling.
    def retained_workspace_bytes : UInt64
      bytes = instance_sizeof(CompactStaticJsonBulkColumnReader).to_u64
      bytes = checked_add(bytes, @context.retained_workspace_bytes)
      bytes = checked_add(bytes, retained_grid_workspace_bytes)
      bytes = checked_add(bytes, instance_sizeof(CompactSerializationProfile).to_u64)
      bytes = checked_add(bytes, instance_sizeof(CompactStaticJsonSiteManifest).to_u64)
      bytes = checked_add(bytes, instance_sizeof(BinaryDataType).to_u64)
      bytes = checked_add(bytes, string_owner_bytes(@part_path))
      bytes = checked_add(bytes, string_owner_bytes(@column_name))
      bytes = checked_add(bytes, string_owner_bytes(@schema_declaration))
      bytes = checked_add(bytes, string_owner_bytes(@source_declaration))
      bytes = checked_add(bytes, string_owner_bytes(@manifest.column_name))
      bytes = checked_add(bytes, string_owner_bytes(@manifest.physical_prefix))
      bytes = checked_add(bytes, string_owner_bytes(@manifest.callback_prefix))
      bytes = checked_add(bytes, string_array_bytes(@physical_stream_names))
      bytes = checked_add(bytes, string_array_bytes(@selected_checksum_names))
      bytes = checked_add(bytes, instance_sizeof(Array(CompactStaticJsonPartFileFingerprint)).to_u64)
      bytes = checked_add(bytes,
        checked_multiply(@admission_source_files.size.to_u64, sizeof(CompactStaticJsonPartFileFingerprint).to_u64))
      @admission_source_files.each { |fingerprint| bytes = checked_add(bytes, string_owner_bytes(fingerprint.name)) }
      bytes = checked_add(bytes, instance_sizeof(Array(UInt64)).to_u64)
      bytes = checked_add(bytes, checked_multiply(@mark_row_counts.size.to_u64, sizeof(UInt64).to_u64))
      if prepared = @prepared_context
        bytes = checked_add(bytes, prepared.retained_workspace_bytes)
      end
      if events = @frozen_event_names
        bytes = checked_add(bytes, string_array_bytes(events))
      end
      bytes
    end

    # Validate and freeze all selected marks even for an empty selection at
    # physical EOF. ObjectDocument values are decoded only after this finishes.
    def read_marks(first_mark : Int, mark_count : Int) : Array(Array(ObjectDocument))
      no_workspace_observer = ->(_workspace_bytes : UInt64) { nil }
      read_marks(first_mark, mark_count, no_workspace_observer)
    end

    def read_marks(
      first_mark : Int,
      mark_count : Int,
      workspace_observer : Proc(UInt64, Nil),
    ) : Array(Array(ObjectDocument))
      request_budget = @codec_budget || BinaryCodecBudget.new(@limits)
      read_marks_with_budget(first_mark, mark_count, request_budget, workspace_observer)
    end

    # Internal composition seam for the recursive SCV reader. One explicit
    # request budget covers Object decoding and its enclosing wrapper-shape
    # precharge; an explicitly-budgeted reader cannot be rebound to a foreign
    # operation. An implicit reader may share a caller-owned same-limits read
    # budget without changing the public read_marks fresh-budget behavior.
    def read_marks_with_budget(
      first_mark : Int,
      mark_count : Int,
      request_budget : BinaryCodecBudget,
      workspace_observer : Proc(UInt64, Nil),
      assembly_workspace : ObjectDocumentDecodeWorkspace? = nil,
      advanced_part_plan : CompactStaticJsonAdvancedPartPlan? = nil,
    ) : Array(Array(ObjectDocument))
      if request_budget.writing?
        raise ArgumentError.new("Compact static JSON read requires a read-direction codec budget")
      end
      unless request_budget.limits == @limits
        raise ArgumentError.new("Compact static JSON request budget differs from its read limits")
      end
      if explicit_budget = @codec_budget
        unless explicit_budget.same?(request_budget)
          raise ArgumentError.new("Compact static JSON read requires its explicitly supplied budget operation")
        end
      end
      validate_selection!(first_mark, mark_count)
      advanced_marks = nil.as(Array(CompactStaticJsonAdvancedPreparedMark)?)
      prepared = nil.as(CompactStaticJsonPreparedContext?)
      if plan = advanced_part_plan
        plan.validate_reader!(self)
        unless plan.mark_count == @mark_count
          raise CorruptPartError.new("Compact Advanced plan mark grid differs from its root reader")
        end
        plan.replay_preparation_budget!(request_budget)
      else
        if @advanced_layout == true || @prepared_context.nil?
          advanced_marks = ensure_prepared!(request_budget, workspace_observer)
        end
        prepared = @prepared_context || raise(CorruptPartError.new("Compact static JSON prepared context is missing"))
      end
      selected_rows = selected_rows(first_mark, mark_count)
      advanced_layout = plan ? true : @advanced_layout
      if advanced_layout.nil?
        raise CorruptPartError.new("Compact static JSON layout was not prepared")
      end
      advanced_layout = advanced_layout.not_nil!
      request_owner_bytes = if plan
                              0_u64
                            elsif advanced_layout
                              owners = advanced_marks || raise(CorruptPartError.new("Advanced Compact request owners are missing"))
                              advanced_request_workspace_bytes(owners)
                            else
                              0_u64
                            end
      output_reservation = checked_add(
        instance_sizeof(Array(Array(ObjectDocument))).to_u64,
        checked_add(
          checked_multiply(mark_count.to_u64, sizeof(Pointer(Array(ObjectDocument))).to_u64),
          checked_multiply(selected_rows, sizeof(Pointer(ObjectDocument)).to_u64),
        ),
      )
      plan_workspace = plan.try(&.retained_workspace_bytes) || 0_u64
      workspace_observer.call(checked_add(retained_workspace_bytes,
        checked_add(plan_workspace, checked_add(request_owner_bytes, output_reservation))))

      output = Array(Array(ObjectDocument)).new(mark_count)
      mark_count.times do |selection_index|
        mark_index = first_mark + selection_index
        documents = if advanced_layout
                      owner_observer = ->(owner_bytes : UInt64) do
                        active = checked_add(retained_workspace_bytes, request_owner_bytes)
                        active = checked_add(active, plan_workspace)
                        active = checked_add(active, documents_workspace_bytes(output))
                        workspace_observer.call(checked_add(active, owner_bytes))
                        nil
                      end
                      if shared_plan = plan
                        shared_plan.decode_mark_with_budget(
                          mark_index,
                          request_budget,
                          owner_observer,
                          assembly_workspace,
                        )
                      else
                        owners = advanced_marks || raise(CorruptPartError.new("Advanced Compact request owners are missing"))
                        owner = owners[mark_index]?
                        expected_rows = prepared.not_nil!.mark_row_count_at(mark_index)
                        unless owner && owner.logical_row_count == expected_rows
                          raise CorruptPartError.new("Advanced Compact prepared mark differs from the validated row grid")
                        end
                        owner.decode_with_budget(request_budget, owner_observer, assembly_workspace)
                      end
                    else
                      context = prepared || raise(CorruptPartError.new("Compact static JSON prepared context is missing"))
                      context.decode_mark_with_budget(mark_index, request_budget, @ordinary_profile)
                    end
        output << documents
        active = checked_add(retained_workspace_bytes, request_owner_bytes)
        active = checked_add(active, plan_workspace)
        workspace_observer.call(checked_add(active, documents_workspace_bytes(output)))
      end
      output
    end

    private def ensure_prepared!(
      budget : BinaryCodecBudget,
      workspace_observer : Proc(UInt64, Nil),
      publish_advanced_state : Bool = true,
      window_capture : CompactPartPhysicalWindowCapture? = nil,
      selected_mark_indices : Array(Int32)? = nil,
      verify_copy_data : Bool = true,
      copy_workspace : ObjectSharedAdvancedCopyWorkspace? = nil,
    ) : Array(CompactStaticJsonAdvancedPreparedMark)?
      base_workspace = retained_workspace_bytes
      physical_workspace = window_capture.try(&.retained_workspace_bytes) || checked_add(
        physical_window_workspace_bytes,
        instance_sizeof(CompactPartPhysicalWindowCapture).to_u64,
      )
      selected_logical_bytes = if selected_marks = selected_mark_indices
                                 @context.selected_logical_bytes_for(@column_name, selected_marks)
                               else
                                 @logical_read_bytes
                               end
      workspace_observer.call(checked_add(base_workspace, selected_logical_bytes))
      workspace_observer.call(checked_add(base_workspace, physical_workspace))

      # The strict path authenticates the complete grid. Filtered preparation
      # supplies an explicit sparse capture; its selected mark ordinals stay
      # absolute and no unselected JSON span is read or parsed.
      capture = window_capture || CompactPartPhysicalWindowCapture.read_complete(@context, @column_name)
      selected_marks = selected_mark_indices
      prepared_mark_count = selected_marks.try(&.size) || @mark_count
      if indices = selected_marks
        unless !indices.empty? && capture.selected_mark_indices_match?(indices)
          raise CorruptPartError.new("Compact static JSON capture differs from its absolute mark selection")
        end
        validate_selected_mark_grid!(capture, indices)
      elsif capture.sparse? || capture.selected_mark_count != @mark_count
        raise CorruptPartError.new("Compact static JSON physical window has the wrong mark count")
      end
      sparse_capture = capture.sparse?
      granules = sparse_capture ? nil : capture.granules

      streams = Array(ObjectDocumentStreams).new(prepared_mark_count)
      rows = Array(UInt64).new(prepared_mark_count)
      object_prefixes = Array(Bytes).new(prepared_mark_count)
      object_statistics_offsets = Array(Int32).new(prepared_mark_count)
      dynamic_prefixes = Array(Hash(String, Bytes)).new(prepared_mark_count)
      dynamic_statistics_offsets = Array(Hash(String, Int32)).new(prepared_mark_count)
      typed_json_contexts = Array(ObjectDocumentTypedDynamicJsonReadContext?).new(prepared_mark_count)
      advanced_marks = Array(CompactStaticJsonAdvancedPreparedMark).new(prepared_mark_count)
      advanced_layout = sparse_capture ? nil : @advanced_layout
      typed_schema = nil.as(Hash(String, BinaryDataType)?)
      frozen_names = sparse_capture ? nil : @frozen_event_names.try { |names| copy_strings(names) }

      prepared_mark_count.times do |prepared_ordinal|
        mark_index = if indices = selected_marks
                       indices[prepared_ordinal]
                     else
                       prepared_ordinal.to_i32
                     end
        granule = if dense_granules = granules
                    dense_granules[mark_index]
                  else
                    capture.selected_granule_for_reader(mark_index)
                  end
        unless granule.mark == mark_index && granule.row_count == @mark_row_counts[mark_index]
          raise CorruptPartError.new("Compact static JSON physical window differs from its validated mark grid")
        end
        site_identity = "#{@manifest.physical_prefix}:mark=#{mark_index}"
        framer = if sparse_capture
                   CompactJsonObjectSiteFramer.for_authenticated_sparse_capture(
                     @context.mode,
                     budget,
                     @context,
                     site_identity,
                     capture,
                     mark_index,
                   )
                 else
                   shards = granule.shards
                   CompactJsonObjectSiteFramer.new(
                     @context.mode,
                     shards,
                     budget,
                     @context,
                     site_identity,
                     capture,
                     mark_index,
                   )
                 end
        nested_context = ObjectSharedNestedSerializationContext.for_read(0_u64, @ordinary_profile)
        prefix = ObjectDocumentCallbackPrefixReader.read_static_json_prefix(
          framer,
          @type,
          1_i32,
          @manifest.physical_prefix,
          @manifest.callback_prefix,
          0_u64,
          nested_context,
          budget,
          true,
        )
        physical_plan = ObjectDocumentPhysicalPlan.from_escaped_prefix(
          @manifest.physical_prefix,
          prefix.plan,
          @ordinary_profile,
          BinaryBulkProfile.single_stream,
          @limits,
          prefix.array_level,
          typed_descriptor_root_depth: prefix.typed_descriptor_root_depth,
          inferred_actual_root_depth: prefix.inferred_actual_root_depth,
          root_dynamic_json_budget: budget,
        )
        prefix.bind_physical_plan!(physical_plan)
        owner_statistics_offsets = prefix.statistics_offsets_snapshot(budget)

        reject_nested_static_json_sites!(prefix, budget)
        schedule = CompactJsonObjectRoleSchedule.build(prefix, physical_plan, @ordinary_profile, budget)
        if advanced_layout.nil?
          advanced_layout = schedule.advanced
        elsif schedule.advanced != advanced_layout.not_nil!
          raise CorruptPartError.new("Compact static JSON shared-data layout changed between marks")
        end
        if expected_names = frozen_names
          unless schedule.event_names == expected_names
            raise CorruptPartError.new("Compact static JSON callback schedule changed between marks")
          end
        else
          frozen_names = copy_strings(schedule.event_names)
        end
        schedule.begin_body_capture!(budget)
        if @context.mode.mrk3?
          CompactJsonObjectMapTapeFramer.capture_body!(
            prefix,
            physical_plan,
            schedule,
            framer,
            granule.row_count,
            @ordinary_profile,
            @limits,
            budget,
          )
        else
          schedule.capture_physical_body_events!(framer, budget)
        end
        schedule.finish_body_capture!(budget)
        if @context.mode.mrk4?
          framer.validate_expected_events!(schedule.physical_event_names(budget), schedule.event_names)
        else
          framer.validate_expected_events!(schedule.event_names)
        end
        framer.finish!
        unless schedule.advanced
          framer.validate_prepared_source!(prefix, physical_plan, schedule.body_bindings, schedule.body_pairs, budget, schedule)
        end
        typed_json_contexts << ObjectDocumentTypedDynamicJsonReadContext.from_prefix(prefix, budget)

        grid = StorageOccurrenceGrid.new(
          [granule.row_count] of UInt64,
          [granule.row_count] of UInt64,
          budget,
        )
        complete_statistics_offsets = Hash(String, Int32).new(initial_capacity: owner_statistics_offsets.size + 1)
        owner_statistics_offsets.each { |name, offset| complete_statistics_offsets[name] = offset }
        object_callback_name = PhysicalStreamName.append_literal(@manifest.callback_prefix, ".object_structure")
        complete_statistics_offsets[object_callback_name] = prefix.object_structure_statistics_offset
        if schedule.advanced
          owner_observer = ->(owner_bytes : UInt64) do
            active_bytes = checked_add(base_workspace, physical_workspace)
            active_bytes = checked_add(active_bytes, framer.retained_workspace_bytes)
            active_bytes = checked_add(active_bytes, advanced_request_workspace_bytes(advanced_marks))
            active_bytes = checked_add(active_bytes,
              preparation_collections_workspace_bytes(
                streams,
                rows,
                typed_schema,
                object_prefixes,
                object_statistics_offsets,
                dynamic_prefixes,
                dynamic_statistics_offsets,
                typed_json_contexts,
              ))
            workspace_observer.call(checked_add(active_bytes, owner_bytes))
            nil
          end
          mark_owner = CompactStaticJsonAdvancedPreparedMark.prepare_from_source(
            prefix,
            physical_plan,
            grid,
            budget,
            schedule.body_bindings,
            schedule.body_pairs,
            complete_statistics_offsets,
            @ordinary_profile,
            framer,
            owner_observer,
            schedule,
            verify_copy_data,
            copy_workspace,
          )
          unless mark_owner.logical_row_count == granule.row_count
            raise CorruptPartError.new("Advanced Compact prepared mark returned the wrong row count")
          end
          advanced_marks << mark_owner
        else
          mark_streams = ObjectDocumentCallbackBodyMaterializer.materialize(
            prefix,
            physical_plan,
            grid,
            budget,
            schedule.body_bindings,
            schedule.body_pairs,
            complete_statistics_offsets,
          )
          unless mark_streams.mark_count == 1 && mark_streams.row_count_at(0) == granule.row_count
            raise CorruptPartError.new("Compact static JSON body materializer returned the wrong mark grid")
          end
          streams << mark_streams
        end

        mark_typed_schema = prefix.typed_schema_for(budget)
        if existing = typed_schema
          unless same_typed_schema?(existing, mark_typed_schema)
            raise CorruptPartError.new("Compact static JSON typed schema changed between marks")
          end
        else
          typed_schema = mark_typed_schema
        end

        retained_object_prefix, retained_dynamic_prefixes = retain_prefix_metadata(
          prefix,
          object_callback_name,
          owner_statistics_offsets,
          budget,
        )
        rows << granule.row_count
        object_prefixes << retained_object_prefix[0]
        object_statistics_offsets << retained_object_prefix[1]
        dynamic_prefixes << retained_dynamic_prefixes[0]
        dynamic_statistics_offsets << retained_dynamic_prefixes[1]

        active_bytes = checked_add(base_workspace, physical_workspace)
        active_bytes = checked_add(active_bytes, framer.retained_workspace_bytes)
        if schedule.advanced
          active_bytes = checked_add(active_bytes, advanced_request_workspace_bytes(advanced_marks))
        end
        active_bytes = checked_add(active_bytes,
          preparation_collections_workspace_bytes(
            streams,
            rows,
            typed_schema,
            object_prefixes,
            object_statistics_offsets,
            dynamic_prefixes,
            dynamic_statistics_offsets,
            typed_json_contexts,
          ))
        workspace_observer.call(active_bytes)
      end

      if advanced_layout.nil?
        raise CorruptPartError.new("Compact static JSON layout was not observed")
      end
      is_advanced = advanced_layout.not_nil!
      # Keep this value out of the preparation observer's closure-captured
      # nilable accumulator. Empty schemas are valid; only the absent
      # pre-publication state gets the empty fallback.
      prepared_typed_schema = if schema = typed_schema
                                schema
                              else
                                Hash(String, BinaryDataType).new
                              end
      if sparse_capture
        # Sparse preparation is an operation-local plan. Even a selected
        # non-Advanced schedule must not publish strict whole-grid reader state.
        active_bytes = checked_add(base_workspace, physical_workspace)
        if is_advanced
          active_bytes = checked_add(active_bytes, advanced_request_workspace_bytes(advanced_marks))
        else
          active_bytes = checked_add(active_bytes, instance_sizeof(CompactStaticJsonPreparedContext).to_u64)
        end
        active_bytes = checked_add(active_bytes,
          preparation_collections_workspace_bytes(
            streams,
            rows,
            typed_schema,
            object_prefixes,
            object_statistics_offsets,
            dynamic_prefixes,
            dynamic_statistics_offsets,
            typed_json_contexts,
          ))
        workspace_observer.call(active_bytes)
      else
        prepared_context = CompactStaticJsonPreparedContext.new(
          is_advanced ? nil : streams,
          rows,
          prepared_typed_schema,
          object_prefixes,
          object_statistics_offsets,
          dynamic_prefixes,
          dynamic_statistics_offsets,
          typed_json_contexts,
          2_i32,
          2_i32,
        )

        # Run every potentially throwing observer call before publishing the
        # established full-grid metadata/context.
        active_bytes = checked_add(base_workspace, physical_workspace)
        active_bytes = checked_add(active_bytes, prepared_context.retained_workspace_bytes)
        if is_advanced
          active_bytes = checked_add(active_bytes, advanced_request_workspace_bytes(advanced_marks))
        end
        active_bytes = checked_add(active_bytes,
          preparation_collections_workspace_bytes(
            streams,
            rows,
            typed_schema,
            object_prefixes,
            object_statistics_offsets,
            dynamic_prefixes,
            dynamic_statistics_offsets,
            typed_json_contexts,
          ))
        workspace_observer.call(active_bytes)

        unless is_advanced && !publish_advanced_state
          @prepared_context = prepared_context
          @frozen_event_names = frozen_names || [] of String
          @advanced_layout = is_advanced
        end
      end
      is_advanced ? advanced_marks : nil
    end

    private def retain_prefix_metadata(
      prefix : ObjectDocumentCallbackPrefix,
      object_callback_name : String,
      dynamic_offsets : Hash(String, Int32),
      budget : BinaryCodecBudget,
    ) : Tuple(Tuple(Bytes, Int32), Tuple(Hash(String, Bytes), Hash(String, Int32)))
      object_bytes = nil.as(Bytes?)
      dynamic_bytes = Hash(String, Bytes).new(initial_capacity: dynamic_offsets.size)
      prefix.prefix_callback_count.times do |index|
        name, bytes = prefix.prefix_callback_at(index, budget)
        if name == object_callback_name
          if object_bytes
            raise CorruptPartError.new("Compact static JSON Object statistics prefix is duplicated")
          end
          object_bytes = bytes
        elsif dynamic_offsets.has_key?(name)
          dynamic_bytes[String.new(name.to_slice)] = bytes
        end
      end
      dynamic_offsets.each_key do |name|
        unless dynamic_bytes.has_key?(name)
          raise CorruptPartError.new("Compact static JSON Dynamic statistics prefix is missing its parsed bytes")
        end
      end
      object_prefix = object_bytes || raise(CorruptPartError.new("Compact static JSON Object statistics prefix is missing"))
      {
        {object_prefix, prefix.object_structure_statistics_offset},
        {dynamic_bytes, dynamic_offsets.dup},
      }
    end

    private def reject_nested_static_json_sites!(prefix : ObjectDocumentCallbackPrefix, budget : BinaryCodecBudget) : Nil
      unless prefix.plan.root_dynamic_json_object_leaf_plans(budget).empty?
        raise UnsupportedFormatError.new("root-Dynamic JSON Object sites are outside this Compact static-root checkpoint")
      end
      prefix.plan.typed_dynamic_json_object_leaf_plans(budget).each do |path, bindings|
        type = prefix.plan.typed_type_for(path)
        structure = prefix.plan.typed_dynamic_for(path)
        valid_bindings = bindings.all? do |key, _plan|
          CompactJsonCallbackOwners.admitted_typed_dynamic_json_leaf_key?(
            structure, key, budget.limits.max_depth
          )
        end
        unless type.tag == BinaryDataType::TAG_DYNAMIC && valid_bindings
          raise UnsupportedFormatError.new("Compact static-root JSON admits only direct JSON or bounded Array-chain typed-Dynamic actuals")
        end
      end
      nil
    end

    private def same_typed_schema?(left : Hash(String, BinaryDataType), right : Hash(String, BinaryDataType)) : Bool
      return false unless left.size == right.size
      left.each do |path, type|
        return false unless right[path]? == type
      end
      true
    end

    private def partial_stream_workspace_bytes(values : Array(ObjectDocumentStreams)) : UInt64
      bytes = instance_sizeof(Array(ObjectDocumentStreams)).to_u64
      bytes = checked_add(bytes, checked_multiply(values.size.to_u64, sizeof(Pointer(ObjectDocumentStreams)).to_u64))
      values.each do |streams|
        bytes = checked_add(bytes, instance_sizeof(ObjectDocumentStreams).to_u64)
        structures = streams.structures
        bytes = checked_add(bytes, instance_sizeof(ObjectDynamicStructureStreams).to_u64)
        bytes = checked_add(bytes, structures.total_input_byte_size)
        streams.typed_path_count.times do |index|
          lanes = streams.typed_for(streams.typed_path_at(index))
          bytes = checked_add(bytes, bulk_stream_workspace_bytes(lanes))
        end
        streams.typed_dynamic_path_count.times do |index|
          dynamic = streams.typed_dynamic_for(streams.typed_dynamic_path_at(index))
          bytes = checked_add(bytes, structures_and_data_workspace_bytes(dynamic.structures.total_input_byte_size, dynamic.data))
        end
        streams.dynamic_path_count.times do |index|
          dynamic = streams.dynamic_for(streams.dynamic_path_at(index))
          bytes = checked_add(bytes, instance_sizeof(DynamicValueStreams).to_u64)
          bytes = checked_add(bytes, dynamic.discriminators.byte_size.to_u64)
          dynamic.arm_names.each { |name| bytes = checked_add(bytes, bulk_stream_workspace_bytes(dynamic.arm(name))) }
        end
        streams.shared_bucket_count.times do |index|
          bytes = checked_add(bytes, bulk_stream_workspace_bytes(streams.shared_bucket(index)))
        end
      end
      # The normalizer and the returned stream owners can overlap while a
      # granule is being materialized; this conservative factor covers their
      # independently owned lane buffers and descriptors.
      checked_multiply(bytes, 2_u64)
    end

    private def advanced_request_workspace_bytes(
      values : Array(CompactStaticJsonAdvancedPreparedMark),
    ) : UInt64
      bytes = instance_sizeof(Array(CompactStaticJsonAdvancedPreparedMark)).to_u64
      bytes = checked_add(bytes,
        checked_multiply(values.size.to_u64, sizeof(Pointer(CompactStaticJsonAdvancedPreparedMark)).to_u64))
      values.each { |owner| bytes = checked_add(bytes, owner.retained_workspace_bytes) }
      bytes
    end

    private def preparation_collections_workspace_bytes(
      streams : Array(ObjectDocumentStreams),
      rows : Array(UInt64),
      typed_schema : Hash(String, BinaryDataType)?,
      object_prefixes : Array(Bytes),
      object_statistics_offsets : Array(Int32),
      dynamic_prefixes : Array(Hash(String, Bytes)),
      dynamic_statistics_offsets : Array(Hash(String, Int32)),
      typed_json_contexts : Array(ObjectDocumentTypedDynamicJsonReadContext?),
    ) : UInt64
      bytes = partial_stream_workspace_bytes(streams)
      bytes = checked_add(bytes, instance_sizeof(Array(UInt64)).to_u64)
      bytes = checked_add(bytes, checked_multiply(rows.size.to_u64, sizeof(UInt64).to_u64))
      if schema = typed_schema
        bytes = checked_add(bytes, instance_sizeof(Hash(String, BinaryDataType)).to_u64)
        schema.each do |path, type|
          bytes = checked_add(bytes, string_owner_bytes(path))
          bytes = checked_add(bytes, instance_sizeof(BinaryDataType).to_u64)
        end
      end

      bytes = checked_add(bytes, instance_sizeof(Array(Bytes)).to_u64)
      bytes = checked_add(bytes, checked_multiply(object_prefixes.size.to_u64, sizeof(Bytes).to_u64))
      object_prefixes.each do |payload|
        bytes = checked_add(bytes, checked_add(sizeof(Bytes).to_u64, payload.size.to_u64))
      end

      bytes = checked_add(bytes, instance_sizeof(Array(Int32)).to_u64)
      bytes = checked_add(bytes,
        checked_multiply(object_statistics_offsets.size.to_u64, sizeof(Int32).to_u64))

      bytes = checked_add(bytes, instance_sizeof(Array(Hash(String, Bytes))).to_u64)
      bytes = checked_add(bytes,
        checked_multiply(dynamic_prefixes.size.to_u64, sizeof(Pointer(Hash(String, Bytes))).to_u64))
      dynamic_prefixes.each do |entries|
        bytes = checked_add(bytes, instance_sizeof(Hash(String, Bytes)).to_u64)
        entries.each do |name, payload|
          bytes = checked_add(bytes, string_owner_bytes(name))
          bytes = checked_add(bytes, checked_add(sizeof(Bytes).to_u64, payload.size.to_u64))
        end
      end

      bytes = checked_add(bytes, instance_sizeof(Array(Hash(String, Int32))).to_u64)
      bytes = checked_add(bytes,
        checked_multiply(dynamic_statistics_offsets.size.to_u64, sizeof(Pointer(Hash(String, Int32))).to_u64))
      dynamic_statistics_offsets.each do |entries|
        bytes = checked_add(bytes, instance_sizeof(Hash(String, Int32)).to_u64)
        entries.each_key { |name| bytes = checked_add(bytes, string_owner_bytes(name)) }
      end
      bytes = checked_add(bytes, instance_sizeof(Array(ObjectDocumentTypedDynamicJsonReadContext?)).to_u64)
      bytes = checked_add(bytes,
        checked_multiply(typed_json_contexts.size.to_u64, sizeof(Pointer(ObjectDocumentTypedDynamicJsonReadContext)).to_u64))
      typed_json_contexts.each do |context|
        if owner = context
          bytes = checked_add(bytes, owner.retained_workspace_bytes)
        end
      end
      bytes
    end

    private def structures_and_data_workspace_bytes(structure_bytes : UInt64, data : BinaryBulkStreams) : UInt64
      checked_add(instance_sizeof(BinaryDynamicBulkStreams).to_u64,
        checked_add(structure_bytes, bulk_stream_workspace_bytes(data)))
    end

    private def bulk_stream_workspace_bytes(streams : BinaryBulkStreams) : UInt64
      bytes = instance_sizeof(BinaryBulkStreams).to_u64
      bytes = checked_add(bytes, streams.total_input_byte_size)
      bytes = checked_add(bytes, checked_multiply(streams.role_count.to_u64, sizeof(Pointer(BinaryBulkStream)).to_u64))
      streams.roles.each do |role|
        bytes = checked_add(bytes, string_owner_bytes(role))
        stream = streams.stream(role)
        bytes = checked_add(bytes, instance_sizeof(BinaryBulkStream).to_u64)
        bytes = checked_add(bytes, checked_multiply(stream.offset_count.to_u64, sizeof(UInt64).to_u64))
      end
      bytes
    end

    private def physical_window_workspace_bytes : UInt64
      physical_window_workspace_bytes_for(
        @logical_read_bytes,
        (@context.mode.mrk3? ? 1 : @physical_stream_names.size).to_u64,
        @physical_stream_names,
      )
    end

    private def shared_capture_workspace_bytes(extra_uint64_columns : Array(String)) : UInt64
      bytes = physical_window_workspace_bytes
      extra_uint64_columns.each do |name|
        logical_bytes = @context.logical_bytes_for(name)
        bytes = checked_add(bytes, physical_window_workspace_bytes_for(logical_bytes, 1_u64, [name] of String))
      end
      frame_count = @context.frame_index.frames.size.to_u64
      fingerprint_owner = checked_add(
        instance_sizeof(Array(CompressedFrameFingerprint)).to_u64,
        checked_multiply(frame_count, sizeof(CompressedFrameFingerprint).to_u64),
      )
      # The capture and plan each own a detached fingerprint vector, while
      # range assembly may hold one transient vector at the same time.
      bytes = checked_add(bytes, checked_multiply(fingerprint_owner, 3_u64))
      checked_add(bytes, instance_sizeof(CompactPartPhysicalWindowCapture).to_u64)
    end

    private def filter_capture_workspace_bytes(filter_column : String, logical_bytes : UInt64) : UInt64
      bytes = physical_window_workspace_bytes_for(logical_bytes, 1_u64, [filter_column] of String)
      bytes = checked_add(bytes, frame_fingerprint_workspace_bytes(@context.frame_index.frames.size.to_u64))
      checked_add(bytes, instance_sizeof(CompactPartPhysicalWindowCapture).to_u64)
    end

    private def decode_workspace_workspace_bytes(
      workspace : CompressedBlock::DecodeWorkspace?,
    ) : UInt64
      return 0_u64 unless current = workspace
      checked_add(
        instance_sizeof(CompressedBlock::DecodeWorkspace).to_u64,
        current.buffer_capacity.to_u64,
      )
    end

    private def frame_fingerprint_workspace_bytes(frame_count : UInt64) : UInt64
      one_copy = checked_add(
        instance_sizeof(Array(CompressedFrameFingerprint)).to_u64,
        checked_multiply(frame_count, sizeof(CompressedFrameFingerprint).to_u64),
      )
      checked_multiply(one_copy, 3_u64)
    end

    private def filtered_selection_workspace_bytes(
      mark_count : UInt64,
      row_count : UInt64,
      key_frame_count : UInt64,
    ) : UInt64
      bytes = instance_sizeof(CompactFilteredJsonPartPlan).to_u64
      bytes = checked_add(bytes, instance_sizeof(Array(Int32)).to_u64)
      bytes = checked_add(bytes, checked_multiply(mark_count, sizeof(Int32).to_u64))
      bytes = checked_add(bytes, instance_sizeof(Array(Array(Int32))).to_u64)
      bytes = checked_add(bytes, checked_multiply(mark_count, sizeof(Pointer(Array(Int32))).to_u64))
      bytes = checked_add(bytes, checked_multiply(mark_count, instance_sizeof(Array(Int32)).to_u64))
      bytes = checked_add(bytes, checked_multiply(row_count, sizeof(Int32).to_u64))
      bytes = checked_add(bytes, instance_sizeof(Array(UInt64)).to_u64)
      bytes = checked_add(bytes, checked_multiply(mark_count, sizeof(UInt64).to_u64))
      bytes = checked_add(bytes, instance_sizeof(Array(CompressedFrameFingerprint)).to_u64)
      checked_add(bytes, checked_multiply(key_frame_count, sizeof(CompressedFrameFingerprint).to_u64))
    end

    private def owner_reference_array_workspace_bytes(
      owners : Array(CompactStaticJsonAdvancedPreparedMark),
    ) : UInt64
      bytes = instance_sizeof(Array(CompactStaticJsonAdvancedPreparedMark)).to_u64
      checked_add(bytes,
        checked_multiply(owners.size.to_u64, sizeof(Pointer(CompactStaticJsonAdvancedPreparedMark)).to_u64))
    end

    private def source_file_fingerprint_array_workspace_bytes(
      files : Array(CompactStaticJsonPartFileFingerprint),
    ) : UInt64
      bytes = instance_sizeof(Array(CompactStaticJsonPartFileFingerprint)).to_u64
      bytes = checked_add(bytes,
        checked_multiply(files.size.to_u64, sizeof(CompactStaticJsonPartFileFingerprint).to_u64))
      files.each { |file| bytes = checked_add(bytes, string_owner_bytes(file.name)) }
      bytes
    end

    private def filtered_advanced_plan_build_workspace_bytes(
      owner_count : UInt64,
      selected_mark_count : UInt64,
      selected_mark_rows : UInt64,
      source_files : Array(CompactStaticJsonPartFileFingerprint),
      frame_count : UInt64,
      filter_column : String,
    ) : UInt64
      bytes = instance_sizeof(CompactStaticJsonAdvancedPartPlan).to_u64
      bytes = checked_add(bytes, instance_sizeof(CompressedFrameIndex).to_u64)
      bytes = checked_add(bytes, sizeof(Pointer(BinaryCodecBudget)).to_u64)
      bytes = checked_add(bytes, string_owner_bytes(@part_path))
      bytes = checked_add(bytes, string_owner_bytes(@context.data_path))

      bytes = checked_add(bytes, instance_sizeof(Array(CompactStaticJsonAdvancedPreparedMark)).to_u64)
      bytes = checked_add(bytes,
        checked_multiply(owner_count, sizeof(Pointer(CompactStaticJsonAdvancedPreparedMark)).to_u64))
      bytes = checked_add(bytes, instance_sizeof(Array(UInt64)).to_u64)
      bytes = checked_add(bytes, checked_multiply(@mark_row_counts.size.to_u64, sizeof(UInt64).to_u64))

      one_frame_copy = checked_add(
        instance_sizeof(Array(CompressedFrameFingerprint)).to_u64,
        checked_multiply(frame_count, sizeof(CompressedFrameFingerprint).to_u64),
      )
      bytes = checked_add(bytes, one_frame_copy)
      bytes = checked_add(bytes,
        checked_multiply(frame_count, (64 + sizeof(Pointer(CompressedFrameFingerprint))).to_u64))

      bytes = checked_add(bytes, instance_sizeof(Hash(String, Array(Bytes))).to_u64)
      bytes = checked_add(bytes, string_owner_bytes(filter_column))
      bytes = checked_add(bytes, instance_sizeof(Array(Bytes)).to_u64)
      bytes = checked_add(bytes, checked_multiply(selected_mark_count, sizeof(Bytes).to_u64))
      # Conservatively retain the temporary companion-copy charge even though
      # authenticated filtered construction now borrows from the charged capture;
      # the plan still detaches each selected mark into its retained owner.
      bytes = checked_add(bytes, checked_multiply(selected_mark_rows, (2 * sizeof(UInt64)).to_u64))
      bytes = checked_add(bytes, instance_sizeof(Hash(String, Array(Bytes))).to_u64)
      bytes = checked_add(bytes, instance_sizeof(Array(Bytes)).to_u64)
      bytes = checked_add(bytes, checked_multiply(selected_mark_count, sizeof(Bytes).to_u64))

      bytes = checked_add(bytes, instance_sizeof(Array(Int32)).to_u64)
      bytes = checked_add(bytes, checked_multiply(selected_mark_count, sizeof(Int32).to_u64))
      bytes = checked_add(bytes, source_file_fingerprint_array_workspace_bytes(source_files))
      bytes = checked_add(bytes, instance_sizeof(Array(String)).to_u64)
      bytes = checked_add(bytes, sizeof(Pointer(String)).to_u64)
      checked_add(bytes, string_owner_bytes(filter_column))
    end

    private def advanced_shared_plan_candidate? : Bool
      copy_sizes = PhysicalStreamName.append_literal(
        @manifest.physical_prefix,
        ".object_shared_data.copy.sizes",
      )
      @physical_stream_names.includes?(copy_sizes)
    end

    private def physical_window_workspace_bytes_for(
      logical_bytes : UInt64,
      slots : UInt64,
      names : Array(String),
      mark_count : UInt64 = @mark_count.to_u64,
    ) : UInt64
      marks = mark_count
      shard_count = checked_multiply(marks, slots)
      bytes = checked_multiply(logical_bytes, 4_u64)
      shard_owner = checked_add(
        instance_sizeof(CompactPartPhysicalShard).to_u64,
        checked_add(sizeof(Pointer(CompactPartPhysicalShard)).to_u64,
          checked_add(sizeof(Bytes).to_u64, instance_sizeof(String).to_u64)),
      )
      bytes = checked_add(bytes, checked_multiply(checked_multiply(shard_count, shard_owner), 4_u64))
      granule_owner = checked_add(
        instance_sizeof(CompactPartPhysicalGranule).to_u64,
        checked_add(instance_sizeof(Array(CompactPartPhysicalShard)).to_u64,
          sizeof(Pointer(CompactPartPhysicalGranule)).to_u64),
      )
      bytes = checked_add(bytes, checked_multiply(checked_multiply(marks, granule_owner), 4_u64))
      bytes = checked_add(bytes,
        checked_multiply(checked_multiply(shard_count, sizeof(Pointer(CompactPartPhysicalShard)).to_u64), 4_u64))
      names.each do |name|
        bytes = checked_add(bytes, checked_multiply(string_owner_bytes(name), marks + 1_u64))
      end
      bytes
    end

    private def same_source_file_fingerprints?(
      expected : Array(CompactStaticJsonPartFileFingerprint),
      actual : Array(CompactStaticJsonPartFileFingerprint),
    ) : Bool
      return false unless expected.size == actual.size
      expected.each_with_index do |fingerprint, index|
        other = actual[index]
        return false unless fingerprint.name == other.name && fingerprint.present == other.present &&
                            fingerprint.size == other.size && fingerprint.hash == other.hash
      end
      true
    end

    private def documents_workspace_bytes(marks : Array(Array(ObjectDocument))) : UInt64
      bytes = instance_sizeof(Array(Array(ObjectDocument))).to_u64
      bytes = checked_add(bytes, checked_multiply(marks.size.to_u64, sizeof(Pointer(Array(ObjectDocument))).to_u64))
      marks.each do |documents|
        bytes = checked_add(bytes, instance_sizeof(Array(ObjectDocument)).to_u64)
        bytes = checked_add(bytes, checked_multiply(documents.size.to_u64, sizeof(Pointer(ObjectDocument)).to_u64))
        documents.each do |document|
          bytes = checked_add(bytes, instance_sizeof(ObjectDocument).to_u64)
          bytes = checked_add(bytes, checked_multiply(document.path_count.to_u64,
            sizeof(Pointer(String)).to_u64 + sizeof(Pointer(BinaryValue)).to_u64))
          document.path_count.times do |path_index|
            bytes = checked_add(bytes, document.path_byte_size_at(path_index).to_u64 + 1_u64)
            value = document.value_at(path_index)
            bytes = checked_add(bytes, binary_value_workspace_bytes(value))
          end
        end
      end
      bytes
    end

    private def binary_value_workspace_bytes(value : BinaryValue) : UInt64
      bytes = checked_add(instance_sizeof(BinaryValue).to_u64, value.byte_size.to_u64)
      children = value.element_count
      bytes = checked_add(bytes, checked_multiply(children.to_u64, sizeof(Pointer(BinaryValue)).to_u64))
      children.times { |index| bytes = checked_add(bytes, binary_value_workspace_bytes(value.element_at(index))) }
      if value.type.tag == BinaryDataType::TAG_JSON
        row = value.json_row
        bytes = checked_add(bytes, instance_sizeof(BinaryJsonRow).to_u64)
        bytes = checked_add(bytes, checked_multiply(row.path_count.to_u64,
          sizeof(Pointer(String)).to_u64 + sizeof(Pointer(BinaryValue)).to_u64))
        row.path_count.times do |index|
          bytes = checked_add(bytes, row.path_byte_size(index).to_u64 + 1_u64)
          nested = row.value_at(index)
          if nested
            bytes = checked_add(bytes, binary_value_workspace_bytes(nested))
          end
        end
      end
      bytes
    end

    private def selected_rows(first_mark : Int, mark_count : Int) : UInt64
      total = 0_u64
      mark_count.times do |index|
        rows = @mark_row_counts[first_mark + index]
        if rows > UInt64::MAX - total
          raise CorruptPartError.new("Compact static JSON selected row count overflows")
        end
        total += rows
      end
      total
    end

    private def validate_selected_mark_grid!(
      capture : CompactPartPhysicalWindowCapture,
      selected_marks : Array(Int32),
    ) : Nil
      selected_position = 0
      expected_row_offset = 0_u64
      @mark_count.times do |mark|
        rows = @mark_row_counts[mark]?
        unless rows
          raise CorruptPartError.new("Compact static JSON mark grid is incomplete")
        end

        if selected_position < selected_marks.size
          selected_mark = selected_marks[selected_position]
          if selected_mark < 0 || selected_mark >= @mark_count
            raise CorruptPartError.new("Compact static JSON selection is outside its absolute mark grid")
          end
          if selected_mark == mark
            granule = capture.selected_granule_for_reader(mark)
            unless granule.mark == mark && granule.row_count == rows && granule.row_offset == expected_row_offset
              raise CorruptPartError.new("Compact static JSON physical window differs from its validated mark grid")
            end
            capture.validate_site_shards!(
              @context,
              "#{@manifest.physical_prefix}:mark=#{mark}",
              mark,
              granule.shards_for_authenticated_reader,
            )
            selected_position += 1
          elsif selected_mark < mark
            raise CorruptPartError.new("Compact static JSON selection is not in absolute mark order")
          end
        end

        if rows > UInt64::MAX - expected_row_offset
          raise CorruptPartError.new("Compact static JSON row offset overflows")
        end
        expected_row_offset += rows
      end

      unless selected_position == selected_marks.size && expected_row_offset == @row_count
        raise CorruptPartError.new("Compact static JSON selection differs from its validated mark grid")
      end
      nil
    end

    private def validate_selection!(first_mark : Int, mark_count : Int) : Nil
      first = first_mark.to_i128
      count = mark_count.to_i128
      if first < 0 || count < 0 || first > @mark_count.to_i128 || count > @mark_count.to_i128 - first
        raise ArgumentError.new("Compact static JSON mark selection is outside the validated grid")
      end
      nil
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
      if right > UInt64::MAX - left
        raise CorruptPartError.new("Compact static JSON workspace estimate overflows")
      end
      left + right
    end

    private def checked_multiply(left : UInt64, right : UInt64) : UInt64
      if left > 0_u64 && right > UInt64::MAX // left
        raise CorruptPartError.new("Compact static JSON workspace estimate overflows")
      end
      left * right
    end
  end
end
