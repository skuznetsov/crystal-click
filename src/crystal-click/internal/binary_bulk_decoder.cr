module CrystalClick
  # Recursive reader for the normalized per-mark physical-lane profile.
  module BinaryBulkDecoder
    private COLUMNAR_BOOL_TYPE   = BinaryDataType.primitive("Bool")
    private COLUMNAR_BOOL_VALUES = {
      BinaryValue.bool(COLUMNAR_BOOL_TYPE, false),
      BinaryValue.bool(COLUMNAR_BOOL_TYPE, true),
    }

    # :nodoc:
    # Identify only the immutable values emitted by the admitted columnar
    # Bool lane. Generic fallback values remain owned BinaryValues.
    def self.cached_columnar_bool_value?(value : BinaryValue) : Bool?
      return false if value.same?(COLUMNAR_BOOL_VALUES[0])
      return true if value.same?(COLUMNAR_BOOL_VALUES[1])
      nil
    end

    # Decode one exact Nullable(UInt32) root directly into caller-owned native
    # buffers. The ordinary decoder remains the reference path for every
    # other type and for callers that need BinaryValue ownership.
    def self.decode_nullable_uint32_into(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      budget : BinaryCodecBudget,
      values : Slice(UInt32),
      nulls : Slice(UInt8),
      first_mark : Int = 0,
      mark_count : Int = 1,
      profile : BinaryBulkProfile = BinaryBulkProfile.single_stream,
    ) : Nil
      unless nullable_uint32_type?(type)
        raise ArgumentError.new("direct Nullable(UInt32) decode requires the exact ordinary Nullable(UInt32) type")
      end
      unless streams.mark_count == 1 && rows_per_mark.size == 1 && first_mark == 0 && mark_count == 1
        raise ArgumentError.new("direct Nullable(UInt32) decode requires exactly one complete mark")
      end
      selected_rows = rows_per_mark[0]
      if selected_rows > Int32::MAX.to_u64 || values.size.to_u64 != selected_rows || nulls.size.to_u64 != selected_rows
        raise ArgumentError.new("direct Nullable(UInt32) destinations must exactly match the selected row count")
      end

      decode_internal(
        type,
        streams,
        rows_per_mark,
        budget,
        first_mark,
        mark_count,
        profile,
        nil,
        nil,
        1,
        nil,
        BinaryValue,
        {values, nulls},
      )
      nil
    end

    # Decode one exact UInt32 root into caller-owned native storage.
    # Compact JSON typed columns use this form to publish inline scalar cells.
    def self.decode_uint32_into(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      budget : BinaryCodecBudget,
      destination : Slice(UInt32),
      first_mark : Int = 0,
      mark_count : Int = 1,
      profile : BinaryBulkProfile = BinaryBulkProfile.single_stream,
    ) : Nil
      unless uint32_type?(type)
        raise ArgumentError.new("direct UInt32 decode requires the exact ordinary UInt32 type")
      end
      unless streams.mark_count == 1 && rows_per_mark.size == 1 && first_mark == 0 && mark_count == 1
        raise ArgumentError.new("direct UInt32 decode requires exactly one complete mark")
      end
      selected_rows = rows_per_mark[0]
      if selected_rows > Int32::MAX.to_u64 || destination.size.to_u64 != selected_rows
        raise ArgumentError.new("direct UInt32 destination must exactly match the selected row count")
      end

      decode_internal(
        type,
        streams,
        rows_per_mark,
        budget,
        first_mark,
        mark_count,
        profile,
        nil,
        nil,
        1,
        nil,
        BinaryValue,
        nil,
        nil,
        false,
        nil,
        uint32_target: destination,
      )
      nil
    end

    def self.decode(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      budget : BinaryCodecBudget,
      first_mark : Int,
      mark_count : Int?,
      profile : BinaryBulkProfile,
      dynamic_plan : BinaryDynamicBulkPlan? = nil,
      json_object_reader : BinaryDynamicBulkJsonObjectReader? = nil,
      shared_value_depth_origin : Int = 1,
      json_leaf_key : BinaryDynamicJsonLeafKey? = nil,
      reuse_bool_values : Bool = false,
    ) : Array(Array(BinaryValue))
      decode_internal(
        type,
        streams,
        rows_per_mark,
        budget,
        first_mark,
        mark_count,
        profile,
        dynamic_plan,
        json_object_reader,
        shared_value_depth_origin,
        json_leaf_key,
        BinaryValue,
        nil,
        nil,
        reuse_bool_values,
      )
    end

    # Internal single-path comparison decoder. Exact Dynamic String actuals
    # are returned as read-only Data spans; every other actual keeps the
    # ordinary BinaryValue walk. The path codec admits one selected mark and
    # retains the owning Data snapshot while consuming these spans.
    def self.decode_for_path_copy_verification(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      budget : BinaryCodecBudget,
      first_mark : Int,
      mark_count : Int?,
      profile : BinaryBulkProfile,
      dynamic_plan : BinaryDynamicBulkPlan? = nil,
      json_object_reader : BinaryDynamicBulkJsonObjectReader? = nil,
      shared_value_depth_origin : Int = 1,
      json_leaf_key : BinaryDynamicJsonLeafKey? = nil,
      destination : Array(BinaryValue | Bytes)? = nil,
    ) : Array(BinaryValue | Bytes)
      destination.try(&.clear)
      begin
        unless type.tag == BinaryDataType::TAG_DYNAMIC
          raise ArgumentError.new("path Copy comparison requires a Dynamic root")
        end
        unless streams.mark_count == 1 && rows_per_mark.size == 1 && first_mark == 0 && mark_count == 1
          raise ArgumentError.new("path Copy comparison requires exactly one complete mark")
        end

        decode_internal(
          type,
          streams,
          rows_per_mark,
          budget,
          first_mark,
          mark_count,
          profile,
          dynamic_plan,
          json_object_reader,
          shared_value_depth_origin,
          json_leaf_key,
          BinaryValue | Bytes,
          path_comparison_rows: destination,
        )[0]
      rescue ex
        destination.try(&.clear)
        raise ex
      end
    end

    # Compact JSON columnar String leaves borrow the exact immutable span from
    # their prepared BinaryBulkStream. The caller supplies one destination slot
    # per source row; the complete stream is still consumed through the common
    # role cursors before this method returns.
    def self.decode_compact_columnar_string_slices(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      budget : BinaryCodecBudget,
      destination : Slice(Bytes),
      first_mark : Int = 0,
      mark_count : Int = 1,
      profile : BinaryBulkProfile = BinaryBulkProfile.single_stream,
    ) : Nil
      unless type.tag == BinaryDataType::TAG_STRING && type.child_count == 0
        raise ArgumentError.new("Compact columnar String borrowing requires an exact String leaf")
      end
      unless streams.mark_count == 1 && rows_per_mark.size == 1 && first_mark == 0 && mark_count == 1
        raise ArgumentError.new("Compact columnar String borrowing requires exactly one complete mark")
      end
      unless destination.size.to_u64 == rows_per_mark[0]
        raise ArgumentError.new("Compact columnar String destination must match the complete mark row count")
      end

      decode_internal(
        type,
        streams,
        rows_per_mark,
        budget,
        first_mark,
        mark_count,
        profile,
        nil,
        nil,
        1,
        nil,
        BinaryValue,
        nil,
        destination,
      )
      nil
    end

    # Mixed Compact JSON Dynamic lanes can retain exact Int64 values inline.
    # The complete lane is consumed through the same role cursors and budget
    # checks as the ordinary BinaryValue decoder.
    def self.decode_compact_columnar_int64_values(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      budget : BinaryCodecBudget,
      destination : Slice(Int64),
      first_mark : Int = 0,
      mark_count : Int = 1,
      profile : BinaryBulkProfile = BinaryBulkProfile.single_stream,
    ) : Nil
      unless int64_type?(type)
        raise ArgumentError.new("Compact columnar Int64 decode requires an exact Int64 leaf")
      end
      unless streams.mark_count == 1 && rows_per_mark.size == 1 && first_mark == 0 && mark_count == 1
        raise ArgumentError.new("Compact columnar Int64 decode requires exactly one complete mark")
      end
      unless destination.size.to_u64 == rows_per_mark[0]
        raise ArgumentError.new("Compact columnar Int64 destination must match the complete mark row count")
      end

      decode_internal(
        type,
        streams,
        rows_per_mark,
        budget,
        first_mark,
        mark_count,
        profile,
        nil,
        nil,
        1,
        nil,
        BinaryValue,
        int64_target: destination,
      )
      nil
    end

    private def self.decode_internal(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      budget : BinaryCodecBudget,
      first_mark : Int,
      mark_count : Int?,
      profile : BinaryBulkProfile,
      dynamic_plan : BinaryDynamicBulkPlan?,
      json_object_reader : BinaryDynamicBulkJsonObjectReader?,
      shared_value_depth_origin : Int,
      json_leaf_key : BinaryDynamicJsonLeafKey?,
      row_type : T.class,
      nullable_uint32_target : Tuple(Slice(UInt32), Slice(UInt8))? = nil,
      string_slice_target : Slice(Bytes)? = nil,
      reuse_bool_values : Bool = false,
      path_comparison_rows : Array(T)? = nil,
      uint32_target : Slice(UInt32)? = nil,
      int64_target : Slice(Int64)? = nil,
    ) : Array(Array(T)) forall T
      if type.geometry_storage_variant?
        raise UnsupportedFormatError.new("Geometry's fixed-order storage Variant cannot be decoded independently")
      end
      unless !budget.writing?
        raise ArgumentError.new("binary bulk decoder requires a read-direction budget")
      end
      columnar_bool_values = nil.as(Tuple(BinaryValue, BinaryValue)?)
      if reuse_bool_values
        unless T == BinaryValue && type.tag == BinaryDataType::TAG_BOOL && type.child_count == 0 &&
               dynamic_plan.nil? && json_object_reader.nil? && json_leaf_key.nil? &&
               nullable_uint32_target.nil? && string_slice_target.nil?
          raise ArgumentError.new("columnar Bool cache requires an exact ordinary Bool root")
        end
        columnar_bool_values = COLUMNAR_BOOL_VALUES
      end
      # Generic bulk visits are root-relative (root=1). The shared scalar
      # helper adds this origin to that relative Dynamic depth; Object typed
      # fields pass their absolute descriptor root depth (2).
      budget.ensure_depth(shared_value_depth_origin)
      if dynamic_plan.try(&.has_json_object_bindings?) && json_object_reader.nil?
        corrupt!("bound Dynamic JSON arms require the paired Object child reader")
      end
      root_json_bound = false
      if reader = json_object_reader
        if plan = dynamic_plan
          unless json_leaf_key.nil? && reader.matches_operation?(plan, budget)
            raise ArgumentError.new("Dynamic JSON Object reader does not match the bulk plan")
          end
        elsif key = json_leaf_key
          unless reader.matches_root_operation?(type, key, budget, shared_value_depth_origin)
            raise ArgumentError.new("inferred Dynamic JSON Object reader does not match the root leaf")
          end
          root_json_bound = true
        else
          raise ArgumentError.new("root Dynamic JSON Object reader requires an exact seed leaf key")
        end
      elsif json_leaf_key
        raise ArgumentError.new("binary bulk JSON seed key has no paired Object reader")
      end

      real_marks = streams.mark_count
      if real_marks < 0 || rows_per_mark.size != real_marks
        corrupt!("binary bulk row-count grid does not match its mark domain")
      end
      selected_first, selected_count = validate_selection(first_mark, mark_count, real_marks)
      if nullable_uint32_target && !(real_marks == 1 && selected_first == 0 && selected_count == 1)
        raise ArgumentError.new("direct Nullable(UInt32) decode requires exactly one complete mark")
      end
      if uint32_target && !(real_marks == 1 && selected_first == 0 && selected_count == 1)
        raise ArgumentError.new("direct UInt32 decode requires exactly one complete mark")
      end
      if int64_target && !(real_marks == 1 && selected_first == 0 && selected_count == 1)
        raise ArgumentError.new("direct Int64 decode requires exactly one complete mark")
      end

      traversal = BinaryCodecContext.new(budget.limits, nil, false, budget, false, false)
      traversal.validate_type_tree(type)
      plan = BinaryBulkTypePlan.new(type, profile, dynamic_plan, budget.limits, false, root_json_bound)
      planned_role_count = plan.role_count
      ordinary_role_count = plan.ordinary_role_count
      has_low_cardinality_sites = ordinary_role_count != planned_role_count
      low_cardinality_plan = if has_low_cardinality_sites
                               {plan.low_cardinality_sites, plan.low_cardinality_shape_roles}
                             end

      # Offset records and parent-supplied per-mark row counts are metadata.
      # Charge and preflight these before allocating the role roster, contexts,
      # or any selected value collection.
      mark_records = real_marks.to_u64
      offsets_per_role = checked_add(mark_records, 1_u64)
      grid_records = checked_multiply(ordinary_role_count, offsets_per_role)
      root_mark_records = type.tag == BinaryDataType::TAG_LOW_CARDINALITY ? 0_u64 : mark_records
      metadata_records = checked_add(grid_records, root_mark_records)
      traversal.preflight_children(metadata_records)
      metadata_records.times { budget.charge_node }

      qbit_column = plan.qbit_column
      roles = plan.roles
      unless roles.size.to_u64 == planned_role_count
        corrupt!("binary bulk role plan changed while it was materialized")
      end
      # The admitted QBit roots have no separate stop-site roster.
      ordinary_roles = if qbit_column || !has_low_cardinality_sites
                         roles
                       else
                         plan.ordinary_roles
                       end
      unless streams.role_count == roles.size && streams.mark_count == real_marks
        corrupt!("binary bulk role set or mark domain is incomplete")
      end
      roles.each do |role|
        unless streams.has_role?(role)
          corrupt!("binary bulk role set is incomplete")
        end
      end

      validate_grids(streams, ordinary_roles, real_marks)

      selected_rows = 0_u64
      rows_per_mark.each do |count|
        if count > Int32::MAX.to_u64
          corrupt!("binary bulk root row count exceeds its supported domain")
        end
      end
      selected_count.times do |offset|
        count = rows_per_mark[selected_first + offset]
        selected_rows = checked_add(selected_rows, count)
      end
      if destination = path_comparison_rows
        unless T == (BinaryValue | Bytes) && type.tag == BinaryDataType::TAG_DYNAMIC && selected_count == 1
          raise ArgumentError.new("path comparison destination requires one selected Dynamic mark")
        end
        unless destination.empty? && destination.remaining_capacity.to_u64 >= selected_rows
          raise ArgumentError.new("path comparison destination does not have empty row capacity")
        end
      end

      qbit_site_roles = if dynamic_plan
                          prepare_dynamic_qbit_site_roles(
                            dynamic_plan,
                            streams,
                            real_marks,
                            selected_first,
                            selected_count,
                            budget,
                          )
                        else
                          prepare_static_qbit_site_roles(
                            plan.qbit_static_sites,
                            streams,
                            real_marks,
                            selected_first,
                            selected_count,
                            budget,
                          )
                        end
      qbit_roles = plan.qbit_plane_roles
      qbit_role_offset = 0
      if column = qbit_column
        BinaryQBitBulkCodec.preflight_materialization!(column, selected_rows, budget.limits, false)
      end
      if site = plan.qbit_array_site
        selected_site_rows = BinaryQBitArrayOccurrenceSchedule.selected_occurrences(
          site, streams, selected_first, selected_count
        )
        BinaryQBitBulkCodec.preflight_materialization!(site.column, selected_site_rows, budget.limits, false)
      end

      minimum = BinaryBulkDefaultValue.measure_excluding_low_cardinality(type, profile, nil, dynamic_plan, root_json_bound)
      minimum_nodes = checked_multiply(selected_rows, minimum.nodes)
      minimum_edges = checked_multiply(selected_rows, minimum.edges)
      budget.ensure_future_nodes(minimum_nodes)
      budget.ensure_future_elements(minimum_edges)

      low_cardinality_values = if site_plan = low_cardinality_plan
                                 BinaryBulkLowCardinalitySiteDecoder.decode(
                                   type,
                                   site_plan[0],
                                   site_plan[1],
                                   plan.low_cardinality_schedule_grid_count,
                                   streams,
                                   rows_per_mark,
                                   budget,
                                   selected_first,
                                   selected_count,
                                   dynamic_plan
                                 )
                               end

      if type.tag == BinaryDataType::TAG_LOW_CARDINALITY
        {% if T == BinaryValue %}
          values = low_cardinality_values || corrupt!("binary bulk root LowCardinality site is missing")
          return values["root"]? || corrupt!("binary bulk root LowCardinality site is missing")
        {% else %}
          corrupt!("path Copy comparison cannot borrow a LowCardinality root")
        {% end %}
      end

      prepaid_shape_roles = if site_plan = low_cardinality_plan
                              site_plan[1]
                            end
      selected_wire_bytes = selected_byte_size(
        streams,
        ordinary_roles,
        prepaid_shape_roles,
        selected_first,
        selected_count,
      )
      budget.ensure_wire_bytes(selected_wire_bytes)
      budget.charge_wire_bytes(selected_wire_bytes)

      result = Array(Array(T)).new(selected_count)
      selected_count.times do |window_offset|
        mark = selected_first + window_offset
        root_count = rows_per_mark[mark].to_i32
        contexts = selected_contexts(streams, ordinary_roles, mark, budget)
        scalar_read_binding = if root_count > 0 && dynamic_plan.nil?
                                root_scalar_read_binding(type, contexts, profile)
                              end
        dynamic_read_bindings = if root_count > 0
                                  if dynamic_structure_plan = dynamic_plan
                                    DynamicMarkReadBindings.new(dynamic_structure_plan, contexts, profile)
                                  end
                                else
                                  nil
                                end
        ensure_minimum_count(type, "root", root_count.to_u64, profile, contexts, budget, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, dynamic_read_bindings, scalar_read_binding)

        traversal.ensure_future_nodes(type.tag == BinaryDataType::TAG_LOW_CARDINALITY ? 0_u64 : root_count.to_u64)
        traversal.ensure_depth(1) if root_count > 0
        if target = nullable_uint32_target
          unless T == BinaryValue && nullable_uint32_type?(type) && dynamic_plan.nil? &&
                 json_object_reader.nil? && json_leaf_key.nil?
            raise ArgumentError.new("direct Nullable(UInt32) target does not match its decoder type")
          end
          decode_nullable_uint32_mark!(
            type,
            root_count,
            contexts,
            traversal,
            budget,
            target[0],
            target[1],
          )
          contexts.each_value(&.ensure_consumed)
          result << ([] of T)
          next
        end
        if target = uint32_target
          unless T == BinaryValue && uint32_type?(type) && nullable_uint32_target.nil? &&
                 string_slice_target.nil? && dynamic_plan.nil? && json_object_reader.nil? && json_leaf_key.nil?
            raise ArgumentError.new("direct UInt32 target does not match its decoder type")
          end
          unless target.size == root_count
            raise ArgumentError.new("direct UInt32 target does not match its decoded row count")
          end
          decode_uint32_mark!(root_count, contexts, traversal, target)
          contexts.each_value(&.ensure_consumed)
          result << ([] of T)
          next
        end
        if target = int64_target
          unless T == BinaryValue && int64_type?(type) && nullable_uint32_target.nil? &&
                 string_slice_target.nil? && uint32_target.nil? && dynamic_plan.nil? &&
                 json_object_reader.nil? && json_leaf_key.nil?
            raise ArgumentError.new("direct Int64 target does not match its exact leaf decoder")
          end
          unless target.size == root_count
            raise ArgumentError.new("direct Int64 target does not match its decoded row count")
          end
          decode_int64_mark!(root_count, contexts, traversal, target)
          contexts.each_value(&.ensure_consumed)
          result << ([] of T)
          next
        end
        if target = string_slice_target
          unless T == BinaryValue && type.tag == BinaryDataType::TAG_STRING && type.child_count == 0 &&
                 nullable_uint32_target.nil? && dynamic_plan.nil? && json_object_reader.nil? && json_leaf_key.nil?
            raise ArgumentError.new("Compact columnar String target does not match its exact leaf decoder")
          end
          unless target.size == root_count
            raise ArgumentError.new("Compact columnar String target does not match its decoded row count")
          end
          root_count.times do |row_index|
            traversal.visit_node(1)
            bytes = read_string_lane_slice("root", contexts, profile, budget, nil, scalar_read_binding)
            target[row_index] = bytes
          end
          contexts.each_value(&.ensure_consumed)
          result << ([] of T)
          next
        end
        {% if T == BinaryValue %}
          # Exact primitive roots have one fixed-width data lane. Keep the
          # ordinary preflight, cursor checks and per-row budget visits, while
          # avoiding the recursive value dispatcher for every scalar.
          if (width = BinaryValue.primitive_numeric_width(type)) && dynamic_plan.nil? && json_object_reader.nil? && json_leaf_key.nil?
            data = contexts["root.data"]? || corrupt!("primitive numeric data lane is missing")
            values = Array(BinaryValue).new(root_count)
            while values.size < root_count
              # Each private payload owner holds at most 32 KiB. A surviving
              # value cannot keep an entire mark or input lane alive.
              count = Math.min(4096, root_count - values.size)
              count.times { traversal.visit_node(1) }
              bytes = data.read_slice(count.to_u64 * width.to_u64)
              BinaryValue.each_fixed_numeric_batch(type, bytes) { |value| values << value }
            end
            contexts.each_value(&.ensure_consumed)
            result << values
            next
          end
        {% end %}
        lc_values_for_mark = Hash(String, Array(BinaryValue)).new
        if mark_values_by_path = low_cardinality_values
          mark_values_by_path.each do |path, mark_values|
            lc_values_for_mark[path] = mark_values[window_offset]
          end
        end
        lc_cursors = Hash(String, Int32).new(0)
        json_object_reader.try(&.begin_mark(mark))
        values = {% if T == BinaryValue %}
                   Array(T).new(root_count) do
                     decode_value(
                       type,
                       "root",
                       1,
                       contexts,
                       traversal,
                       profile,
                       lc_values_for_mark,
                       lc_cursors,
                       dynamic_plan,
                       qbit_roles,
                       qbit_role_offset,
                       qbit_site_roles,
                       json_object_reader,
                       json_leaf_key,
                       shared_value_depth_origin,
                       dynamic_read_bindings,
                       scalar_read_binding,
                       columnar_bool_values,
                     ).as(T)
                   end
                 {% else %}
                   path_comparison_rows || Array(T).new(root_count)
                 {% end %}
        {% unless T == BinaryValue %}
          unless values.empty?
            corrupt!("path comparison destination retained values before decode")
          end
          root_count.times do
            unless type.tag == BinaryDataType::TAG_DYNAMIC
              corrupt!("path Copy comparison borrowed Strings outside a Dynamic root")
            end
            traversal.visit_node(1)
            values << decode_dynamic_value(
              type,
              "root",
              1,
              contexts,
              traversal,
              profile,
              lc_values_for_mark,
              lc_cursors,
              dynamic_plan,
              qbit_roles,
              qbit_role_offset,
              qbit_site_roles,
              json_object_reader,
              shared_value_depth_origin,
              dynamic_read_bindings,
              true,
            ).as(T)
          end
        {% end %}
        contexts.each_value do |context|
          context.ensure_consumed
        end
        lc_values_for_mark.each do |path, mark_values|
          unless (lc_cursors[path]? || 0) == mark_values.size
            corrupt!("binary bulk value traversal did not consume the complete LowCardinality occurrence schedule")
          end
        end
        result << values
      end
      if reader = json_object_reader
        reader.ensure_consumed!
      end
      result
    end

    private def self.nullable_uint32_type?(type : BinaryDataType) : Bool
      type.tag == BinaryDataType::TAG_NULLABLE && type.child_count == 1 &&
        type.child_at(0).tag == BinaryDataType::TAG_UINT32 && type.child_at(0).child_count == 0
    end

    private def self.uint32_type?(type : BinaryDataType) : Bool
      type.tag == BinaryDataType::TAG_UINT32 && type.child_count == 0
    end

    private def self.int64_type?(type : BinaryDataType) : Bool
      type.tag == BinaryDataType::TAG_INT64 && type.child_count == 0
    end

    private def self.decode_uint32_mark!(
      root_count : Int32,
      contexts : Hash(String, BinaryCodecContext),
      traversal : BinaryCodecContext,
      destination : Slice(UInt32),
    ) : Nil
      data = context_for_path_role(contexts, "root", ".data", nil, traversal.budget, nil)
      root_count.times do |row|
        traversal.visit_node(1)
        raw = data.read_slice(sizeof(UInt32).to_u64)
        value = 0_u32
        sizeof(UInt32).times do |index|
          value |= raw[index].to_u32 << (index * 8)
        end
        destination[row] = value
      end
      nil
    end

    private def self.decode_int64_mark!(
      root_count : Int32,
      contexts : Hash(String, BinaryCodecContext),
      traversal : BinaryCodecContext,
      destination : Slice(Int64),
    ) : Nil
      data = context_for_path_role(contexts, "root", ".data", nil, traversal.budget, nil)
      root_count.times do |row|
        traversal.visit_node(1)
        destination[row] = read_u64(data).unsafe_as(Int64)
      end
      nil
    end

    private def self.decode_nullable_uint32_mark!(
      type : BinaryDataType,
      root_count : Int32,
      contexts : Hash(String, BinaryCodecContext),
      traversal : BinaryCodecContext,
      budget : BinaryCodecBudget,
      values : Slice(UInt32),
      nulls : Slice(UInt8),
    ) : Nil
      unless nullable_uint32_type?(type) && values.size == root_count && nulls.size == root_count
        raise ArgumentError.new("direct Nullable(UInt32) buffers do not match the decoded mark")
      end
      child_type = type.child_at(0)
      null_map = context_for_path_role(contexts, "root", ".nulls", nil, budget, nil)
      nested_path = child_path("root", ".nested", nil, budget, nil)
      nested_data = context_for_path_role(contexts, nested_path, ".data", nil, budget, nil)
      root_count.times do |row|
        traversal.visit_node(1)
        flag = null_map.read_byte
        unless flag == 0_u8 || flag == 1_u8
          corrupt!("Nullable bulk null-map flag must be zero or one")
        end
        preflight_child_type(traversal, child_type, 1_u64)
        traversal.ensure_depth(2)
        traversal.visit_node(2)
        raw = nested_data.read_slice(sizeof(UInt32).to_u64)
        value = 0_u32
        sizeof(UInt32).times do |index|
          value |= raw[index].to_u32 << (index * 8)
        end
        values[row] = value
        nulls[row] = flag
      end
      nil
    end

    private def self.validate_selection(first_mark : Int, mark_count : Int?, real_marks : Int32) : {Int32, Int32}
      first = first_mark.to_i128
      marks = real_marks.to_i128
      if first < 0_i128 || first > marks
        corrupt!("binary bulk selected mark range is outside the real mark domain")
      end

      count = mark_count.try(&.to_i128) || (marks - first)
      if count < 0_i128 || count > (marks - first)
        corrupt!("binary bulk selected mark range is outside the real mark domain")
      end
      {first.to_i32, count.to_i32}
    end

    private def self.validate_grids(streams : BinaryBulkStreams, roles : Array(String), real_marks : Int32) : Nil
      expected_offsets = real_marks.to_i64 + 1_i64
      roles.each do |role|
        stream = streams.stream(role)
        unless stream.mark_count == real_marks && stream.offset_count.to_i64 == expected_offsets
          corrupt!("binary bulk lane has an invalid mark-grid length")
        end
        unless stream.offset_at(0) == 0_u64
          corrupt!("binary bulk lane does not begin at offset zero")
        end

        previous = 0_u64
        1.upto(real_marks) do |index|
          current = stream.offset_at(index)
          if current < previous || current > stream.byte_size.to_u64
            corrupt!("binary bulk lane offsets are not monotone within the byte domain")
          end
          previous = current
        end
        unless previous == stream.byte_size.to_u64
          corrupt!("binary bulk lane terminal offset does not match its byte size")
        end
      end
      nil
    end

    private def self.prepare_dynamic_qbit_site_roles(
      dynamic_plan : BinaryDynamicBulkPlan?,
      streams : BinaryBulkStreams,
      real_marks : Int32,
      selected_first : Int32,
      selected_count : Int32,
      budget : BinaryCodecBudget,
    ) : Hash(String, Tuple(QBitType, Array(String)))?
      return nil unless dynamic_plan

      site_count = 0_u64
      role_copy_bytes = 0_u64
      dynamic_plan.each_qbit_site do |site|
        site_count = checked_add(site_count, 1_u64)
        role_copy_bytes = checked_add(role_copy_bytes, site.path_bytesize)
        role_copy_bytes = checked_add(role_copy_bytes, site.plane_role_bytesize)
      end
      return nil if site_count == 0_u64

      # The path and numeric-order role copies below are retained codec work.
      # Bound the aggregate before asking any site for detached strings.
      budget.ensure_wire_bytes(role_copy_bytes)
      budget.charge_wire_bytes(role_copy_bytes)

      sites = Hash(String, Tuple(QBitType, Array(String))).new
      total_materialization = 0_u64
      selected_end = selected_first + selected_count
      dynamic_plan.each_qbit_site do |site|
        path = site.path
        qbit_type = site.qbit_type
        roles = site.plane_roles
        unless roles.size == qbit_type.plane_count
          corrupt!("Dynamic QBit plane-role count does not match its descriptor")
        end
        sites[path] = {qbit_type, roles}

        column = begin
          QBitColumnType.new(qbit_type)
        rescue ex : ArgumentError
          corrupt!("Dynamic QBit descriptor exceeds the bounded plane profile")
        end
        selected_site_rows = 0_u64
        mark = 0
        while mark < real_marks
          expected_size = nil.as(UInt64?)
          roles.each do |role|
            stream = streams.stream(role)
            size = stream.offset_at(mark + 1) - stream.offset_at(mark)
            if previous = expected_size
              unless size == previous
                corrupt!("Dynamic QBit plane lanes disagree on occurrence count")
              end
            else
              expected_size = size
            end
          end
          size = expected_size || corrupt!("Dynamic QBit site has no plane roles")
          width = qbit_type.plane_width.to_u64
          unless size % width == 0_u64
            corrupt!("Dynamic QBit plane lane is not aligned to its row width")
          end
          if mark >= selected_first && mark < selected_end
            selected_site_rows = checked_add(selected_site_rows, size // width)
          end
          mark += 1
        end

        charge = begin
          column.materialization_charge(selected_site_rows)
        rescue ex : ArgumentError
          corrupt!("Dynamic QBit materialization exceeds its bounded range")
        end
        total_materialization = checked_add(total_materialization, charge)
      end

      if total_materialization > budget.limits.max_bytes.to_u64
        corrupt!("Dynamic QBit aggregate materialization exceeds configured byte limit")
      end
      sites
    end

    private def self.prepare_static_qbit_site_roles(
      static_sites : Array(BinaryQBitRecursiveAdmission::StaticSite),
      streams : BinaryBulkStreams,
      real_marks : Int32,
      selected_first : Int32,
      selected_count : Int32,
      budget : BinaryCodecBudget,
    ) : Hash(String, Tuple(QBitType, Array(String)))?
      return nil if static_sites.empty?

      role_copy_bytes = 0_u64
      static_sites.each do |site|
        role_copy_bytes = checked_add(role_copy_bytes, site.path_bytesize)
        role_copy_bytes = checked_add(role_copy_bytes, site.plane_role_bytesize)
      end
      # The lookup map retains detached paths and plane-name arrays. Charge its
      # complete size before allocating any of those copies.
      budget.ensure_wire_bytes(role_copy_bytes)
      budget.charge_wire_bytes(role_copy_bytes)

      sites = Hash(String, Tuple(QBitType, Array(String))).new
      total_materialization = 0_u64
      selected_end = selected_first + selected_count
      static_sites.each do |site|
        path = site.path
        qbit_type = site.qbit_type
        roles = site.plane_roles
        unless roles.size == qbit_type.plane_count
          corrupt!("static QBit plane-role count does not match its descriptor")
        end
        sites[path] = {qbit_type, roles}

        selected_site_rows = 0_u64
        mark = 0
        while mark < real_marks
          expected_size = nil.as(UInt64?)
          roles.each do |role|
            unless streams.has_role?(role)
              corrupt!("static QBit plane lane is missing")
            end
            stream = streams.stream(role)
            size = stream.offset_at(mark + 1) - stream.offset_at(mark)
            if previous = expected_size
              unless size == previous
                corrupt!("static QBit plane lanes disagree on occurrence count")
              end
            else
              expected_size = size
            end
          end
          size = expected_size || corrupt!("static QBit site has no plane roles")
          width = qbit_type.plane_width.to_u64
          unless width > 0_u64 && size % width == 0_u64
            corrupt!("static QBit plane lane is not aligned to its row width")
          end
          if mark >= selected_first && mark < selected_end
            selected_site_rows = checked_add(selected_site_rows, size // width)
          end
          mark += 1
        end

        charge = begin
          site.column.materialization_charge(selected_site_rows)
        rescue ex : ArgumentError
          corrupt!("static QBit materialization exceeds its bounded range")
        end
        total_materialization = checked_add(total_materialization, charge)
      end

      if total_materialization > budget.limits.max_bytes.to_u64
        corrupt!("static QBit aggregate materialization exceeds configured byte limit")
      end
      sites
    end

    private def self.selected_byte_size(
      streams : BinaryBulkStreams,
      roles : Array(String),
      prepaid_full_roles : Array(String)?,
      first_mark : Int32,
      mark_count : Int32,
    ) : UInt64
      total = 0_u64
      finish = first_mark + mark_count
      roles.each do |role|
        if prepaid_roles = prepaid_full_roles
          next if prepaid_roles.includes?(role)
        end
        stream = streams.stream(role)
        mark = first_mark
        while mark < finish
          start_offset = stream.offset_at(mark)
          end_offset = stream.offset_at(mark + 1)
          total = checked_add(total, end_offset - start_offset)
          mark += 1
        end
      end
      total
    end

    private def self.selected_contexts(
      streams : BinaryBulkStreams,
      roles : Array(String),
      mark : Int32,
      budget : BinaryCodecBudget,
    ) : Hash(String, BinaryCodecContext)
      contexts = Hash(String, BinaryCodecContext).new
      roles.each do |role|
        stream = streams.stream(role)
        start_offset = stream.offset_at(mark)
        size = stream.offset_at(mark + 1) - start_offset
        borrowed = stream.borrowed_slice(start_offset, size)
        contexts[role] = BinaryCodecContext.new(budget.limits, borrowed, false, budget, false, false)
      end
      contexts
    end

    # Bind an ordinary scalar root's lane contexts once per mark. Dynamic arm
    # bindings use the same leaf accessors, but their cached path work is
    # charged only when a Dynamic plan is active. Ordinary root paths have
    # always charged no path work, so these zero work values preserve receipts.
    private def self.root_scalar_read_binding(
      type : BinaryDataType,
      contexts : Hash(String, BinaryCodecContext),
      profile : BinaryBulkProfile,
    ) : DynamicArmReadBinding?
      string_type = type.tag == BinaryDataType::TAG_STRING
      direct_leaf = string_type || type.tag == BinaryDataType::TAG_BOOL ||
                    type.tag == BinaryDataType::TAG_NOTHING || !type.fixed_width.nil?
      return nil unless direct_leaf

      data_context = contexts["root.data"]?
      string_sizes_path_work = nil.as(UInt64?)
      string_sizes_context = nil.as(BinaryCodecContext?)
      if string_type && profile.with_size_stream?
        string_sizes_path_work = 0_u64
        string_sizes_context = contexts["root.string_sizes"]?
      end

      DynamicArmReadBinding.new(
        "root",
        0_u64,
        type,
        0_u64,
        data_context,
        string_sizes_path_work,
        string_sizes_context,
        nil,
      )
    end

    # Prove a per-occurrence lower bound in each required role before allocating
    # root or child value arrays. Arrays and Maps can have zero children, so
    # their child lanes deliberately contribute no bound until their sizes are
    # read.
    private def self.ensure_minimum_count(
      type : BinaryDataType,
      path : String,
      count : UInt64,
      profile : BinaryBulkProfile,
      contexts : Hash(String, BinaryCodecContext),
      budget : BinaryCodecBudget,
      dynamic_plan : BinaryDynamicBulkPlan?,
      qbit_roles : Array(String)? = nil,
      qbit_role_offset : Int32 = 0,
      qbit_site_roles : Hash(String, Tuple(QBitType, Array(String)))? = nil,
      dynamic_read_bindings : DynamicMarkReadBindings? = nil,
      scalar_read_binding : DynamicArmReadBinding? = nil,
    ) : Nil
      case type.tag
      when BinaryDataType::TAG_CUSTOM
        ensure_minimum_count(type.child_at(0), path, count, profile, contexts, budget, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, dynamic_read_bindings, scalar_read_binding)
      when BinaryDataType::TAG_QBIT
        qbit_type = type.qbit_type || unsupported!("QBit bulk descriptor is missing its nominal type")
        site_entry = qbit_site_roles.try { |entries| entries[path]? }
        roles = if entry = site_entry
                  unless entry[0] == qbit_type
                    corrupt!("Dynamic QBit site nominal type does not match its actual arm")
                  end
                  entry[1]
                else
                  qbit_roles || unsupported!("QBit bulk plane roles were not planned")
                end
        unless qbit_role_offset >= 0 && qbit_role_offset <= roles.size - qbit_type.plane_count
          corrupt!("QBit bulk plane roles do not match their descriptor")
        end
        qbit_type.plane_count.times do |plane|
          ensure_role_minimum(contexts, roles[qbit_role_offset + plane], count, qbit_type.plane_width.to_u64)
        end
      when BinaryDataType::TAG_AGGREGATE_FUNCTION
        minimum = if type.aggregate_count_type
                    1_u64
                  else
                    BinaryAggregateFunctionStatePlan.for_type(type).minimum_state_bytes.to_u64
                  end
        ensure_path_role_minimum(contexts, path, ".data", nil, count, minimum, budget, dynamic_plan)
      when BinaryDataType::TAG_STRING
        if profile.with_size_stream?
          if binding = scalar_read_binding
            work = binding.string_sizes_path_work || corrupt!("Dynamic String arm has no bound size work")
            ensure_bound_role_minimum(work, binding.string_sizes_context, count, 8_u64, budget, dynamic_plan)
          else
            ensure_path_role_minimum(contexts, path, ".string_sizes", nil, count, 8_u64, budget, dynamic_plan)
          end
        else
          if binding = scalar_read_binding
            work = binding.data_path_work || corrupt!("Dynamic scalar arm has no bound data work")
            ensure_bound_role_minimum(work, binding.data_context, count, 1_u64, budget, dynamic_plan)
          else
            ensure_path_role_minimum(contexts, path, ".data", nil, count, 1_u64, budget, dynamic_plan)
          end
        end
      when BinaryDataType::TAG_ARRAY, BinaryDataType::TAG_NESTED, BinaryDataType::TAG_MAP
        ensure_path_role_minimum(contexts, path, ".sizes", nil, count, 8_u64, budget, dynamic_plan)
      when BinaryDataType::TAG_VARIANT
        ensure_path_role_minimum(contexts, path, ".discriminators", nil, count, 1_u64, budget, dynamic_plan)
      when BinaryDataType::TAG_DYNAMIC
        if site_binding = dynamic_read_bindings.try(&.site(path))
          ensure_bound_role_minimum(
            site_binding.discriminator_path_work,
            site_binding.discriminator_context,
            count,
            1_u64,
            budget,
            dynamic_plan,
          )
        else
          ensure_path_role_minimum(contexts, path, ".discriminators", nil, count, 1_u64, budget, dynamic_plan)
        end
      when BinaryDataType::TAG_JSON
        # Direct JSON actual values are consumed by the paired Object reader.
        nil
      when BinaryDataType::TAG_LOW_CARDINALITY
        # The LC owner validates every mark and pays its full-state wire cost.
      when BinaryDataType::TAG_NULLABLE
        ensure_path_role_minimum(contexts, path, ".nulls", nil, count, 1_u64, budget, dynamic_plan)
        ensure_minimum_count(type.child_at(0), child_path(path, ".nested", nil, budget, dynamic_plan), count, profile, contexts, budget, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, dynamic_read_bindings)
      when BinaryDataType::TAG_SIMPLE_AGGREGATE
        ensure_minimum_count(type.child_at(0), path, count, profile, contexts, budget, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, dynamic_read_bindings, scalar_read_binding)
      when BinaryDataType::TAG_UNNAMED_TUPLE, BinaryDataType::TAG_NAMED_TUPLE
        if type.child_count == 0
          ensure_path_role_minimum(contexts, path, ".data", nil, count, 1_u64, budget, dynamic_plan)
        else
          type.child_count.times do |index|
            ensure_minimum_count(type.child_at(index), child_path(path, ".field.", index, budget, dynamic_plan), count, profile, contexts, budget, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, dynamic_read_bindings)
          end
        end
      when BinaryDataType::TAG_NOTHING, BinaryDataType::TAG_BOOL
        if binding = scalar_read_binding
          work = binding.data_path_work || corrupt!("Dynamic scalar arm has no bound data work")
          ensure_bound_role_minimum(work, binding.data_context, count, 1_u64, budget, dynamic_plan)
        else
          ensure_path_role_minimum(contexts, path, ".data", nil, count, 1_u64, budget, dynamic_plan)
        end
      else
        width = type.fixed_width || unsupported!("unsupported binary bulk DataType")
        if binding = scalar_read_binding
          work = binding.data_path_work || corrupt!("Dynamic scalar arm has no bound data work")
          ensure_bound_role_minimum(work, binding.data_context, count, width.to_u64, budget, dynamic_plan)
        else
          ensure_path_role_minimum(contexts, path, ".data", nil, count, width.to_u64, budget, dynamic_plan)
        end
      end
      nil
    end

    private def self.ensure_role_minimum(
      contexts : Hash(String, BinaryCodecContext),
      role : String,
      count : UInt64,
      width : UInt64,
    ) : Nil
      return if count == 0_u64 || width == 0_u64
      if count > UInt64::MAX // width
        corrupt!("binary bulk minimum lane size overflows UInt64")
      end
      context = contexts[role]? || corrupt!("binary bulk value addresses an unplanned lane")
      context.ensure_remaining_input_bytes(count * width)
    end

    private def self.ensure_path_role_minimum(
      contexts : Hash(String, BinaryCodecContext),
      path : String,
      suffix : String,
      index : Int32?,
      count : UInt64,
      width : UInt64,
      budget : BinaryCodecBudget,
      dynamic_plan : BinaryDynamicBulkPlan?,
    ) : Nil
      role = child_path(path, suffix, index, budget, dynamic_plan)
      ensure_role_minimum(contexts, role, count, width)
      nil
    end

    private def self.ensure_bound_role_minimum(
      path_work : UInt64,
      direct_context : BinaryCodecContext?,
      count : UInt64,
      width : UInt64,
      budget : BinaryCodecBudget,
      dynamic_plan : BinaryDynamicBulkPlan?,
    ) : Nil
      charge_cached_path_work(path_work, budget) if dynamic_plan
      return if count == 0_u64 || width == 0_u64
      if count > UInt64::MAX // width
        corrupt!("binary bulk minimum lane size overflows UInt64")
      end
      context = direct_context || corrupt!("binary bulk value addresses an unplanned lane")
      context.ensure_remaining_input_bytes(count * width)
      nil
    end

    private def self.decode_value(
      type : BinaryDataType,
      path : String,
      depth : Int,
      contexts : Hash(String, BinaryCodecContext),
      traversal : BinaryCodecContext,
      profile : BinaryBulkProfile,
      low_cardinality_values : Hash(String, Array(BinaryValue)),
      low_cardinality_cursors : Hash(String, Int32),
      dynamic_plan : BinaryDynamicBulkPlan?,
      qbit_roles : Array(String)? = nil,
      qbit_role_offset : Int32 = 0,
      qbit_site_roles : Hash(String, Tuple(QBitType, Array(String)))? = nil,
      json_object_reader : BinaryDynamicBulkJsonObjectReader? = nil,
      json_leaf_key : BinaryDynamicJsonLeafKey? = nil,
      shared_value_depth_origin : Int = 1,
      dynamic_read_bindings : DynamicMarkReadBindings? = nil,
      scalar_read_binding : DynamicArmReadBinding? = nil,
      columnar_bool_values : Tuple(BinaryValue, BinaryValue)? = nil,
    ) : BinaryValue
      if type.tag == BinaryDataType::TAG_LOW_CARDINALITY
        traversal.ensure_depth(depth)
        values = low_cardinality_values[path]? || corrupt!("binary bulk value addresses an unplanned LowCardinality site")
        cursor = low_cardinality_cursors[path]?
        unless cursor
          cursor = 0
        end
        if cursor >= values.size
          corrupt!("binary bulk value exceeds its LowCardinality occurrence schedule")
        end
        low_cardinality_cursors[path] = cursor + 1
        return values[cursor]
      end
      traversal.visit_node(depth)

      case type.tag
      when BinaryDataType::TAG_CUSTOM
        child_type = type.child_at(0)
        traversal.preflight_children(1_u64)
        traversal.ensure_depth(depth + 1)
        ensure_minimum_count(child_type, path, 1_u64, profile, contexts, traversal.budget, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, dynamic_read_bindings, scalar_read_binding)
        body = decode_value(child_type, path, depth + 1, contexts, traversal, profile, low_cardinality_values, low_cardinality_cursors, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, json_object_reader, json_leaf_key.try { |key| key.with_child(0) }, shared_value_depth_origin, dynamic_read_bindings, scalar_read_binding)
        BinaryValue.custom(type, body)
      when BinaryDataType::TAG_QBIT
        qbit_type = type.qbit_type || unsupported!("QBit bulk descriptor is missing its nominal type")
        site_entry = qbit_site_roles.try { |entries| entries[path]? }
        roles = if entry = site_entry
                  unless entry[0] == qbit_type
                    corrupt!("Dynamic QBit site nominal type does not match its actual arm")
                  end
                  entry[1]
                else
                  qbit_roles || corrupt!("QBit bulk plane roles were not planned")
                end
        unless qbit_role_offset >= 0 && qbit_role_offset <= roles.size - qbit_type.plane_count
          corrupt!("QBit bulk plane roles do not match their descriptor")
        end
        value = QBitPlaneCodec.decode_row(qbit_type) do |plane, _byte_index|
          context_for(contexts, roles[qbit_role_offset + plane]).read_byte
        end
        BinaryValue.qbit(value)
      when BinaryDataType::TAG_AGGREGATE_FUNCTION
        context = context_for_path_role(contexts, path, ".data", nil, traversal.budget, dynamic_plan)
        if type.aggregate_count_type
          count = BinaryAggregateCountStateCodec.read(context)
          BinaryValue.aggregate_count_state(type, count)
        else
          BinaryValue.aggregate_function_state_from_context(type, context, depth)
        end
      when BinaryDataType::TAG_VARIANT
        discriminator = context_for_path_role(contexts, path, ".discriminators", nil, traversal.budget, dynamic_plan).read_byte
        if discriminator == 0xff_u8
          BinaryValue.variant_null(type)
        else
          index = discriminator.to_i
          if index >= type.child_count
            corrupt!("Variant bulk discriminator is outside its arm roster")
          end
          child_type = type.child_at(index)
          selected_path = child_path(path, ".arm.", discriminator.to_i, traversal.budget, dynamic_plan)
          preflight_child_type(traversal, child_type, 1_u64)
          traversal.ensure_depth(depth + 1)
          ensure_minimum_count(child_type, selected_path, 1_u64, profile, contexts, traversal.budget, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, dynamic_read_bindings)
          child = decode_value(child_type, selected_path, depth + 1, contexts, traversal, profile, low_cardinality_values, low_cardinality_cursors, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, json_object_reader, json_leaf_key.try { |key| key.with_child(index) }, shared_value_depth_origin, dynamic_read_bindings)
          BinaryValue.variant(type, discriminator.to_i, child)
        end
      when BinaryDataType::TAG_DYNAMIC
        decode_dynamic_value(
          type,
          path,
          depth,
          contexts,
          traversal,
          profile,
          low_cardinality_values,
          low_cardinality_cursors,
          dynamic_plan,
          qbit_roles,
          qbit_role_offset,
          qbit_site_roles,
          json_object_reader,
          shared_value_depth_origin,
          dynamic_read_bindings,
          false,
        ).as(BinaryValue)
      when BinaryDataType::TAG_SIMPLE_AGGREGATE
        child_type = type.child_at(0)
        traversal.preflight_children(1_u64)
        traversal.ensure_depth(depth + 1)
        ensure_minimum_count(child_type, path, 1_u64, profile, contexts, traversal.budget, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, dynamic_read_bindings, scalar_read_binding)
        child = decode_value(child_type, path, depth + 1, contexts, traversal, profile, low_cardinality_values, low_cardinality_cursors, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, json_object_reader, json_leaf_key.try { |key| key.with_child(0) }, shared_value_depth_origin, dynamic_read_bindings, scalar_read_binding)
        BinaryValue.simple_aggregate(type, child)
      when BinaryDataType::TAG_STRING
        raw = read_string_lane_slice(path, contexts, profile, traversal.budget, dynamic_plan, scalar_read_binding)
        BinaryValue.string(type, raw)
      when BinaryDataType::TAG_BOOL
        context = if binding = scalar_read_binding
                    work = binding.data_path_work || corrupt!("Dynamic scalar arm has no bound data work")
                    context_for_bound_role(binding.data_context, work, traversal.budget, dynamic_plan)
                  else
                    context_for_path_role(contexts, path, ".data", nil, traversal.budget, dynamic_plan)
                  end
        bool_value = BoolValueCodec.decode(context.read_byte)
        if values = columnar_bool_values
          bool_value ? values[1] : values[0]
        else
          BinaryValue.bool(type, bool_value)
        end
      when BinaryDataType::TAG_NOTHING
        context = if binding = scalar_read_binding
                    work = binding.data_path_work || corrupt!("Dynamic scalar arm has no bound data work")
                    context_for_bound_role(binding.data_context, work, traversal.budget, dynamic_plan)
                  else
                    context_for_path_role(contexts, path, ".data", nil, traversal.budget, dynamic_plan)
                  end
        byte = context.read_byte
        unless byte == 0x30_u8
          corrupt!("Nothing bulk placeholder is not canonical ASCII zero")
        end
        BinaryValue.null(type)
      when BinaryDataType::TAG_JSON
        reader = json_object_reader || corrupt!("bound Dynamic JSON leaf has no paired Object reader")
        key = json_leaf_key || corrupt!("bound Dynamic JSON leaf has no exact binding key")
        BinaryValue.json(type, reader.next_row(key, depth))
      when BinaryDataType::TAG_ARRAY, BinaryDataType::TAG_NESTED
        sizes = context_for_path_role(contexts, path, ".sizes", nil, traversal.budget, dynamic_plan)
        raw_count = read_u64(sizes)
        count = checked_collection_count(raw_count, "Array element count")
        preflight_child_type(traversal, type.child_at(0), raw_count) unless raw_count == 0_u64
        traversal.ensure_depth(depth + 1) unless raw_count == 0_u64
        elements_path = child_path(path, ".elements", nil, traversal.budget, dynamic_plan)
        ensure_minimum_count(type.child_at(0), elements_path, raw_count, profile, contexts, traversal.budget, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, dynamic_read_bindings)
        child_type = type.child_at(0)
        elements = Array(BinaryValue).new(count) do
          decode_value(child_type, elements_path, depth + 1, contexts, traversal, profile, low_cardinality_values, low_cardinality_cursors, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, json_object_reader, json_leaf_key.try { |key| key.with_child(0) }, shared_value_depth_origin, dynamic_read_bindings)
        end
        if type.tag == BinaryDataType::TAG_NESTED
          BinaryValue.nested(type, elements)
        else
          BinaryValue.array(type, elements)
        end
      when BinaryDataType::TAG_UNNAMED_TUPLE, BinaryDataType::TAG_NAMED_TUPLE
        count = type.child_count
        if count == 0
          byte = context_for_path_role(contexts, path, ".data", nil, traversal.budget, dynamic_plan).read_byte
          unless byte == 0x30_u8
            corrupt!("empty Tuple bulk placeholder is not canonical ASCII zero")
          end
          BinaryValue.tuple(type, [] of BinaryValue)
        else
          traversal.charge_elements(count.to_u64)
          ordinary_nodes = 0_u64
          count.times do |index|
            ordinary_nodes += 1_u64 unless type.child_at(index).tag == BinaryDataType::TAG_LOW_CARDINALITY
          end
          traversal.ensure_future_nodes(ordinary_nodes)
          traversal.ensure_depth(depth + 1)
          count.times do |index|
            child_type = type.child_at(index)
            selected_path = child_path(path, ".field.", index, traversal.budget, dynamic_plan)
            ensure_minimum_count(child_type, selected_path, 1_u64, profile, contexts, traversal.budget, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, dynamic_read_bindings)
          end
          fields = Array(BinaryValue).new(count) do |index|
            child_type = type.child_at(index)
            selected_path = child_path(path, ".field.", index, traversal.budget, dynamic_plan)
            decode_value(child_type, selected_path, depth + 1, contexts, traversal, profile, low_cardinality_values, low_cardinality_cursors, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, json_object_reader, json_leaf_key.try { |key| key.with_child(index) }, shared_value_depth_origin, dynamic_read_bindings)
          end
          BinaryValue.tuple(type, fields)
        end
      when BinaryDataType::TAG_MAP
        raw_pairs = read_u64(context_for_path_role(contexts, path, ".sizes", nil, traversal.budget, dynamic_plan))
        if raw_pairs > UInt64::MAX // 2_u64
          corrupt!("Map pair count overflows its flat element count")
        end
        flat_count = raw_pairs * 2_u64
        count = checked_collection_count(flat_count, "Map value count")
        unless flat_count == 0_u64
          traversal.charge_elements(flat_count)
          ordinary_nodes = 0_u64
          flat_count.times do |index|
            child_type = type.child_at(index.even? ? 0 : 1)
            ordinary_nodes += 1_u64 unless child_type.tag == BinaryDataType::TAG_LOW_CARDINALITY
          end
          traversal.ensure_future_nodes(ordinary_nodes)
        end
        traversal.ensure_depth(depth + 1) unless flat_count == 0_u64
        key_path = child_path(path, ".elements.field.0", nil, traversal.budget, dynamic_plan)
        value_path = child_path(path, ".elements.field.1", nil, traversal.budget, dynamic_plan)
        ensure_minimum_count(type.child_at(0), key_path, raw_pairs, profile, contexts, traversal.budget, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, dynamic_read_bindings)
        ensure_minimum_count(type.child_at(1), value_path, raw_pairs, profile, contexts, traversal.budget, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, dynamic_read_bindings)
        entries = Array(BinaryValue).new(count) do |index|
          child_index = index.even? ? 0 : 1
          selected_path = child_index == 0 ? key_path : value_path
          decode_value(type.child_at(child_index), selected_path, depth + 1, contexts, traversal, profile, low_cardinality_values, low_cardinality_cursors, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, json_object_reader, json_leaf_key.try { |key| key.with_child(child_index) }, shared_value_depth_origin, dynamic_read_bindings)
        end
        BinaryValue.map(type, entries)
      when BinaryDataType::TAG_NULLABLE
        flag = context_for_path_role(contexts, path, ".nulls", nil, traversal.budget, dynamic_plan).read_byte
        unless flag == 0_u8 || flag == 1_u8
          corrupt!("Nullable bulk null-map flag must be zero or one")
        end
        preflight_child_type(traversal, type.child_at(0), 1_u64)
        traversal.ensure_depth(depth + 1)
        child_type = type.child_at(0)
        selected_path = child_path(path, ".nested", nil, traversal.budget, dynamic_plan)
        ensure_minimum_count(child_type, selected_path, 1_u64, profile, contexts, traversal.budget, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, dynamic_read_bindings)
        child = decode_value(child_type, selected_path, depth + 1, contexts, traversal, profile, low_cardinality_values, low_cardinality_cursors, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, json_object_reader, json_leaf_key.try { |key| key.with_child(0) }, shared_value_depth_origin, dynamic_read_bindings)
        if flag == 1_u8
          BinaryValue.null(type)
        elsif child_type.tag == BinaryDataType::TAG_NOTHING
          corrupt!("Nullable(Nothing) cannot contain a non-NULL Nothing value")
        else
          BinaryValue.nullable(type, child)
        end
      else
        width = type.fixed_width || unsupported!("unsupported binary bulk leaf")
        data_context = if binding = scalar_read_binding
                         work = binding.data_path_work || corrupt!("Dynamic scalar arm has no bound data work")
                         context_for_bound_role(binding.data_context, work, traversal.budget, dynamic_plan)
                       else
                         context_for_path_role(contexts, path, ".data", nil, traversal.budget, dynamic_plan)
                       end
        raw = data_context.read_slice(width.to_u64)
        BinaryValue.fixed(type, raw)
      end
    end

    private def self.decode_dynamic_value(
      type : BinaryDataType,
      path : String,
      depth : Int,
      contexts : Hash(String, BinaryCodecContext),
      traversal : BinaryCodecContext,
      profile : BinaryBulkProfile,
      low_cardinality_values : Hash(String, Array(BinaryValue)),
      low_cardinality_cursors : Hash(String, Int32),
      dynamic_plan : BinaryDynamicBulkPlan?,
      qbit_roles : Array(String)?,
      qbit_role_offset : Int32,
      qbit_site_roles : Hash(String, Tuple(QBitType, Array(String)))?,
      json_object_reader : BinaryDynamicBulkJsonObjectReader?,
      shared_value_depth_origin : Int,
      dynamic_read_bindings : DynamicMarkReadBindings?,
      borrow_string_slices : Bool,
    ) : BinaryValue | Bytes
      plan = dynamic_plan || corrupt!("binary Dynamic value has no structure plan")
      site_binding = dynamic_read_bindings.try(&.site(path))
      discriminator_context = if binding = site_binding
                                context_for_bound_role(binding.discriminator_context, binding.discriminator_path_work, traversal.budget, dynamic_plan)
                              else
                                context_for_path_role(contexts, path, ".discriminators", nil, traversal.budget, dynamic_plan)
                              end
      discriminator = discriminator_context.read_byte
      if discriminator == 0xff_u8
        return BinaryValue.dynamic(type)
      end

      index = discriminator.to_i
      arm_count = site_binding.try(&.arm_count) || plan.arm_count(path)
      if index >= arm_count
        corrupt!("Dynamic bulk discriminator is outside its actual arm roster")
      end
      arm_binding = site_binding.try(&.arm(index))
      selected_path = if binding = arm_binding
                        charge_cached_path_work(binding.path_work, traversal.budget) if dynamic_plan
                        binding.path
                      else
                        child_path(path, ".arm.", index, traversal.budget, dynamic_plan)
                      end
      shared_index = site_binding.try(&.shared_index) || plan.shared_index(path)
      if index == shared_index
        # Preflight Dynamic-to-descriptor before the shared scalar helper
        # visits the descriptor. It then owns descriptor-to-value accounting.
        traversal.preflight_children(1_u64)
        data_context = if binding = arm_binding
                         work = binding.data_path_work || corrupt!("Dynamic shared String arm has no bound data work")
                         context_for_bound_role(binding.data_context, work, traversal.budget, dynamic_plan)
                       else
                         context_for_path_role(contexts, selected_path, ".data", nil, traversal.budget, dynamic_plan)
                       end
        envelope_size = if profile.with_size_stream?
                          size_context = if binding = arm_binding
                                           work = binding.string_sizes_path_work || corrupt!("Dynamic shared String arm has no bound size work")
                                           context_for_bound_role(binding.string_sizes_context, work, traversal.budget, dynamic_plan)
                                         else
                                           context_for_path_role(contexts, selected_path, ".string_sizes", nil, traversal.budget, dynamic_plan)
                                         end
                          read_u64(size_context)
                        else
                          data_context.read_var_uint
                        end
        envelope = data_context.read_slice(envelope_size)
        shared_scalar_depth = depth.to_i64 + shared_value_depth_origin.to_i64
        traversal.ensure_depth(shared_scalar_depth)
        if borrow_string_slices
          _child_type, child_value, string_slice = BinaryValueCodec.decode_dynamic_bulk_child_with_string_slice(
            envelope,
            traversal.budget,
            shared_scalar_depth.to_i32,
            true,
            allow_json: true,
            allow_aggregate_function: true,
            allow_recursive_qbit: true,
          )
          return string_slice if string_slice
          BinaryValue.dynamic(type, child_value)
        else
          _child_type, child_value = BinaryValueCodec.decode_dynamic_bulk_child(
            envelope,
            traversal.budget,
            shared_scalar_depth.to_i32,
            true,
            allow_json: true,
            allow_aggregate_function: true,
            allow_recursive_qbit: true,
          )
          BinaryValue.dynamic(type, child_value)
        end
      else
        child_type = arm_binding.try(&.type) || plan.arm_type(path, index)
        leaf_key = if arm_binding
                     arm_binding.json_leaf_key
                   elsif child_type.contains_json?
                     BinaryDynamicJsonLeafKey.new(path, index, [] of Int32)
                   else
                     nil
                   end
        traversal.preflight_children(1_u64)
        traversal.ensure_depth(depth + 1)
        ensure_minimum_count(child_type, selected_path, 1_u64, profile, contexts, traversal.budget, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, dynamic_read_bindings, arm_binding)
        if borrow_string_slices && child_type.tag == BinaryDataType::TAG_STRING
          traversal.visit_node(depth + 1)
          read_string_lane_slice(selected_path, contexts, profile, traversal.budget, dynamic_plan, arm_binding)
        else
          child = decode_value(child_type, selected_path, depth + 1, contexts, traversal, profile, low_cardinality_values, low_cardinality_cursors, dynamic_plan, qbit_roles, qbit_role_offset, qbit_site_roles, json_object_reader, leaf_key, shared_value_depth_origin, dynamic_read_bindings, arm_binding)
          BinaryValue.dynamic(type, child)
        end
      end
    end

    # Read exactly one String occurrence through the common sized or inline
    # lane cursor. The caller owns its node visit so normal recursive decoding
    # and the borrowed Dynamic root have identical receipts.
    private def self.read_string_lane_slice(
      path : String,
      contexts : Hash(String, BinaryCodecContext),
      profile : BinaryBulkProfile,
      budget : BinaryCodecBudget,
      dynamic_plan : BinaryDynamicBulkPlan?,
      scalar_read_binding : DynamicArmReadBinding?,
    ) : Bytes
      if profile.with_size_stream?
        size_context = if binding = scalar_read_binding
                         work = binding.string_sizes_path_work || corrupt!("Dynamic String arm has no bound size work")
                         context_for_bound_role(binding.string_sizes_context, work, budget, dynamic_plan)
                       else
                         context_for_path_role(contexts, path, ".string_sizes", nil, budget, dynamic_plan)
                       end
        size = read_u64(size_context)
        data_context = if binding = scalar_read_binding
                         work = binding.data_path_work || corrupt!("Dynamic String arm has no bound data work")
                         context_for_bound_role(binding.data_context, work, budget, dynamic_plan)
                       else
                         context_for_path_role(contexts, path, ".data", nil, budget, dynamic_plan)
                       end
        raw = data_context.read_slice(size)
      else
        data_context = if binding = scalar_read_binding
                         work = binding.data_path_work || corrupt!("Dynamic String arm has no bound data work")
                         context_for_bound_role(binding.data_context, work, budget, dynamic_plan)
                       else
                         context_for_path_role(contexts, path, ".data", nil, budget, dynamic_plan)
                       end
        size = data_context.read_var_uint
        raw = data_context.read_slice(size)
      end
      Bytes.new(raw.to_unsafe, raw.size, read_only: true)
    end

    private def self.child_path(
      path : String,
      suffix : String,
      index : Int32?,
      budget : BinaryCodecBudget,
      dynamic_plan : BinaryDynamicBulkPlan?,
    ) : String
      unless dynamic_plan
        return index ? "#{path}#{suffix}#{index}" : "#{path}#{suffix}"
      end

      size = path.bytesize.to_u64
      suffix_size = suffix.bytesize.to_u64
      if suffix_size > UInt64::MAX - size
        corrupt!("binary Dynamic value path size overflows UInt64")
      end
      size += suffix_size
      if value = index
        if value < 0
          corrupt!("binary Dynamic value path index is negative")
        end
        digits = 1_u64
        remaining = value
        while remaining >= 10
          remaining //= 10
          digits += 1_u64
        end
        if digits > UInt64::MAX - size
          corrupt!("binary Dynamic value path size overflows UInt64")
        end
        size += digits
      end
      if size > UInt64::MAX // 2_u64
        corrupt!("binary Dynamic value path work size overflows UInt64")
      end
      work = size * 2_u64
      budget.ensure_wire_bytes(work)
      value = String.build do |builder|
        builder << path << suffix
        builder << index.to_s if index
      end
      budget.charge_wire_bytes(work)
      value
    end

    private def self.preflight_child_type(
      traversal : BinaryCodecContext,
      child_type : BinaryDataType,
      count : UInt64,
    ) : Nil
      traversal.charge_elements(count)
      ordinary_nodes = child_type.tag == BinaryDataType::TAG_LOW_CARDINALITY ? 0_u64 : count
      traversal.ensure_future_nodes(ordinary_nodes)
      nil
    end

    private def self.context_for(contexts : Hash(String, BinaryCodecContext), role : String) : BinaryCodecContext
      contexts[role]? || corrupt!("binary bulk value addresses an unplanned lane")
    end

    private def self.context_for_path_role(
      contexts : Hash(String, BinaryCodecContext),
      path : String,
      suffix : String,
      index : Int32?,
      budget : BinaryCodecBudget,
      dynamic_plan : BinaryDynamicBulkPlan?,
    ) : BinaryCodecContext
      context_for(contexts, child_path(path, suffix, index, budget, dynamic_plan))
    end

    private def self.context_for_bound_role(
      context : BinaryCodecContext?,
      path_work : UInt64,
      budget : BinaryCodecBudget,
      dynamic_plan : BinaryDynamicBulkPlan?,
    ) : BinaryCodecContext
      charge_cached_path_work(path_work, budget) if dynamic_plan
      context || corrupt!("binary bulk value addresses an unplanned lane")
    end

    private def self.charge_cached_path_work(path_work : UInt64, budget : BinaryCodecBudget) : Nil
      budget.ensure_wire_bytes(path_work)
      budget.charge_wire_bytes(path_work)
    end

    private def self.read_u64(context : BinaryCodecContext) : UInt64
      raw = context.read_slice(8_u64)
      value = 0_u64
      8.times do |index|
        value |= raw[index].to_u64 << (index * 8)
      end
      value
    end

    private def self.checked_collection_count(count : UInt64, label : String) : Int32
      if count > Int32::MAX.to_u64
        corrupt!("#{label} exceeds its supported in-memory domain")
      end
      count.to_i32
    end

    private def self.checked_add(left : UInt64, right : UInt64) : UInt64
      if left > UInt64::MAX - right
        corrupt!("binary bulk read size overflows UInt64")
      end
      left + right
    end

    private def self.checked_multiply(left : UInt64, right : UInt64) : UInt64
      if right != 0_u64 && left > UInt64::MAX // right
        corrupt!("binary bulk read size overflows UInt64")
      end
      left * right
    end

    private def self.corrupt!(message : String) : NoReturn
      raise CorruptPartError.new(message)
    end

    private def self.unsupported!(message : String) : NoReturn
      raise UnsupportedFormatError.new(message)
    end
  end
end
