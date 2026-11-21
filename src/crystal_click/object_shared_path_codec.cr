module CrystalClick
  # Paired Compact Object per-path Data serializer. Dynamic structures, typed
  # discriminators, and ordinary recursive lanes share one caller budget and
  # are emitted in the source callback order rather than sorted role order.
  module ObjectSharedPathCodec
    COMPACT_PROFILE               = BinaryBulkProfile.with_size_stream
    LOW_CARDINALITY_VERSION_BYTES = OBJECT_SHARED_PATH_LOW_CARDINALITY_VERSION_BYTES

    private struct Emission
      getter name : String
      getter role : String?
      getter structure_path : String?
      getter start : Int32
      getter size : Int32
      getter inline_bytes : Bytes?

      def initialize(
        @name : String,
        @role : String?,
        @structure_path : String?,
        @start : Int32,
        @size : Int32,
        @inline_bytes : Bytes? = nil,
      )
      end
    end

    def self.encode(
      type : BinaryDataType,
      structures : Hash(String, DynamicStructure),
      rows : Array(BinaryValue),
      limits : BinaryCodecLimits = BinaryBulkCodec::DEFAULT_LIMITS,
      profile : BinaryBulkProfile = COMPACT_PROFILE,
    ) : ObjectSharedPathStreams
      encode_with_budget(type, structures, rows, BinaryCodecBudget.new(limits, true), profile)
    end

    def self.encode_with_budget(
      type : BinaryDataType,
      structures : Hash(String, DynamicStructure),
      rows : Array(BinaryValue),
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile = COMPACT_PROFILE,
    ) : ObjectSharedPathStreams
      unless budget.writing?
        raise ArgumentError.new("Object shared path encode requires a write-direction budget")
      end
      unless type.contains_dynamic?
        raise ArgumentError.new("Object shared path codec requires a Dynamic root")
      end
      unless type.tag == BinaryDataType::TAG_DYNAMIC
        raise UnsupportedFormatError.new("Object shared path root must be a Dynamic descriptor")
      end
      if rows.size > Int32::MAX
        raise UnsupportedFormatError.new("Object shared path row count exceeds the supported domain")
      end

      plan = BinaryDynamicBulkPlan.new_with_prefix_without_statistics(type, structures, budget, profile)
      structure_streams = plan.encode_structure_prefix_streams_without_statistics(budget)
      data_streams = BinaryBulkEncoder.encode(
        type,
        [rows] of Array(BinaryValue),
        budget,
        profile,
        plan,
        low_cardinality_policy: BinaryLowCardinalityStoragePolicy::AdditionalKeysOnly,
      )
      role_names = planned_roles(plan, budget)
      compact_lanes = prepare_compact_lanes(role_names, data_streams, budget)
      physical_lanes = write_compact_lanes(compact_lanes, budget)

      emissions = [] of Emission
      emit_prefix_type(type, "root", "", 0, plan, structure_streams, data_streams, physical_lanes, emissions, budget)
      emit_type(type, "root", "", 0, plan, structure_streams, data_streams, physical_lanes, emissions, budget, profile)
      materialize(emissions, role_names, structure_streams, data_streams, physical_lanes, budget)
    end

    # Named W240 composition entry point. The legacy encoder above keeps its
    # unbound-JSON guard; this path prepares the ordinary Dynamic plan with
    # exact descriptor-relative Object children, then embeds those children
    # through the existing Compact callback and serde owners.
    def self.encode_with_json_children_with_budget(
      type : BinaryDataType,
      structures : Hash(String, DynamicStructure),
      rows : Array(BinaryValue),
      budget : BinaryCodecBudget,
      leaf_bindings : Array(Tuple(BinaryDynamicJsonLeafKey, ObjectDocumentPlan)),
      nested_context : ObjectSharedNestedSerializationContext,
      profile : BinaryBulkProfile = COMPACT_PROFILE,
      shared_json_policy : ObjectSharedAdvancedJsonWritePolicy? = nil,
    ) : ObjectSharedPathStreams
      unless budget.writing? && nested_context.writing?
        raise ArgumentError.new("Object shared JSON path encode requires write-direction contexts")
      end
      unless nested_context.profile == profile
        raise ArgumentError.new("Object shared JSON path profile differs from its inherited context")
      end
      validate_root!(type, rows.size, budget)
      plan = BinaryDynamicBulkPlan.new_with_prefix_without_statistics(
        type,
        structures,
        budget,
        profile,
        leaf_bindings,
      )
      structure_streams = plan.encode_structure_prefix_streams_without_statistics(budget)
      json_writer = BinaryDynamicBulkJsonObjectWriter.new(
        plan,
        budget,
        [rows] of Array(BinaryValue),
      )
      data_streams = BinaryBulkEncoder.encode(
        type,
        [rows] of Array(BinaryValue),
        budget,
        profile,
        plan,
        low_cardinality_policy: BinaryLowCardinalityStoragePolicy::AdditionalKeysOnly,
        json_object_writer: json_writer,
      )
      child_streams = json_writer.finish_leaf_streams_with_nested_context(nested_context)
      fragments = ObjectSharedPathJsonTapeCodec.write_fragments(
        type,
        structures,
        plan,
        json_writer,
        child_streams,
        nested_context,
        profile,
        budget,
        shared_json_policy,
      )
      role_names = planned_roles(plan, budget)
      compact_lanes = prepare_compact_lanes(role_names, data_streams, budget)
      physical_lanes = write_compact_lanes(compact_lanes, budget)
      emissions = [] of Emission
      emit_prefix_type(
        type, "root", "", 0, plan, structure_streams, data_streams,
        physical_lanes, emissions, budget, nil, fragments,
      )
      emit_type(
        type, "root", "", 0, plan, structure_streams, data_streams,
        physical_lanes, emissions, budget, profile, nil, fragments,
      )
      materialize(
        emissions,
        role_names,
        structure_streams,
        data_streams,
        physical_lanes,
        budget,
        fragments,
        plan.json_object_leaf_keys(budget),
      )
    end

    def self.decode(
      data : Bytes,
      events : Array(ObjectSharedPathSubstreamEvent),
      row_count : Int,
      type : BinaryDataType,
      limits : BinaryCodecLimits = BinaryBulkCodec::DEFAULT_LIMITS,
      profile : BinaryBulkProfile = COMPACT_PROFILE,
    ) : Array(BinaryValue)
      decode_with_budget(data, events, row_count, type, BinaryCodecBudget.new(limits), profile)
    end

    def self.decode_with_budget(
      data : Bytes,
      events : Array(ObjectSharedPathSubstreamEvent),
      row_count : Int,
      type : BinaryDataType,
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile = COMPACT_PROFILE,
    ) : Array(BinaryValue)
      decode_with_structures_with_budget(data, events, row_count, type, budget, profile).rows
    end

    def self.decode_with_structures_with_budget(
      data : Bytes,
      events : Array(ObjectSharedPathSubstreamEvent),
      row_count : Int,
      type : BinaryDataType,
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile = COMPACT_PROFILE,
    ) : ObjectSharedPathDecodeResult
      decode_structures_internal_with_budget(data, events, row_count, type, budget, profile).as(ObjectSharedPathDecodeResult)
    end

    # Internal column-verification route. The path tape is fully consumed
    # before return, and the result retains the normalized lanes that own any
    # borrowed String spans until Copy comparison completes.
    def self.decode_for_copy_verification_with_structures_with_budget(
      data : Bytes,
      events : Array(ObjectSharedPathSubstreamEvent),
      row_count : Int,
      type : BinaryDataType,
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile = COMPACT_PROFILE,
      comparison_rows : Array(ObjectSharedPathComparisonValue)? = nil,
    ) : ObjectSharedPathComparisonResult
      decode_structures_internal_with_budget(
        data, events, row_count, type, budget, profile, true, comparison_rows,
      ).as(ObjectSharedPathComparisonResult)
    end

    private def self.decode_structures_internal_with_budget(
      data : Bytes,
      events : Array(ObjectSharedPathSubstreamEvent),
      row_count : Int,
      type : BinaryDataType,
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile,
      borrow_strings : Bool = false,
      comparison_rows : Array(ObjectSharedPathComparisonValue)? = nil,
    ) : ObjectSharedPathDecodeResult | ObjectSharedPathComparisonResult
      if budget.writing?
        raise ArgumentError.new("Object shared path decode requires a read-direction budget")
      end
      unless type.contains_dynamic?
        raise ArgumentError.new("Object shared path codec requires a Dynamic root")
      end
      unless type.tag == BinaryDataType::TAG_DYNAMIC
        raise UnsupportedFormatError.new("Object shared path root must be a Dynamic descriptor")
      end
      unless row_count >= 0 && row_count <= Int32::MAX
        raise CorruptPartError.new("Object shared path row count is outside the supported domain")
      end

      count = row_count.to_u64
      budget.ensure_future_nodes(count)
      budget.ensure_future_elements(count)
      budget.ensure_wire_bytes(data.size.to_u64)
      budget.charge_wire_bytes(data.size.to_u64)
      if comparison_rows && !borrow_strings
        raise ArgumentError.new("Object shared path comparison rows require the verifier decoder")
      end

      reader = ObjectSharedPathTapeReader.new(data, events, budget)
      decode_prefix_type(type, "root", "", "", 0, 1, reader, budget)
      decode_type(type, "root", "", "", 0, reader, budget, profile)
      reader.finish!
      structure_streams = reader.build_structure_streams
      plan = BinaryDynamicBulkPlan.decode_structure_prefix_streams_without_statistics(
        type,
        structure_streams,
        budget,
        profile,
      )
      lanes = reader.bulk_streams
      rows_per_mark = [count] of UInt64
      decoded_rows : Array(BinaryValue) | Array(ObjectSharedPathComparisonValue) = if borrow_strings
        BinaryBulkDecoder.decode_for_path_copy_verification(
          type,
          lanes,
          rows_per_mark,
          budget,
          0,
          1,
          profile,
          plan,
          destination: comparison_rows,
        )
      else
        decoded = BinaryBulkDecoder.decode(type, lanes, rows_per_mark, budget, 0, 1, profile, plan)
        unless decoded.size == 1 && decoded[0].size == row_count
          raise CorruptPartError.new("Object shared path root row count disagrees with the decoded value domain")
        end
        decoded[0]
      end
      unless decoded_rows.size == row_count
        raise CorruptPartError.new("Object shared path root row count disagrees with the decoded value domain")
      end

      retained_path_work = 0_u64
      structures = reader.structures
      structures.each_key do |path|
        retained_path_work = checked_add(retained_path_work, path.bytesize.to_u64, false)
      end
      retained_result_work = checked_add(row_count.to_u64, retained_path_work, false)
      retained_result_work = checked_add(retained_result_work, structures.size.to_u64, false)
      budget.ensure_future_nodes(1_u64)
      budget.ensure_future_elements(retained_result_work)
      budget.charge_node
      budget.charge_elements(retained_result_work)
      if borrow_strings
        ObjectSharedPathComparisonResult.new(decoded_rows.as(Array(ObjectSharedPathComparisonValue)), lanes)
      else
        ObjectSharedPathDecodeResult.new(decoded_rows.as(Array(BinaryValue)), structures)
      end
    end

    # Named counterpart for the ordinary JSON-bearing actual arm. Child Object
    # metadata is discovered from exact inline prefixes and its body is decoded
    # only after the parent Dynamic census provides the occurrence grid.
    def self.decode_with_json_children_with_budget(
      data : Bytes,
      events : Array(ObjectSharedPathSubstreamEvent),
      row_count : Int,
      type : BinaryDataType,
      budget : BinaryCodecBudget,
      nested_context : ObjectSharedNestedSerializationContext,
      profile : BinaryBulkProfile = COMPACT_PROFILE,
      coordinate_context : ObjectSharedInlineCoordinateContext? = nil,
    ) : ObjectSharedPathDecodeResult
      decode_json_children_internal_with_budget(
        data, events, row_count, type, budget, nested_context, profile, coordinate_context, false,
      ).as(ObjectSharedPathDecodeResult)
    end

    # Verifier counterpart for the JSON-bearing path. It shares the same tape,
    # binding, and nested-child preparation and borrows only exact String
    # actuals from the normalized Data lanes.
    def self.decode_for_copy_verification_with_json_children_with_budget(
      data : Bytes,
      events : Array(ObjectSharedPathSubstreamEvent),
      row_count : Int,
      type : BinaryDataType,
      budget : BinaryCodecBudget,
      nested_context : ObjectSharedNestedSerializationContext,
      profile : BinaryBulkProfile = COMPACT_PROFILE,
      coordinate_context : ObjectSharedInlineCoordinateContext? = nil,
      comparison_rows : Array(ObjectSharedPathComparisonValue)? = nil,
    ) : ObjectSharedPathComparisonResult
      decode_json_children_internal_with_budget(
        data, events, row_count, type, budget, nested_context, profile, coordinate_context, true, comparison_rows,
      ).as(ObjectSharedPathComparisonResult)
    end

    private def self.decode_json_children_internal_with_budget(
      data : Bytes,
      events : Array(ObjectSharedPathSubstreamEvent),
      row_count : Int,
      type : BinaryDataType,
      budget : BinaryCodecBudget,
      nested_context : ObjectSharedNestedSerializationContext,
      profile : BinaryBulkProfile,
      coordinate_context : ObjectSharedInlineCoordinateContext?,
      borrow_strings : Bool,
      comparison_rows : Array(ObjectSharedPathComparisonValue)? = nil,
    ) : ObjectSharedPathDecodeResult | ObjectSharedPathComparisonResult
      unless !budget.writing? && !nested_context.writing?
        raise ArgumentError.new("Object shared JSON path decode requires read-direction contexts")
      end
      unless nested_context.profile == profile
        raise CorruptPartError.new("Object shared JSON path profile differs from its inherited context")
      end
      if comparison_rows && !borrow_strings
        raise ArgumentError.new("Object shared JSON comparison rows require the verifier decoder")
      end
      validate_root!(type, row_count, budget)
      count = row_count.to_u64
      budget.ensure_future_nodes(count)
      budget.ensure_future_elements(count)
      budget.ensure_wire_bytes(data.size.to_u64)
      budget.charge_wire_bytes(data.size.to_u64)

      reader = ObjectSharedPathTapeReader.new(data, events, budget, coordinate_context)
      prefixes = ObjectSharedPathJsonTapeCodec::PrefixMap.new
      decode_prefix_type(
        type, "root", "root", "", 0, 1, reader, budget,
        nested_context: nested_context,
        json_prefixes: prefixes,
      )
      decode_type(
        type, "root", "root", "", 0, reader, budget, profile,
        nested_context: nested_context,
        json_prefixes: prefixes,
      )
      reader.finish!
      structure_streams = reader.build_structure_streams
      plan = BinaryDynamicBulkPlan.decode_structure_prefix_streams_without_statistics_with_loader(
        type,
        structure_streams,
        budget,
        ->(key : BinaryDynamicJsonLeafKey, _depth : Int32, _structure : DynamicStructure, _all : Hash(String, DynamicStructure), _child_budget : BinaryCodecBudget) {
          (prefixes[key]? || raise(CorruptPartError.new("inline JSON child prefix has no prepared leaf plan"))).plan
        },
        profile,
        1,
      )
      lanes = reader.bulk_streams
      rows_per_mark = [count] of UInt64
      dynamic_streams = BinaryDynamicBulkStreams.new(
        structure_streams,
        lanes,
        budget: budget,
      )
      child_loader = ->(key : BinaryDynamicJsonLeafKey, binding : DynamicJsonObjectBinding, grid : StorageOccurrenceGrid, _child_budget : BinaryCodecBudget) {
        json_depth = plan.json_object_leaf_depth(key, 1)
        ObjectSharedPathJsonTapeCodec.decode_child(
          key,
          binding,
          grid,
          prefixes,
          profile,
          _child_budget,
          json_depth,
        )
      }
      json_reader = BinaryDynamicBulkJsonObjectReader.new(
        plan,
        dynamic_streams,
        rows_per_mark,
        budget,
        profile,
        physical_rows_per_mark: rows_per_mark,
        physical_child_loader: child_loader,
        child_shared_profile: BinaryBulkProfile.single_stream,
      )
      decoded_rows : Array(BinaryValue) | Array(ObjectSharedPathComparisonValue) = if borrow_strings
        BinaryBulkDecoder.decode_for_path_copy_verification(
          type, lanes, rows_per_mark, budget, 0, 1, profile, plan, json_reader,
          destination: comparison_rows,
        )
      else
        decoded = BinaryBulkDecoder.decode(
          type,
          lanes,
          rows_per_mark,
          budget,
          0,
          1,
          profile,
          plan,
          json_reader,
        )
        unless decoded.size == 1 && decoded[0].size == row_count
          raise CorruptPartError.new("Object shared JSON path row count disagrees with the decoded value domain")
        end
        decoded[0]
      end
      unless decoded_rows.size == row_count
        raise CorruptPartError.new("Object shared JSON path row count disagrees with the decoded value domain")
      end

      retained_path_work = 0_u64
      structures = reader.structures
      structures.each_key do |path|
        retained_path_work = checked_add(retained_path_work, path.bytesize.to_u64, false)
      end
      retained_result_work = checked_add(row_count.to_u64, retained_path_work, false)
      retained_result_work = checked_add(retained_result_work, structures.size.to_u64, false)
      budget.ensure_future_nodes(1_u64)
      budget.ensure_future_elements(retained_result_work)
      budget.charge_node
      budget.charge_elements(retained_result_work)
      if borrow_strings
        ObjectSharedPathComparisonResult.new(decoded_rows.as(Array(ObjectSharedPathComparisonValue)), lanes)
      else
        ObjectSharedPathDecodeResult.new(decoded_rows.as(Array(BinaryValue)), structures)
      end
    end

    # Internal inline-Object prefix entry point. It shares the exact recursive
    # descriptor traversal used by the ordinary path tape, while exposing each
    # parsed Dynamic prefix to the caller before its canonical actual arms are
    # visited. The caller supplies the complete physical prefix and inherited
    # Array level; this owner does not reconstruct or trim either coordinate.
    def self.decode_prefix_type_with_observer(
      type : BinaryDataType,
      path : String,
      physical_prefix : String,
      callback_prefix : String,
      array_level : UInt64,
      depth : Int32,
      tape : T,
      budget : BinaryCodecBudget,
      observer : Proc(String, Bytes, DynamicStructure, Nil),
      reject_json_descendants : Bool = true,
      capture_prefix_fragment : Proc(String, Bytes, Nil)? = nil,
      register_prefixes_with_parent : Bool = true,
      capture_prefix_slice : Proc(ObjectSharedInlineCallbackReadSlice, Nil)? = nil,
      nested_context : ObjectSharedNestedSerializationContext? = nil,
      json_prefixes : ObjectSharedPathJsonTapeCodec::PrefixMap? = nil,
      virtual_root_dynamic : Bool = false,
      statistics_context : ObjectDocumentCallbackPrefix::StatisticsContext = ObjectDocumentCallbackPrefix::StatisticsContext::PrefixOnly,
      statistics_offset_observer : Proc(String, Int32, Nil)? = nil,
      owner_statistics_offset_observer : Proc(String, Int32, Nil)? = nil,
    ) : Nil forall T
      if !register_prefixes_with_parent && capture_prefix_fragment.nil? && capture_prefix_slice.nil?
        raise ArgumentError.new("scoped inline prefix traversal requires a fragment capture callback")
      end
      unless array_level <= Int32::MAX.to_u64 && array_level <= budget.limits.max_depth.to_u64
        raise UnsupportedFormatError.new("inline Object Array level exceeds the configured coordinate bound")
      end
      decode_prefix_type(
        type,
        path,
        physical_prefix,
        callback_prefix,
        array_level.to_i32,
        depth,
        tape,
        budget,
        observer,
        reject_json_descendants,
        capture_prefix_fragment,
        register_prefixes_with_parent,
        nested_context,
        json_prefixes,
        nil,
        capture_prefix_slice,
        false,
        virtual_root_dynamic,
        statistics_context,
        statistics_offset_observer,
        owner_statistics_offset_observer,
      )
    end

    private def self.planned_roles(
      plan : BinaryDynamicBulkPlan,
      budget : BinaryCodecBudget,
    ) : Array(String)
      count = plan.role_count
      budget.ensure_future_elements(count)
      budget.charge_elements(count)
      roles = plan.data_roles
      unless roles.size.to_u64 == count
        raise UnsupportedFormatError.new("Object shared path planned role count changed")
      end
      roles
    end

    private def self.validate_root!(type : BinaryDataType, row_count : Int, budget : BinaryCodecBudget) : Nil
      unless type.contains_dynamic?
        raise ArgumentError.new("Object shared path codec requires a Dynamic root")
      end
      unless type.tag == BinaryDataType::TAG_DYNAMIC
        raise UnsupportedFormatError.new("Object shared path root must be a Dynamic descriptor")
      end
      unless row_count >= 0 && row_count <= Int32::MAX
        if budget.writing?
          raise UnsupportedFormatError.new("Object shared path row count exceeds the supported domain")
        else
          raise CorruptPartError.new("Object shared path row count is outside the supported domain")
        end
      end
      nil
    end

    private def self.prepare_compact_lanes(
      roles : Array(String),
      streams : BinaryBulkStreams,
      budget : BinaryCodecBudget,
    ) : Array(Tuple(String, BinaryBulkStream, UInt64))
      count = 0_u64
      roles.each { |role| count += 1_u64 if role.ends_with?(".discriminators") }
      budget.ensure_future_elements(count)
      budget.charge_elements(count)
      lanes = Array(Tuple(String, BinaryBulkStream, UInt64)).new(count.to_i)
      roles.each do |role|
        next unless role.ends_with?(".discriminators")
        lanes << {role, streams.stream(role), DynamicDiscriminatorBodyValidator::COMPACT_MODE}
      end
      lanes
    end

    private def self.write_compact_lanes(
      lanes : Array(Tuple(String, BinaryBulkStream, UInt64)),
      budget : BinaryCodecBudget,
    ) : Hash(String, Bytes)
      BinaryBulkDiscriminatorFramingAdapter.preflight_write(lanes, budget)
      result = Hash(String, Bytes).new
      lanes.each do |lane|
        physical, _offsets, _prefix_size = BinaryBulkDiscriminatorFramingAdapter.write_lane(lane[0], lane[1], lane[2])
        result[lane[0]] = physical
      end
      result
    end

    private def self.emit_type(
      type : BinaryDataType,
      path : String,
      physical_prefix : String,
      array_level : Int32,
      plan : BinaryDynamicBulkPlan,
      structures : BinaryDynamicStructureStreams,
      streams : BinaryBulkStreams,
      physical_lanes : Hash(String, Bytes),
      emissions : Array(Emission),
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile,
      json_leaf_key : BinaryDynamicJsonLeafKey? = nil,
      json_fragments : ObjectSharedPathJsonTapeCodec::FragmentMap? = nil,
    ) : Nil
      case type.tag
      when BinaryDataType::TAG_DYNAMIC
        role = logical_name(path, ".discriminators", budget)
        body_name = append_name(physical_prefix, ".variant_discr", budget)
        add_discriminator_body_emission(emissions, role, body_name, physical_lanes, budget)
        plan.arm_count(path).times do |index|
          arm = plan.arm_type(path, index)
          child = indexed_path(path, ".arm.", index, budget)
          if index == plan.shared_index(path)
            arm_prefix = append_name(physical_prefix, ".SharedVariant", budget)
          else
            arm_prefix = append_type_component(physical_prefix, arm, budget)
          end
          arm_key = BinaryDynamicJsonLeafKey.new(path, index, [] of Int32)
          emit_type(arm, child, arm_prefix, array_level, plan, structures, streams, physical_lanes, emissions, budget, profile, arm_key, json_fragments)
        end
      when BinaryDataType::TAG_VARIANT
        role = logical_name(path, ".discriminators", budget)
        body_name = append_name(physical_prefix, ".variant_discr", budget)
        add_discriminator_body_emission(emissions, role, body_name, physical_lanes, budget)
        type.child_count.times do |index|
          arm = type.child_at(index)
          child = indexed_path(path, ".arm.", index, budget)
          arm_prefix = append_type_component(physical_prefix, arm, budget)
          emit_type(arm, child, arm_prefix, array_level, plan, structures, streams, physical_lanes, emissions, budget, profile, json_leaf_key.try { |key| key.with_child(index) }, json_fragments)
        end
      when BinaryDataType::TAG_STRING
        if profile.with_size_stream?
          add_lane_emission(emissions, append_name(physical_prefix, ".size", budget), logical_name(path, ".string_sizes", budget), streams, 0, budget)
        end
        add_lane_emission(emissions, physical_prefix, logical_name(path, ".data", budget), streams, 0, budget)
      when BinaryDataType::TAG_ARRAY, BinaryDataType::TAG_NESTED
        suffix = ".size#{array_level}"
        add_lane_emission(emissions, append_name(physical_prefix, suffix, budget), logical_name(path, ".sizes", budget), streams, 0, budget)
        # Nested is an Array of its implicit named Tuple. Carry that Tuple
        # through the ordinary recursive lane owner; it is not a replacement
        # Tuple descriptor or a second value serializer.
        child = logical_name(path, ".elements", budget)
        emit_type(type.child_at(0), child, physical_prefix, array_level + 1, plan, structures, streams, physical_lanes, emissions, budget, profile, json_leaf_key.try { |key| key.with_child(0) }, json_fragments)
      when BinaryDataType::TAG_NULLABLE
        add_lane_emission(emissions, append_name(physical_prefix, ".null", budget), logical_name(path, ".nulls", budget), streams, 0, budget)
        emit_type(type.child_at(0), logical_name(path, ".nested", budget), physical_prefix, array_level, plan, structures, streams, physical_lanes, emissions, budget, profile, json_leaf_key.try { |key| key.with_child(0) }, json_fragments)
      when BinaryDataType::TAG_SIMPLE_AGGREGATE
        emit_type(type.child_at(0), path, physical_prefix, array_level, plan, structures, streams, physical_lanes, emissions, budget, profile, json_leaf_key.try { |key| key.with_child(0) }, json_fragments)
      when BinaryDataType::TAG_UNNAMED_TUPLE, BinaryDataType::TAG_NAMED_TUPLE
        if type.child_count == 0
          add_lane_emission(emissions, physical_prefix, logical_name(path, ".data", budget), streams, 0, budget)
        else
          type.child_count.times do |index|
            field_prefix = append_tuple_field(physical_prefix, type, index, budget)
            child = indexed_path(path, ".field.", index, budget)
            emit_type(type.child_at(index), child, field_prefix, array_level, plan, structures, streams, physical_lanes, emissions, budget, profile, json_leaf_key.try { |key| key.with_child(index) }, json_fragments)
          end
        end
      when BinaryDataType::TAG_MAP
        suffix = ".size#{array_level}"
        add_lane_emission(emissions, append_name(physical_prefix, suffix, budget), logical_name(path, ".sizes", budget), streams, 0, budget)
        key_path = logical_name(path, ".elements.field.0", budget)
        key_prefix = append_escaped_field(physical_prefix, "keys", budget)
        emit_type(type.child_at(0), key_path, key_prefix, array_level + 1, plan, structures, streams, physical_lanes, emissions, budget, profile, json_leaf_key.try { |key| key.with_child(0) }, json_fragments)
        value_path = logical_name(path, ".elements.field.1", budget)
        value_prefix = append_escaped_field(physical_prefix, "values", budget)
        emit_type(type.child_at(1), value_path, value_prefix, array_level + 1, plan, structures, streams, physical_lanes, emissions, budget, profile, json_leaf_key.try { |key| key.with_child(1) }, json_fragments)
      when BinaryDataType::TAG_LOW_CARDINALITY
        dictionary_role = logical_name(path, ".dictionary", budget)
        indexes_role = logical_name(path, ".indexes", budget)
        dictionary_name = append_name(physical_prefix, ".dict", budget)
        add_lane_emission(emissions, dictionary_name, dictionary_role, streams, LOW_CARDINALITY_VERSION_BYTES, budget)
        add_lane_emission(emissions, physical_prefix, indexes_role, streams, 0, budget)
      when BinaryDataType::TAG_QBIT
        qbit = type.qbit_type || raise UnsupportedFormatError.new("QBit bulk descriptor is missing its nominal type")
        plane = 0
        while plane < qbit.plane_count
          role = indexed_path(path, BinaryQBitBulkCodec::ROLE_SUFFIX, plane, budget)
          name = append_escaped_field(physical_prefix, (plane + 1).to_s, budget)
          add_lane_emission(emissions, name, role, streams, 0, budget)
          plane += 1
        end
      when BinaryDataType::TAG_JSON
        key = json_leaf_key || raise(UnsupportedFormatError.new("JSON per-path physical substreams require an exact prepared leaf binding"))
        callbacks = json_fragments.try(&.[key]) || raise(UnsupportedFormatError.new("JSON per-path physical substreams have no inline child fragments"))
        append_inline_callbacks(emissions, callbacks.body_callbacks, budget)
      else
        role = logical_name(path, ".data", budget)
        add_lane_emission(emissions, physical_prefix, role, streams, 0, budget)
      end
      nil
    end

    # CH invokes the recursively collected Dynamic/Variant prefix callbacks
    # before any discriminator or ordinary value body. Keep this as a distinct
    # pass: a nested Dynamic site can therefore precede its enclosing body.
    private def self.emit_prefix_type(
      type : BinaryDataType,
      path : String,
      physical_prefix : String,
      array_level : Int32,
      plan : BinaryDynamicBulkPlan,
      structures : BinaryDynamicStructureStreams,
      streams : BinaryBulkStreams,
      physical_lanes : Hash(String, Bytes),
      emissions : Array(Emission),
      budget : BinaryCodecBudget,
      json_leaf_key : BinaryDynamicJsonLeafKey? = nil,
      json_fragments : ObjectSharedPathJsonTapeCodec::FragmentMap? = nil,
    ) : Nil
      case type.tag
      when BinaryDataType::TAG_DYNAMIC
        structure_name = append_name(physical_prefix, ".dynamic_structure", budget)
        add_structure_emission(emissions, structure_name, path, budget)
        role = logical_name(path, ".discriminators", budget)
        prefix_name = append_name(physical_prefix, ".variant_discr_prefix", budget)
        add_discriminator_prefix_emission(emissions, role, prefix_name, physical_lanes, budget)
        plan.arm_count(path).times do |index|
          arm = plan.arm_type(path, index)
          child = indexed_path(path, ".arm.", index, budget)
          arm_prefix = if index == plan.shared_index(path)
                         append_name(physical_prefix, ".SharedVariant", budget)
                       else
                         append_type_component(physical_prefix, arm, budget)
                       end
          arm_key = BinaryDynamicJsonLeafKey.new(path, index, [] of Int32)
          emit_prefix_type(arm, child, arm_prefix, array_level, plan, structures, streams, physical_lanes, emissions, budget, arm_key, json_fragments)
        end
      when BinaryDataType::TAG_VARIANT
        role = logical_name(path, ".discriminators", budget)
        prefix_name = append_name(physical_prefix, ".variant_discr_prefix", budget)
        add_discriminator_prefix_emission(emissions, role, prefix_name, physical_lanes, budget)
        type.child_count.times do |index|
          arm = type.child_at(index)
          child = indexed_path(path, ".arm.", index, budget)
          arm_prefix = append_type_component(physical_prefix, arm, budget)
          emit_prefix_type(arm, child, arm_prefix, array_level, plan, structures, streams, physical_lanes, emissions, budget, json_leaf_key.try { |key| key.with_child(index) }, json_fragments)
        end
      when BinaryDataType::TAG_ARRAY, BinaryDataType::TAG_NESTED
        emit_prefix_type(type.child_at(0), logical_name(path, ".elements", budget), physical_prefix, array_level + 1, plan, structures, streams, physical_lanes, emissions, budget, json_leaf_key.try { |key| key.with_child(0) }, json_fragments)
      when BinaryDataType::TAG_NULLABLE
        emit_prefix_type(type.child_at(0), logical_name(path, ".nested", budget), physical_prefix, array_level, plan, structures, streams, physical_lanes, emissions, budget, json_leaf_key.try { |key| key.with_child(0) }, json_fragments)
      when BinaryDataType::TAG_SIMPLE_AGGREGATE
        emit_prefix_type(type.child_at(0), path, physical_prefix, array_level, plan, structures, streams, physical_lanes, emissions, budget, json_leaf_key.try { |key| key.with_child(0) }, json_fragments)
      when BinaryDataType::TAG_UNNAMED_TUPLE, BinaryDataType::TAG_NAMED_TUPLE
        type.child_count.times do |index|
          field_prefix = append_tuple_field(physical_prefix, type, index, budget)
          child = indexed_path(path, ".field.", index, budget)
          emit_prefix_type(type.child_at(index), child, field_prefix, array_level, plan, structures, streams, physical_lanes, emissions, budget, json_leaf_key.try { |key| key.with_child(index) }, json_fragments)
        end
      when BinaryDataType::TAG_MAP
        emit_prefix_type(type.child_at(0), logical_name(path, ".elements.field.0", budget), append_escaped_field(physical_prefix, "keys", budget), array_level + 1, plan, structures, streams, physical_lanes, emissions, budget, json_leaf_key.try { |key| key.with_child(0) }, json_fragments)
        emit_prefix_type(type.child_at(1), logical_name(path, ".elements.field.1", budget), append_escaped_field(physical_prefix, "values", budget), array_level + 1, plan, structures, streams, physical_lanes, emissions, budget, json_leaf_key.try { |key| key.with_child(1) }, json_fragments)
      when BinaryDataType::TAG_LOW_CARDINALITY
        role = logical_name(path, ".dictionary", budget)
        prefix_name = append_name(physical_prefix, ".dict_prefix", budget)
        add_low_cardinality_prefix_emission(emissions, prefix_name, role, streams, budget)
      when BinaryDataType::TAG_JSON
        key = json_leaf_key || raise(UnsupportedFormatError.new("JSON per-path physical substreams require an exact prepared leaf binding"))
        callbacks = json_fragments.try(&.[key]) || raise(UnsupportedFormatError.new("JSON per-path physical substreams have no inline child fragments"))
        append_inline_callbacks(emissions, callbacks.prefix_callbacks, budget)
      end
      nil
    end

    private def self.decode_prefix_type(
      type : BinaryDataType,
      path : String,
      physical_prefix : String,
      callback_prefix : String,
      array_level : Int32,
      depth : Int32,
      reader : T,
      budget : BinaryCodecBudget,
      observer : Proc(String, Bytes, DynamicStructure, Nil)? = nil,
      reject_json_descendants : Bool = false,
      capture_prefix_fragment : Proc(String, Bytes, Nil)? = nil,
      register_prefixes_with_parent : Bool = true,
      nested_context : ObjectSharedNestedSerializationContext? = nil,
      json_prefixes : ObjectSharedPathJsonTapeCodec::PrefixMap? = nil,
      json_leaf_key : BinaryDynamicJsonLeafKey? = nil,
      capture_prefix_slice : Proc(ObjectSharedInlineCallbackReadSlice, Nil)? = nil,
      bare_inferred_json_origin : Bool = false,
      virtual_root_dynamic : Bool = false,
      statistics_context : ObjectDocumentCallbackPrefix::StatisticsContext = ObjectDocumentCallbackPrefix::StatisticsContext::PrefixOnly,
      statistics_offset_observer : Proc(String, Int32, Nil)? = nil,
      owner_statistics_offset_observer : Proc(String, Int32, Nil)? = nil,
    ) : Nil forall T
      budget.ensure_depth(depth)
      case type.tag
      when BinaryDataType::TAG_DYNAMIC
        # A Dynamic site owns its descriptor at this depth and each implicit
        # SharedVariant/ordinary arm one level below it. Check that child level
        # before parsing the roster or allocating its canonical arm array.
        budget.ensure_depth(depth + 1)
        structure_name = append_name(physical_prefix, ".dynamic_structure", budget)
        callback_structure_name = append_name(callback_prefix, ".dynamic_structure", budget)
        structure_bytes, structure, statistics_offset = if capture = capture_prefix_slice
                                                          slice = take_inline_fragment_slice(reader, structure_name, callback_structure_name)
                                                          capture.call(slice)
                                                          context = BinaryCodecContext.new(budget.limits, slice.bytes, false, budget, false, false)
                                                          parsed, parsed_offset = if statistics_context == ObjectDocumentCallbackPrefix::StatisticsContext::Complete
                                                                                    DynamicStructureCodec.read_with_statistics_offset(
                                                                                      context,
                                                                                      depth,
                                                                                      depth + 1,
                                                                                      true,
                                                                                    )
                                                                                  else
                                                                                    value = DynamicStructureCodec.read_prefix_without_statistics(
                                                                                      context,
                                                                                      depth,
                                                                                      depth + 1,
                                                                                      true,
                                                                                    )
                                                                                    {value, context.input_offset}
                                                                                  end
                                                          context.ensure_consumed
                                                          {slice.bytes, parsed, parsed_offset}
                                                        else
                                                          if reader.responds_to?(:with_physical_grammar_extent) || reader.responds_to?(:with_grammar_extent)
                                                            unless statistics_context == ObjectDocumentCallbackPrefix::StatisticsContext::Complete
                                                              raise UnsupportedFormatError.new("Compact grammar-framed Dynamic prefixes require complete statistics")
                                                            end
                                                            parsed, consumed_dynamic_prefix_bytes = with_grammar_extent(
                                                              reader,
                                                              structure_name,
                                                              callback_structure_name,
                                                            ) do |bytes|
                                                              context = BinaryCodecContext.new(budget.limits, bytes, false, budget, false, false)
                                                              parsed, parsed_offset = DynamicStructureCodec.read_with_statistics_offset(
                                                                context,
                                                                depth,
                                                                depth + 1,
                                                                true,
                                                              )
                                                              { {parsed, parsed_offset}, context.input_offset }
                                                            end
                                                            {consumed_dynamic_prefix_bytes, parsed[0], parsed[1]}
                                                          else
                                                            reader.with_self_delimited(callback_structure_name) do |bytes|
                                                              context = BinaryCodecContext.new(budget.limits, bytes, false, budget, false, false)
                                                              parsed, parsed_offset = if statistics_context == ObjectDocumentCallbackPrefix::StatisticsContext::Complete
                                                                                        DynamicStructureCodec.read_with_statistics_offset(
                                                                                          context,
                                                                                          depth,
                                                                                          depth + 1,
                                                                                          true,
                                                                                        )
                                                                                      else
                                                                                        value = DynamicStructureCodec.read_prefix_without_statistics(
                                                                                          context,
                                                                                          depth,
                                                                                          depth + 1,
                                                                                          true,
                                                                                        )
                                                                                        {value, context.input_offset}
                                                                                      end
                                                              context.ensure_consumed
                                                              { {bytes, parsed, parsed_offset}, context.input_offset }
                                                            end
                                                          end
                                                        end
        statistics_offset_observer.try(&.call(structure_name, statistics_offset))
        owner_statistics_offset_observer.try(&.call(structure_name, statistics_offset))
        if register_prefixes_with_parent
          if reader.responds_to?(:add_structure)
            reader.add_structure(path, structure_bytes, structure)
          else
            raise ArgumentError.new("prefix traversal requested parent Dynamic registration from a reader without add_structure")
          end
        end
        capture_prefix_fragment.try(&.call(structure_name, structure_bytes))
        observer.try(&.call(path, structure_bytes, structure))
        role = logical_name(path, ".discriminators", budget)
        prefix_name = append_name(physical_prefix, ".variant_discr_prefix", budget)
        callback_prefix_name = append_name(callback_prefix, ".variant_discr_prefix", budget)
        if register_prefixes_with_parent
          if reader.responds_to?(:add_discriminator_prefix)
            reader.add_discriminator_prefix(role, callback_prefix_name)
          else
            raise ArgumentError.new("prefix traversal requested discriminator registration from a reader without add_discriminator_prefix")
          end
        else
          prefix_bytes = if capture = capture_prefix_slice
                           slice = take_inline_fragment_slice(reader, prefix_name, callback_prefix_name)
                           capture.call(slice)
                           slice.bytes
                         else
                           take_fixed_prefix(
                             reader,
                             prefix_name,
                             callback_prefix_name,
                             BinaryBulkDiscriminatorFramingAdapter::PREFIX_BYTES,
                           )
                         end
          unless prefix_bytes.size == BinaryBulkDiscriminatorFramingAdapter::PREFIX_BYTES
            raise CorruptPartError.new("inline Object discriminator prefix is not eight bytes")
          end
          capture_prefix_fragment.try(&.call(prefix_name, prefix_bytes))
        end
        canonical_arms(structure, budget).each_with_index do |arm, index|
          child = indexed_path(path, ".arm.", index, budget)
          arm_prefix = if index == structure.shared_index
                         append_name(physical_prefix, ".SharedVariant", budget)
                       elsif register_prefixes_with_parent && nested_context.nil?
                         append_type_component(physical_prefix, arm, budget)
                       else
                         append_escaped_type_component(physical_prefix, arm, budget)
                       end
          callback_arm_prefix = if index == structure.shared_index
                                  append_name(callback_prefix, ".SharedVariant", budget)
                                else
                                  append_type_component(callback_prefix, arm, budget)
                                end
          arm_key = BinaryDynamicJsonLeafKey.new(path, index, [] of Int32)
          child_bare_json_origin = virtual_root_dynamic
          decode_prefix_type(arm, child, arm_prefix, callback_arm_prefix, array_level, depth + 1, reader, budget, observer, reject_json_descendants, capture_prefix_fragment, register_prefixes_with_parent, nested_context, json_prefixes, arm_key, capture_prefix_slice, child_bare_json_origin, false, statistics_context, statistics_offset_observer, owner_statistics_offset_observer)
        end
      when BinaryDataType::TAG_VARIANT
        role = logical_name(path, ".discriminators", budget)
        prefix_name = append_name(physical_prefix, ".variant_discr_prefix", budget)
        callback_prefix_name = append_name(callback_prefix, ".variant_discr_prefix", budget)
        if register_prefixes_with_parent
          if reader.responds_to?(:add_discriminator_prefix)
            reader.add_discriminator_prefix(role, callback_prefix_name)
          else
            raise ArgumentError.new("prefix traversal requested discriminator registration from a reader without add_discriminator_prefix")
          end
        else
          prefix_bytes = if capture = capture_prefix_slice
                           slice = take_inline_fragment_slice(reader, prefix_name, callback_prefix_name)
                           capture.call(slice)
                           slice.bytes
                         else
                           take_fixed_prefix(
                             reader,
                             prefix_name,
                             callback_prefix_name,
                             BinaryBulkDiscriminatorFramingAdapter::PREFIX_BYTES,
                           )
                         end
          unless prefix_bytes.size == BinaryBulkDiscriminatorFramingAdapter::PREFIX_BYTES
            raise CorruptPartError.new("inline Object discriminator prefix is not eight bytes")
          end
          capture_prefix_fragment.try(&.call(prefix_name, prefix_bytes))
        end
        type.child_count.times do |index|
          arm = type.child_at(index)
          child = indexed_path(path, ".arm.", index, budget)
          arm_prefix = if register_prefixes_with_parent && nested_context.nil?
                         append_type_component(physical_prefix, arm, budget)
                       else
                         append_escaped_type_component(physical_prefix, arm, budget)
                       end
          callback_arm_prefix = append_type_component(callback_prefix, arm, budget)
          decode_prefix_type(arm, child, arm_prefix, callback_arm_prefix, array_level, depth + 1, reader, budget, observer, reject_json_descendants, capture_prefix_fragment, register_prefixes_with_parent, nested_context, json_prefixes, json_leaf_key.try { |key| key.with_child(index) }, capture_prefix_slice, bare_inferred_json_origin, virtual_root_dynamic, statistics_context, statistics_offset_observer, owner_statistics_offset_observer)
        end
      when BinaryDataType::TAG_ARRAY, BinaryDataType::TAG_NESTED
        decode_prefix_type(type.child_at(0), logical_name(path, ".elements", budget), physical_prefix, callback_prefix, array_level + 1, depth + 1, reader, budget, observer, reject_json_descendants, capture_prefix_fragment, register_prefixes_with_parent, nested_context, json_prefixes, json_leaf_key.try { |key| key.with_child(0) }, capture_prefix_slice, bare_inferred_json_origin, virtual_root_dynamic, statistics_context, statistics_offset_observer, owner_statistics_offset_observer)
      when BinaryDataType::TAG_NULLABLE
        decode_prefix_type(type.child_at(0), logical_name(path, ".nested", budget), physical_prefix, callback_prefix, array_level, depth + 1, reader, budget, observer, reject_json_descendants, capture_prefix_fragment, register_prefixes_with_parent, nested_context, json_prefixes, json_leaf_key.try { |key| key.with_child(0) }, capture_prefix_slice, bare_inferred_json_origin, virtual_root_dynamic, statistics_context, statistics_offset_observer, owner_statistics_offset_observer)
      when BinaryDataType::TAG_SIMPLE_AGGREGATE
        decode_prefix_type(type.child_at(0), path, physical_prefix, callback_prefix, array_level, depth + 1, reader, budget, observer, reject_json_descendants, capture_prefix_fragment, register_prefixes_with_parent, nested_context, json_prefixes, json_leaf_key.try { |key| key.with_child(0) }, capture_prefix_slice, bare_inferred_json_origin, virtual_root_dynamic, statistics_context, statistics_offset_observer, owner_statistics_offset_observer)
      when BinaryDataType::TAG_UNNAMED_TUPLE, BinaryDataType::TAG_NAMED_TUPLE
        type.child_count.times do |index|
          child = indexed_path(path, ".field.", index, budget)
          field_prefix = append_tuple_field(physical_prefix, type, index, budget)
          callback_field_prefix = append_tuple_field(callback_prefix, type, index, budget)
          decode_prefix_type(type.child_at(index), child, field_prefix, callback_field_prefix, array_level, depth + 1, reader, budget, observer, reject_json_descendants, capture_prefix_fragment, register_prefixes_with_parent, nested_context, json_prefixes, json_leaf_key.try { |key| key.with_child(index) }, capture_prefix_slice, bare_inferred_json_origin, virtual_root_dynamic, statistics_context, statistics_offset_observer, owner_statistics_offset_observer)
        end
      when BinaryDataType::TAG_MAP
        decode_prefix_type(type.child_at(0), logical_name(path, ".elements.field.0", budget), append_escaped_field(physical_prefix, "keys", budget), append_escaped_field(callback_prefix, "keys", budget), array_level + 1, depth + 1, reader, budget, observer, reject_json_descendants, capture_prefix_fragment, register_prefixes_with_parent, nested_context, json_prefixes, json_leaf_key.try { |key| key.with_child(0) }, capture_prefix_slice, bare_inferred_json_origin, virtual_root_dynamic, statistics_context, statistics_offset_observer, owner_statistics_offset_observer)
        decode_prefix_type(type.child_at(1), logical_name(path, ".elements.field.1", budget), append_escaped_field(physical_prefix, "values", budget), append_escaped_field(callback_prefix, "values", budget), array_level + 1, depth + 1, reader, budget, observer, reject_json_descendants, capture_prefix_fragment, register_prefixes_with_parent, nested_context, json_prefixes, json_leaf_key.try { |key| key.with_child(1) }, capture_prefix_slice, bare_inferred_json_origin, virtual_root_dynamic, statistics_context, statistics_offset_observer, owner_statistics_offset_observer)
      when BinaryDataType::TAG_LOW_CARDINALITY
        role = logical_name(path, ".dictionary", budget)
        prefix_name = append_name(physical_prefix, ".dict_prefix", budget)
        callback_prefix_name = append_name(callback_prefix, ".dict_prefix", budget)
        if register_prefixes_with_parent
          if reader.responds_to?(:add_low_cardinality_dictionary_prefix)
            reader.add_low_cardinality_dictionary_prefix(role, callback_prefix_name)
          else
            raise ArgumentError.new("prefix traversal requested LowCardinality registration from a reader without add_low_cardinality_dictionary_prefix")
          end
        else
          prefix_bytes = if capture = capture_prefix_slice
                           slice = take_inline_fragment_slice(reader, prefix_name, callback_prefix_name)
                           capture.call(slice)
                           slice.bytes
                         else
                           take_fixed_prefix(
                             reader,
                             prefix_name,
                             callback_prefix_name,
                             OBJECT_SHARED_PATH_LOW_CARDINALITY_VERSION_BYTES,
                           )
                         end
          unless prefix_bytes.size == OBJECT_SHARED_PATH_LOW_CARDINALITY_VERSION_BYTES
            raise CorruptPartError.new("inline Object LowCardinality prefix is not eight bytes")
          end
          capture_prefix_fragment.try(&.call(prefix_name, prefix_bytes))
        end
      when BinaryDataType::TAG_JSON
        if reject_json_descendants
          raise UnsupportedFormatError.new("nested JSON descendants are outside the inline child-plan frontier")
        end
        context = nested_context || raise(UnsupportedFormatError.new("JSON per-path physical substreams require the named JSON-child reader"))
        prefixes = json_prefixes || raise(UnsupportedFormatError.new("inline JSON prefix map is missing"))
        key = json_leaf_key || raise(UnsupportedFormatError.new("inline JSON prefix has no descriptor-relative leaf key"))
        prefix = ObjectDocumentInlinePlanReader.read_json_leaf_prefix(
          reader,
          type,
          key,
          depth,
          physical_prefix,
          callback_prefix,
          array_level.to_u64,
          context,
          budget,
          bare_inferred_json_origin,
          statistics_context,
          statistics_offset_observer,
        )
        if prefix.key != key || prefixes.has_key?(key)
          raise CorruptPartError.new("inline JSON prefix identity is duplicated or inconsistent")
        end
        budget.ensure_future_nodes(1_u64)
        budget.charge_node
        prefixes[key] = prefix
      end
      nil
    end

    private def self.decode_type(
      type : BinaryDataType,
      path : String,
      physical_prefix : String,
      callback_prefix : String,
      array_level : Int32,
      reader : T,
      budget : BinaryCodecBudget,
      profile : BinaryBulkProfile,
      nested_context : ObjectSharedNestedSerializationContext? = nil,
      json_prefixes : ObjectSharedPathJsonTapeCodec::PrefixMap? = nil,
      json_leaf_key : BinaryDynamicJsonLeafKey? = nil,
    ) : Nil forall T
      case type.tag
      when BinaryDataType::TAG_DYNAMIC
        structure = reader.structure_for(path)
        role = logical_name(path, ".discriminators", budget)
        body_name = append_name(callback_prefix, ".variant_discr", budget)
        reader.add_discriminator_body(role, body_name)
        arms = canonical_arms(structure, budget)
        arms.each_with_index do |arm, index|
          child = indexed_path(path, ".arm.", index, budget)
          if index == structure.shared_index
            arm_prefix = append_name(physical_prefix, ".SharedVariant", budget)
            callback_arm_prefix = append_name(callback_prefix, ".SharedVariant", budget)
          else
            arm_prefix = if nested_context.nil?
                           append_type_component(physical_prefix, arm, budget)
                         else
                           append_escaped_type_component(physical_prefix, arm, budget)
                         end
            callback_arm_prefix = append_type_component(callback_prefix, arm, budget)
          end
          arm_key = BinaryDynamicJsonLeafKey.new(path, index, [] of Int32)
          decode_type(arm, child, arm_prefix, callback_arm_prefix, array_level, reader, budget, profile, nested_context, json_prefixes, arm_key)
        end
      when BinaryDataType::TAG_VARIANT
        role = logical_name(path, ".discriminators", budget)
        body_name = append_name(callback_prefix, ".variant_discr", budget)
        reader.add_discriminator_body(role, body_name)
        type.child_count.times do |index|
          arm = type.child_at(index)
          child = indexed_path(path, ".arm.", index, budget)
          arm_prefix = if nested_context.nil?
                         append_type_component(physical_prefix, arm, budget)
                       else
                         append_escaped_type_component(physical_prefix, arm, budget)
                       end
          callback_arm_prefix = append_type_component(callback_prefix, arm, budget)
          decode_type(arm, child, arm_prefix, callback_arm_prefix, array_level, reader, budget, profile, nested_context, json_prefixes, json_leaf_key.try { |key| key.with_child(index) })
        end
      when BinaryDataType::TAG_STRING
        if profile.with_size_stream?
          reader.add_lane(logical_name(path, ".string_sizes", budget), reader.take(append_name(callback_prefix, ".size", budget)))
        end
        reader.add_lane(logical_name(path, ".data", budget), reader.take(callback_prefix))
      when BinaryDataType::TAG_ARRAY, BinaryDataType::TAG_NESTED
        reader.add_lane(logical_name(path, ".sizes", budget), reader.take(append_name(callback_prefix, ".size#{array_level}", budget)))
        decode_type(type.child_at(0), logical_name(path, ".elements", budget), physical_prefix, callback_prefix, array_level + 1, reader, budget, profile, nested_context, json_prefixes, json_leaf_key.try { |key| key.with_child(0) })
      when BinaryDataType::TAG_NULLABLE
        reader.add_lane(logical_name(path, ".nulls", budget), reader.take(append_name(callback_prefix, ".null", budget)))
        decode_type(type.child_at(0), logical_name(path, ".nested", budget), physical_prefix, callback_prefix, array_level, reader, budget, profile, nested_context, json_prefixes, json_leaf_key.try { |key| key.with_child(0) })
      when BinaryDataType::TAG_SIMPLE_AGGREGATE
        decode_type(type.child_at(0), path, physical_prefix, callback_prefix, array_level, reader, budget, profile, nested_context, json_prefixes, json_leaf_key.try { |key| key.with_child(0) })
      when BinaryDataType::TAG_UNNAMED_TUPLE, BinaryDataType::TAG_NAMED_TUPLE
        if type.child_count == 0
          reader.add_lane(logical_name(path, ".data", budget), reader.take(callback_prefix))
        else
          type.child_count.times do |index|
            field_prefix = append_tuple_field(physical_prefix, type, index, budget)
            callback_field_prefix = append_tuple_field(callback_prefix, type, index, budget)
            child = indexed_path(path, ".field.", index, budget)
            decode_type(type.child_at(index), child, field_prefix, callback_field_prefix, array_level, reader, budget, profile, nested_context, json_prefixes, json_leaf_key.try { |key| key.with_child(index) })
          end
        end
      when BinaryDataType::TAG_MAP
        reader.add_lane(logical_name(path, ".sizes", budget), reader.take(append_name(callback_prefix, ".size#{array_level}", budget)))
        key_path = logical_name(path, ".elements.field.0", budget)
        decode_type(type.child_at(0), key_path, append_escaped_field(physical_prefix, "keys", budget), append_escaped_field(callback_prefix, "keys", budget), array_level + 1, reader, budget, profile, nested_context, json_prefixes, json_leaf_key.try { |key| key.with_child(0) })
        value_path = logical_name(path, ".elements.field.1", budget)
        decode_type(type.child_at(1), value_path, append_escaped_field(physical_prefix, "values", budget), append_escaped_field(callback_prefix, "values", budget), array_level + 1, reader, budget, profile, nested_context, json_prefixes, json_leaf_key.try { |key| key.with_child(1) })
      when BinaryDataType::TAG_LOW_CARDINALITY
        dictionary_role = logical_name(path, ".dictionary", budget)
        dictionary_name = append_name(callback_prefix, ".dict", budget)
        reader.add_low_cardinality_dictionary_body(dictionary_role, dictionary_name)
        indexes_role = logical_name(path, ".indexes", budget)
        reader.add_lane(indexes_role, reader.take(callback_prefix))
      when BinaryDataType::TAG_QBIT
        qbit = type.qbit_type || raise CorruptPartError.new("QBit bulk descriptor is missing its nominal type")
        plane = 0
        while plane < qbit.plane_count
          role = indexed_path(path, BinaryQBitBulkCodec::ROLE_SUFFIX, plane, budget)
          name = append_escaped_field(callback_prefix, (plane + 1).to_s, budget)
          reader.add_lane(role, reader.take(name))
          plane += 1
        end
      when BinaryDataType::TAG_JSON
        if context = nested_context
          prefixes = json_prefixes || raise(UnsupportedFormatError.new("inline JSON body prefix map is missing"))
          key = json_leaf_key || raise(UnsupportedFormatError.new("inline JSON body has no descriptor-relative leaf key"))
          prefix = prefixes[key]? || raise(CorruptPartError.new("inline JSON body has no matching prefix"))
          ObjectSharedPathJsonTapeCodec.capture_body!(prefix, reader, profile, budget)
        else
          raise UnsupportedFormatError.new("JSON per-path physical substreams are not admitted")
        end
      else
        reader.add_lane(logical_name(path, ".data", budget), reader.take(callback_prefix))
      end
      nil
    end

    private def self.canonical_arms(structure : DynamicStructure, budget : BinaryCodecBudget) : Array(BinaryDataType)
      count = structure.canonical_variant_count
      budget.ensure_future_elements(count.to_u64)
      budget.charge_elements(count.to_u64)
      arms = Array(BinaryDataType?).new(count, nil)
      arms[structure.shared_index] = BinaryDataType.primitive("String")
      structure.type_count.times do |index|
        arm = structure.type_at(index)
        canonical = structure.canonical_index_for(arm)
        if arms[canonical]?
          raise CorruptPartError.new("Dynamic canonical arm roster is duplicated")
        end
        arms[canonical] = arm
      end
      Array(BinaryDataType).new(count) do |index|
        arms[index] || raise(CorruptPartError.new("Dynamic canonical arm roster is incomplete"))
      end
    rescue ex : ArgumentError
      raise CorruptPartError.new("Dynamic canonical arm roster is invalid: #{ex.message}")
    end

    private def self.add_structure_emission(
      emissions : Array(Emission),
      name : String,
      path : String,
      budget : BinaryCodecBudget,
    ) : Nil
      reserve_emission(emissions, name, budget)
      emissions << Emission.new(name, nil, path, 0, 0)
    end

    private def self.add_lane_emission(
      emissions : Array(Emission),
      name : String,
      role : String,
      streams : BinaryBulkStreams,
      start : Int32,
      budget : BinaryCodecBudget,
    ) : Nil
      stream = streams.stream(role)
      unless start >= 0 && start <= stream.byte_size
        raise UnsupportedFormatError.new("Object shared path lane start is outside its logical stream")
      end
      reserve_emission(emissions, name, budget)
      emissions << Emission.new(name, role, nil, start, stream.byte_size - start)
    end

    private def self.add_discriminator_prefix_emission(
      emissions : Array(Emission),
      role : String,
      prefix_name : String,
      physical_lanes : Hash(String, Bytes),
      budget : BinaryCodecBudget,
    ) : Nil
      bytes = physical_lanes[role]? || raise(UnsupportedFormatError.new("Object shared path discriminator lane was not framed"))
      if bytes.size < BinaryBulkDiscriminatorFramingAdapter::PREFIX_BYTES
        raise UnsupportedFormatError.new("Object shared path compact lane is shorter than its mode prefix")
      end
      reserve_emission(emissions, prefix_name, budget)
      emissions << Emission.new(prefix_name, role, nil, 0, BinaryBulkDiscriminatorFramingAdapter::PREFIX_BYTES)
      nil
    end

    private def self.add_low_cardinality_prefix_emission(
      emissions : Array(Emission),
      prefix_name : String,
      role : String,
      streams : BinaryBulkStreams,
      budget : BinaryCodecBudget,
    ) : Nil
      stream = streams.stream(role)
      if stream.byte_size < LOW_CARDINALITY_VERSION_BYTES
        raise UnsupportedFormatError.new("LowCardinality dictionary lane is shorter than its version prefix")
      end
      reserve_emission(emissions, prefix_name, budget)
      emissions << Emission.new(prefix_name, role, nil, 0, LOW_CARDINALITY_VERSION_BYTES)
      nil
    end

    private def self.add_discriminator_body_emission(
      emissions : Array(Emission),
      role : String,
      body_name : String,
      physical_lanes : Hash(String, Bytes),
      budget : BinaryCodecBudget,
    ) : Nil
      bytes = physical_lanes[role]? || raise(UnsupportedFormatError.new("Object shared path discriminator lane was not framed"))
      if bytes.size < BinaryBulkDiscriminatorFramingAdapter::PREFIX_BYTES
        raise UnsupportedFormatError.new("Object shared path compact lane is shorter than its mode prefix")
      end
      reserve_emission(emissions, body_name, budget)
      emissions << Emission.new(body_name, role, nil, BinaryBulkDiscriminatorFramingAdapter::PREFIX_BYTES, bytes.size - BinaryBulkDiscriminatorFramingAdapter::PREFIX_BYTES)
      nil
    end

    private def self.append_inline_callbacks(
      emissions : Array(Emission),
      callbacks : Array(ObjectSharedPathJsonTapeCodec::Callback),
      budget : BinaryCodecBudget,
    ) : Nil
      count = callbacks.size.to_u64
      budget.ensure_future_nodes(count)
      callbacks.each do |callback|
        name = callback[0]
        bytes = callback[1]
        reserve_emission(emissions, name, budget)
        emissions << Emission.new(name, nil, nil, 0, bytes.size, bytes)
      end
      nil
    end

    private def self.reserve_emission(emissions : Array(Emission), name : String, budget : BinaryCodecBudget) : Nil
      budget.ensure_future_nodes(1_u64)
      budget.ensure_future_elements(name.bytesize.to_u64 + 1_u64)
      budget.charge_node
      budget.charge_elements(name.bytesize.to_u64 + 1_u64)
      nil
    end

    private def self.materialize(
      emissions : Array(Emission),
      roles : Array(String),
      structures : BinaryDynamicStructureStreams,
      streams : BinaryBulkStreams,
      physical_lanes : Hash(String, Bytes),
      budget : BinaryCodecBudget,
      json_fragments : ObjectSharedPathJsonTapeCodec::FragmentMap? = nil,
      json_fragment_keys : Array(BinaryDynamicJsonLeafKey)? = nil,
    ) : ObjectSharedPathStreams
      total = structures.total_input_byte_size
      roles.each do |role|
        stream = streams.stream(role)
        lane_size = if role.ends_with?(".discriminators")
                      BinaryBulkDiscriminatorFramingAdapter.physical_size(stream, DynamicDiscriminatorBodyValidator::COMPACT_MODE).to_u64
                    else
                      stream.byte_size.to_u64
                    end
        total = checked_add(total, lane_size, true)
      end
      emissions.each do |emission|
        if bytes = emission.inline_bytes
          total = checked_add(total, bytes.size.to_u64, true)
        end
      end
      if total > Int32::MAX.to_u64
        raise UnsupportedFormatError.new("Object shared path Data slice exceeds the supported byte domain")
      end

      event_name_work = 0_u64
      emissions.each do |emission|
        event_name_work = checked_add(event_name_work, emission.name.bytesize.to_u64, true)
      end
      event_count = emissions.size.to_u64
      budget.ensure_future_nodes(event_count)
      retained_event_work = checked_add(event_name_work, event_count, true)
      retained_event_work = checked_add(retained_event_work, event_count, true)
      budget.ensure_future_elements(retained_event_work)
      # One output buffer, one detached public stream buffer, and temporary
      # copies returned for structure blobs are all bounded before allocation.
      copy_work = checked_add(checked_add(total, total, true), structures.total_input_byte_size, true)
      budget.ensure_wire_bytes(copy_work)
      event_count.times { budget.charge_node }
      budget.charge_elements(retained_event_work)
      budget.charge_wire_bytes(copy_work)

      output = Bytes.new(total.to_i32)
      events = Array(ObjectSharedPathSubstreamEvent).new(emissions.size)
      cursor = 0_i32
      emissions.each do |emission|
        events << ObjectSharedPathSubstreamEvent.new(emission.name, cursor.to_u64)
        if path = emission.structure_path
          bytes = structures.structure_bytes_for(path)
          if bytes.size != 0
            output[cursor, bytes.size].copy_from(bytes)
          end
          cursor += bytes.size
        elsif role = emission.role
          if role.ends_with?(".discriminators")
            bytes = physical_lanes[role]
            emission.size.times do |offset|
              output[cursor + offset] = bytes[emission.start + offset]
            end
          else
            stream = streams.stream(role)
            emission.size.times do |offset|
              output[cursor + offset] = stream.byte_at(emission.start + offset)
            end
          end
          cursor += emission.size
        elsif bytes = emission.inline_bytes
          if bytes.size != 0
            output[cursor, bytes.size].copy_from(bytes)
          end
          cursor += bytes.size
        else
          raise UnsupportedFormatError.new("Object shared path output emission has no source")
        end
      end
      unless cursor == output.size
        raise UnsupportedFormatError.new("Object shared path output schedule disagrees with its measured size")
      end
      callback_relocations = if fragments = json_fragments
                               keys = json_fragment_keys || raise(UnsupportedFormatError.new("inline JSON callback keys are missing"))
                               inline_callback_relocations(fragments, keys, emissions, budget)
                             else
                               if json_fragment_keys
                                 raise UnsupportedFormatError.new("inline JSON callback keys exist without child fragments")
                               end
                               [] of ObjectSharedInlineCallbackRelocation
                             end
      ObjectSharedPathStreams.new(output, events, nil, callback_relocations)
    end

    private def self.inline_callback_relocations(
      fragments : ObjectSharedPathJsonTapeCodec::FragmentMap,
      keys : Array(BinaryDynamicJsonLeafKey),
      emissions : Array(Emission),
      budget : BinaryCodecBudget,
    ) : Array(ObjectSharedInlineCallbackRelocation)
      unless keys.size == fragments.size
        raise UnsupportedFormatError.new("inline JSON callback keys do not match their prepared child layouts")
      end
      relocation_count = 0_u64
      keys.each do |key|
        layout = fragments[key]? || raise(UnsupportedFormatError.new("inline JSON callback layout is missing for a prepared leaf"))
        relocation_count = checked_add(relocation_count, layout.relocation_count.to_u64, true)
      end
      return [] of ObjectSharedInlineCallbackRelocation if relocation_count == 0_u64
      unless relocation_count <= Int32::MAX.to_u64
        raise UnsupportedFormatError.new("inline JSON relocation roster exceeds the supported domain")
      end

      callback_count = emissions.size.to_u64
      callback_range_elements = callback_count * 2_u64
      validation_work = relocation_validation_work(relocation_count)
      retained_elements = relocation_count * 2_u64
      total_elements = checked_add(
        checked_add(callback_range_elements, validation_work, true),
        retained_elements,
        true,
      )
      budget.ensure_future_nodes(checked_add(callback_count, relocation_count, true))
      budget.ensure_future_elements(total_elements)

      retained_name_bytes = 0_u64
      keys.each do |key|
        layout = fragments[key]
        layout.relocation_count.times do |index|
          relocation = layout.relocation_at(index)
          retained_name_bytes = checked_add(retained_name_bytes, relocation.source_callback_byte_size.to_u64, true)
          retained_name_bytes = checked_add(retained_name_bytes, relocation.target_callback_byte_size.to_u64, true)
        end
      end
      budget.ensure_wire_bytes(retained_name_bytes)
      budget.charge_wire_bytes(retained_name_bytes) if retained_name_bytes > 0_u64
      callback_count.times { budget.charge_node }
      relocation_count.times { budget.charge_node }
      budget.charge_elements(total_elements) if total_elements > 0_u64

      callback_ranges = Hash(String, Tuple(UInt64, UInt64)).new(initial_capacity: emissions.size)
      cursor = 0_u64
      emissions.each do |emission|
        finish = checked_add(cursor, emission.size.to_u64, true)
        if callback_ranges.has_key?(emission.name)
          raise UnsupportedFormatError.new("inline JSON callback event name is duplicated")
        end
        callback_ranges[emission.name] = {cursor, finish}
        cursor = finish
      end

      source_fields = Array(Tuple(String, UInt64, UInt64)).new(relocation_count.to_i)
      keys.each do |key|
        layout = fragments[key]
        layout.relocation_count.times do |index|
          relocation = layout.relocation_at(index)
          source_name = relocation.source_callback
          target_name = relocation.target_callback
          source = callback_ranges[source_name]? ||
                   raise(UnsupportedFormatError.new("inline JSON relocation source is not in the event roster"))
          target = callback_ranges[target_name]? ||
                   raise(UnsupportedFormatError.new("inline JSON relocation target is not in the event roster"))
          source_size = source[1] - source[0]
          target_size = target[1] - target[0]
          source_end = checked_add(relocation.source_offset, ObjectSharedInlineCallbackRelocation::COORDINATE_BYTES, true)
          unless source_end <= source_size && relocation.target_offset <= target_size
            raise UnsupportedFormatError.new("inline JSON relocation exceeds its callback event extent")
          end
          source_fields << {source_name, relocation.source_offset, source_end}
        end
      end
      unless source_fields.size.to_u64 == relocation_count
        raise UnsupportedFormatError.new("inline JSON relocation validation roster changed")
      end
      source_fields.sort! do |left, right|
        name_order = left[0] <=> right[0]
        name_order == 0 ? left[1] <=> right[1] : name_order
      end
      source_fields.each_cons(2) do |pair|
        left = pair[0]
        right = pair[1]
        if left[0] == right[0] && right[1] < left[2]
          raise UnsupportedFormatError.new("inline JSON callback relocation source fields overlap")
        end
      end

      result = Array(ObjectSharedInlineCallbackRelocation).new(relocation_count.to_i)
      keys.each do |key|
        layout = fragments[key]
        layout.relocation_count.times do |index|
          result << layout.relocation_at(index)
        end
      end
      result
    end

    private def self.relocation_validation_work(count : UInt64) : UInt64
      return 0_u64 if count == 0_u64
      if count > UInt64::MAX // 3_u64
        raise UnsupportedFormatError.new("inline JSON relocation validation work overflows UInt64")
      end
      levels = 0_u64
      remaining = count - 1_u64
      while remaining > 0_u64
        levels += 1_u64
        remaining >>= 1
      end
      if levels > 0_u64 && count > UInt64::MAX // levels
        raise UnsupportedFormatError.new("inline JSON relocation validation work overflows UInt64")
      end
      sort_work = count * levels
      base_work = count * 3_u64
      if sort_work > UInt64::MAX - base_work
        raise UnsupportedFormatError.new("inline JSON relocation validation work overflows UInt64")
      end
      base_work + sort_work
    end

    private def self.take_inline_fragment_slice(
      reader : T,
      canonical_physical_name : String,
      raw_callback_name : String,
    ) : ObjectSharedInlineCallbackReadSlice forall T
      if reader.responds_to?(:take_physical_inline_fragment_slice)
        reader.take_physical_inline_fragment_slice(canonical_physical_name, raw_callback_name)
      else
        reader.take_inline_fragment_slice(canonical_physical_name, raw_callback_name)
      end
    end

    private def self.take_fixed_prefix(
      reader : T,
      canonical_physical_name : String,
      raw_callback_name : String,
      size : Int32,
    ) : Bytes forall T
      if reader.responds_to?(:take_physical_exact)
        reader.take_physical_exact(canonical_physical_name, raw_callback_name, size)
      elsif reader.responds_to?(:take_exact)
        reader.take_exact(raw_callback_name, size)
      else
        reader.take_inline_fragment(raw_callback_name)
      end
    end

    private def self.with_grammar_extent(
      reader : T,
      canonical_physical_name : String,
      raw_callback_name : String,
      &block : Bytes -> Tuple(U, Int32)
    ) : Tuple(U, Bytes) forall T, U
      if reader.responds_to?(:with_physical_grammar_extent)
        reader.with_physical_grammar_extent(canonical_physical_name, raw_callback_name) do |bytes|
          yield bytes
        end
      else
        reader.with_grammar_extent(raw_callback_name) do |bytes|
          yield bytes
        end
      end
    end

    private def self.append_name(prefix : String, suffix : String, budget : BinaryCodecBudget) : String
      size = checked_add(prefix.bytesize.to_u64, suffix.bytesize.to_u64, true)
      budget.ensure_future_elements(size)
      budget.charge_elements(size)
      PhysicalStreamName.append_literal(prefix, suffix)
    end

    private def self.append_type_component(prefix : String, type : BinaryDataType, budget : BinaryCodecBudget) : String
      bounds = BinaryTypeNameBudget.measure(type, budget)
      work = checked_add(prefix.bytesize.to_u64, checked_add(bounds[1], 1_u64, true), true)
      budget.ensure_future_elements(work)
      budget.charge_elements(work)
      name = type.name
      PhysicalStreamName.append_literal(prefix, ".#{name}")
    end

    private def self.append_escaped_type_component(prefix : String, type : BinaryDataType, budget : BinaryCodecBudget) : String
      bounds = BinaryTypeNameBudget.measure(type, budget)
      if bounds[1] > UInt64::MAX // 3_u64
        raise UnsupportedFormatError.new("inline Object escaped type-name size overflows UInt64")
      end
      work = checked_add(prefix.bytesize.to_u64, checked_add(bounds[1] * 3_u64, 1_u64, true), true)
      budget.ensure_future_elements(work)
      budget.charge_elements(work)
      name = BinaryTypeNameBudget.materialize(type, budget, bounds)
      PhysicalStreamName.append_escaped_component(prefix, name)
    end

    private def self.append_tuple_field(prefix : String, type : BinaryDataType, index : Int32, budget : BinaryCodecBudget) : String
      raw_size = if type.named_tuple?
                   type.field_name_byte_size(index).to_u64
                 else
                   decimal_digits(index.to_u64).to_u64
                 end
      escaped_bound = raw_size * 3_u64 + 3_u64
      work = checked_add(prefix.bytesize.to_u64, escaped_bound, true)
      budget.ensure_future_elements(work)
      budget.charge_elements(work)
      raw = type.named_tuple? ? type.field_name_at(index) : (index + 1).to_s
      PhysicalStreamName.append_escaped_field(prefix, raw)
    end

    private def self.append_escaped_field(prefix : String, raw : String, budget : BinaryCodecBudget) : String
      raw_size = raw.bytesize.to_u64
      escaped_bound = raw_size * 3_u64 + 3_u64
      work = checked_add(prefix.bytesize.to_u64, escaped_bound, true)
      budget.ensure_future_elements(work)
      budget.charge_elements(work)
      PhysicalStreamName.append_escaped_field(prefix, raw)
    end

    private def self.logical_name(path : String, suffix : String, budget : BinaryCodecBudget) : String
      size = checked_add(path.bytesize.to_u64, suffix.bytesize.to_u64, true)
      budget.ensure_future_elements(size)
      budget.charge_elements(size)
      String.build(size.to_i) { |io| io << path << suffix }
    end

    private def self.indexed_path(path : String, suffix : String, index : Int32, budget : BinaryCodecBudget) : String
      digits = decimal_digits(index.to_u64).to_u64
      size = checked_add(checked_add(path.bytesize.to_u64, suffix.bytesize.to_u64, true), digits, true)
      budget.ensure_future_elements(size)
      budget.charge_elements(size)
      String.build(size.to_i) { |io| io << path << suffix << index }
    end

    private def self.decimal_digits(value : UInt64) : Int32
      digits = 1_i32
      current = value
      while current >= 10_u64
        current //= 10_u64
        digits += 1
      end
      digits
    end

    private def self.checked_add(left : UInt64, right : UInt64, writing : Bool) : UInt64
      if right > UInt64::MAX - left
        if writing
          raise UnsupportedFormatError.new("Object shared path size arithmetic overflows UInt64")
        else
          raise CorruptPartError.new("Object shared path size arithmetic overflows UInt64")
        end
      end
      left + right
    end
  end
end
