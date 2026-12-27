require "./compact_bound_row_scalar"
require "./compact_columnar_scan_workspace"

module CrystalClick
  # An owned mark retains its physical window or normalized streams. Scoped
  # marks retain a lane roster whose payload lives until the scan ends.
  class CompactColumnarMark
    getter row_count : Int32

    @plan : CompactColumnarPlan
    @owner : BinaryBulkStreams | CompactPartPhysicalWindow | CompactColumnarLaneRoster
    @lanes : Array(Bytes)
    @node_counts : CompactColumnarIntSpan
    @array_offset_starts : CompactColumnarIntSpan
    @array_offsets : CompactColumnarIntSpan
    @string_offset_starts : CompactColumnarIntSpan
    @string_offsets : CompactColumnarIntSpan

    private EMPTY_LANES = [] of Bytes

    protected def initialize(
      @plan : CompactColumnarPlan,
      source : BinaryBulkStreams | Array(Bytes),
      row_count : UInt64,
      budget : BinaryCodecBudget,
      owner : CompactPartPhysicalWindow | CompactColumnarLaneRoster | Nil = nil,
      workspace : CompactColumnarScanWorkspace? = nil,
    )
      @owner = source.is_a?(BinaryBulkStreams) ? source : (owner || raise ArgumentError.new("authenticated columnar lanes require their window owner"))
      @lanes = source.is_a?(Array(Bytes)) ? source : EMPTY_LANES
      @row_count = 0_i32
      @node_counts = CompactColumnarIntSpan.empty
      @array_offset_starts = CompactColumnarIntSpan.empty
      @array_offsets = CompactColumnarIntSpan.empty
      @string_offset_starts = CompactColumnarIntSpan.empty
      @string_offsets = CompactColumnarIntSpan.empty
      @logical_value_nodes = 0_u64
      @logical_child_edges = 0_u64
      @array_offset_entry_count = 0_u64
      @string_offset_entry_count = 0_u64
      decode!(source, row_count, budget, workspace)
    end

    # Only a scoped roster may reuse its own mark. Every invocation repeats
    # the same validation and charges as construction.
    protected def decode_scoped!(roster : CompactColumnarLaneRoster, rows : UInt64, budget : BinaryCodecBudget, workspace : CompactColumnarScanWorkspace) : Nil
      unless @owner.same?(roster) && @lanes.same?(roster.lanes)
        raise ArgumentError.new("Compact scoped mark does not match its roster")
      end
      decode!(roster.lanes, rows, budget, workspace)
    end

    protected def release_scoped!(roster : CompactColumnarLaneRoster) : Nil
      raise ArgumentError.new("Compact scoped mark does not match its roster") unless @owner.same?(roster)
      @node_counts = CompactColumnarIntSpan.empty
      @array_offset_starts = CompactColumnarIntSpan.empty
      @array_offsets = CompactColumnarIntSpan.empty
      @string_offset_starts = CompactColumnarIntSpan.empty
      @string_offsets = CompactColumnarIntSpan.empty
      @row_count = 0_i32
    end

    protected def matches_plan?(plan : CompactColumnarPlan) : Bool
      @plan.same?(plan)
    end

    private def decode!(
      source : BinaryBulkStreams | Array(Bytes),
      row_count : UInt64,
      budget : BinaryCodecBudget,
      workspace : CompactColumnarScanWorkspace?,
    ) : Nil
      if budget.writing?
        raise ArgumentError.new("Compact columnar decode requires a read-direction budget")
      end
      unless limits_match?(budget.limits, @plan.limits)
        raise ArgumentError.new("Compact columnar plan and budget limits differ")
      end
      if row_count > Int32::MAX.to_u64
        raise CorruptPartError.new("Compact columnar parent row count exceeds its supported domain")
      end
      @row_count = row_count.to_i32

      # Preserve the generic decoder's descriptor-node and descriptor-edge
      # accounting, including named Tuple field-name metadata. Its recursive
      # walk also validates every possible value depth; the admitted type is
      # immutable, so a stored per-occurrence depth is redundant.
      traversal = BinaryCodecContext.new(@plan.limits, nil, false, budget, false, false)
      traversal.validate_type_tree(@plan.type)

      # One mark has two coordinate records per ordinary role plus the root
      # mark-row record. All admitted roles are ordinary (there are no
      # LowCardinality side lanes in this plan).
      role_records = checked_multiply(@plan.role_count.to_u64, 2_u64)
      metadata_records = checked_add(role_records, 1_u64)
      traversal.preflight_children(metadata_records)
      metadata_records.times { budget.charge_node }

      total_wire_bytes = 0_u64
      if source.is_a?(BinaryBulkStreams)
        unless source.mark_count == 1 && source.role_count == @plan.role_count
          raise CorruptPartError.new("Compact columnar normalized role grid is not one complete mark")
        end
        @lanes = Array(Bytes).new(@plan.role_count)
        @plan.role_count.times do |slot|
          role = @plan.role_at(slot)
          unless source.has_role?(role)
            raise CorruptPartError.new("Compact columnar normalized role set is incomplete")
          end
          stream = source.stream(role)
          unless stream.mark_count == 1 && stream.offset_count == 2 &&
                 stream.offset_at(0) == 0_u64 && stream.offset_at(1) == stream.byte_size.to_u64
            raise CorruptPartError.new("Compact columnar normalized lane does not have the exact [0,size] grid")
          end
          raw = stream.borrowed_slice(0_u64, stream.byte_size.to_u64)
          lane = raw.empty? ? Bytes.new(0, read_only: true) : Bytes.new(raw.to_unsafe, raw.size, read_only: true)
          @lanes << lane
          total_wire_bytes = checked_add(total_wire_bytes, lane.size.to_u64)
        end
      else
        unless source.size == @plan.role_count
          raise CorruptPartError.new("Compact columnar authenticated role grid is incomplete")
        end
        @lanes.each do |lane|
          total_wire_bytes = checked_add(total_wire_bytes, lane.size.to_u64)
        end
      end

      budget.ensure_wire_bytes(total_wire_bytes)
      budget.charge_wire_bytes(total_wire_bytes)

      # Match the generic decoder's per-root lower-bound preflight before
      # scanning variable Array/String size lanes. Arrays contribute only
      # their own row nodes here because their child count may be zero.
      minimum_nodes = checked_multiply(row_count, @plan.minimum_nodes_per_row)
      minimum_edges = checked_multiply(row_count, @plan.minimum_edges_per_row)
      budget.ensure_future_nodes(minimum_nodes)
      budget.ensure_future_elements(minimum_edges)

      workspace ||= CompactColumnarScanWorkspace.new(false)
      node_count = @plan.node_count
      if node_count > Int32::MAX // 3
        raise CorruptPartError.new("Compact columnar metadata exceeds Int32")
      end
      metadata = workspace.reserve(node_count * 3)
      @node_counts = metadata.subspan(0_i32, node_count)
      @array_offset_starts = metadata.subspan(node_count, node_count)
      @string_offset_starts = metadata.subspan(node_count * 2, node_count)
      node_count.times do |index|
        @node_counts[index] = 0_i32
        @array_offset_starts[index] = -1_i32
        @string_offset_starts[index] = -1_i32
      end
      @array_offsets = workspace.reserve_offsets(0_i32)
      @string_offsets = workspace.reserve_offsets(0_i32)
      @logical_value_nodes = 0_u64
      @logical_child_edges = 0_u64
      @array_offset_entry_count = 0_u64
      @string_offset_entry_count = 0_u64

      # First walk validates every lane extent and counts the exact generic
      # value nodes/child edges. It allocates no row or element objects.
      measure_node(0_i32, row_count)
      unless budget.try_charge_traversal(@logical_value_nodes, @logical_child_edges)
        # Preserve the established node-before-element guard messages when a
        # bulk reservation cannot fit. A successful reservation is atomic.
        budget.ensure_future_nodes(@logical_value_nodes)
        budget.ensure_future_elements(@logical_child_edges)
        raise CorruptPartError.new("binary codec traversal limit exceeded")
      end

      # Prefix offsets are bounded by the validated per-mark logical counts
      # and are the only per-element metadata retained by this borrowed view.
      offset_count = checked_add(@array_offset_entry_count, @string_offset_entry_count)
      if offset_count <= Int32::MAX.to_u64
        offsets = workspace.reserve_offsets(offset_count.to_i32)
        @array_offsets = offsets.subspan(0_i32, @array_offset_entry_count.to_i32)
        @string_offsets = offsets.subspan(@array_offset_entry_count.to_i32, @string_offset_entry_count.to_i32)
      else
        # Each table independently supports the full Int32 domain.
        @array_offsets = workspace.reserve_offsets(@array_offset_entry_count.to_i32)
        @string_offsets = workspace.reserve_offsets(@string_offset_entry_count.to_i32)
      end
      build_offsets!
    end

    # The root is a small value view. It holds this mark as owner, not copied
    # row values or String objects.
    def root : CompactColumnarView
      CompactColumnarView.new(self, 0_i32, 0_i32, @row_count)
    end

    # :nodoc:
    protected def view_validate_span!(node_index : Int32, first_occurrence : Int32, count : Int32) : Nil
      unless node_index >= 0 && node_index < @node_counts.size
        raise IndexError.new("Compact columnar view node is outside its schema")
      end
      total = @node_counts[node_index]
      if first_occurrence < 0 || count < 0 || first_occurrence > total || count > total - first_occurrence
        raise IndexError.new("Compact columnar view occurrence span is outside its lane")
      end
      nil
    end

    # :nodoc:
    protected def view_kind(node_index : Int32) : CompactColumnarNodeKind
      @plan.node_at(node_index).kind
    end

    # :nodoc:
    protected def view_child_node(node_index : Int32, child_index : Int) : Int32
      node = @plan.node_at(node_index)
      unless node.kind.tuple?
        raise ArgumentError.new("tuple_child requires a Tuple columnar view")
      end
      unless child_index >= 0 && child_index < node.child_count
        raise IndexError.new("Compact columnar Tuple child is outside its schema")
      end
      @plan.child_at(node_index, child_index)
    end

    # :nodoc:
    protected def view_array_range(node_index : Int32, occurrence_index : Int32) : Range(Int32, Int32)
      node = @plan.node_at(node_index)
      unless node.kind.array?
        raise ArgumentError.new("array_range requires an Array columnar view")
      end
      check_occurrence!(node_index, occurrence_index)
      start_index = @array_offset_starts[node_index]
      if start_index < 0
        raise CorruptPartError.new("Compact columnar Array view lost its offsets")
      end
      first = @array_offsets[start_index + occurrence_index]
      finish = @array_offsets[start_index + occurrence_index + 1]
      Range.new(first, finish, true)
    end

    # :nodoc:
    protected def view_nullable_null?(node_index : Int32, occurrence_index : Int32) : Bool
      node = @plan.node_at(node_index)
      unless node.kind.nullable?
        raise ArgumentError.new("nullable_null? requires a Nullable columnar view")
      end
      check_occurrence!(node_index, occurrence_index)
      @lanes[node.nulls_slot][occurrence_index] == 1_u8
    end

    # :nodoc:
    protected def view_leaf_bytes(node_index : Int32, occurrence_index : Int32) : Bytes
      node = @plan.node_at(node_index)
      unless node.kind.numeric? || node.kind.string?
        raise ArgumentError.new("leaf_bytes requires a primitive columnar view")
      end
      check_occurrence!(node_index, occurrence_index)

      if node.kind.string?
        start_index = @string_offset_starts[node_index]
        if start_index < 0
          raise CorruptPartError.new("Compact columnar String view lost its offsets")
        end
        start = @string_offsets[start_index + occurrence_index]
        finish = @string_offsets[start_index + occurrence_index + 1]
        return readonly_slice(@lanes[node.data_slot], start, finish - start)
      end

      offset = occurrence_index.to_i64 * node.width
      readonly_slice(@lanes[node.data_slot], offset.to_i32, node.width)
    end

    # :nodoc:
    protected def view_array_child(node_index : Int32) : Int32
      node = @plan.node_at(node_index)
      unless node.kind.array?
        raise ArgumentError.new("array_values requires an Array columnar view")
      end
      @plan.child_at(node_index, 0)
    end

    # :nodoc:
    protected def view_nullable_child(node_index : Int32) : Int32
      node = @plan.node_at(node_index)
      unless node.kind.nullable?
        raise ArgumentError.new("nullable_child requires a Nullable columnar view")
      end
      @plan.child_at(node_index, 0)
    end

    # Stream RowBinary rows directly from the borrowed normalized lanes. The
    # recursive emitter writes array/String lengths and omits the wrapped
    # child of a NULL Nullable while validation above has still consumed and
    # checked every corresponding physical child lane.
    def write_row_binary(io : IO) : Nil
      write_row_binary_internal(io, false)
    end

    # Scoped readers must not pass reusable lane storage to external IO.
    protected def write_row_binary_isolated(io : IO) : Nil
      write_row_binary_internal(io, true)
    end

    # The reusable scan owns the lanes throughout this synchronous write.
    protected def write_row_binary_into(destination : Bytes) : Int32
      raise ArgumentError.new("Compact destination is read only") if destination.read_only?
      return 0_i32 if @row_count == 0
      root = @plan.node_at(0_i32)
      if root.kind.numeric?
        lane = @lanes[root.data_slot]
        raise ArgumentError.new("Compact destination is too short") if lane.size > destination.size
        destination.to_unsafe.copy_from(lane.to_unsafe, lane.size)
        return lane.size
      end
      size = 0_i32
      output = CompactColumnarRowBuffer.new(destination.to_unsafe, pointerof(size), destination.size)
      write_row_program(pointerof(output))
      size
    end

    private def write_row_binary_internal(io : IO, isolate_lanes : Bool) : Nil
      return if @row_count == 0
      root = @plan.node_at(0_i32)
      if root.kind.numeric?
        lane = @lanes[root.data_slot]
        io.write(isolate_lanes ? lane.dup : lane)
        return
      end
      storage = uninitialized StaticArray(UInt8, CompactColumnarRowBuffer::CAPACITY)
      size = 0_i32
      output = CompactColumnarRowBuffer.new(io, storage.to_unsafe, pointerof(size), isolate_lanes)
      write_row_program(pointerof(output))
      output.flush
    end

    private def write_row_program(output : Pointer(CompactColumnarRowBuffer)) : Nil
      # Registers belong to this invocation, including when an IO callback
      # recursively writes this same mark. Large custom depth limits retain
      # their full supported domain through the heap-backed slow path.
      if @plan.row_register_count <= 64
        registers = uninitialized StaticArray(Int32, 64)
        ends = uninitialized StaticArray(Int32, 64)
        execute_row_program(output, registers.to_unsafe, ends.to_unsafe)
      else
        heap_registers = Array(Int32).new(@plan.row_register_count, 0_i32)
        heap_ends = Array(Int32).new(@plan.row_register_count, 0_i32)
        execute_row_program(output, heap_registers.to_unsafe, heap_ends.to_unsafe)
      end
    end

    private def measure_node(node_index : Int32, occurrences : UInt64) : Nil
      if occurrences > Int32::MAX.to_u64 || occurrences > @plan.limits.max_elements.to_u64
        raise CorruptPartError.new("Compact recursive occurrence count exceeds its bounded domain")
      end
      @node_counts[node_index] = occurrences.to_i32
      @logical_value_nodes = checked_add(@logical_value_nodes, occurrences)

      node = @plan.node_at(node_index)

      case node.kind
      when .array?
        size_bytes = checked_multiply(occurrences, sizeof(UInt64).to_u64)
        lane = @lanes[node.sizes_slot]
        unless lane.size.to_u64 == size_bytes
          raise CorruptPartError.new("Compact columnar Array size lane extent differs from its occurrence grid")
        end
        child_occurrences = 0_u64
        {% if flag?(:nested_columnar_profile) %}
          prof_started = Time.instant
        {% end %}
        occurrences.to_i.times do |index|
          count = read_u64_le(lane, index * sizeof(UInt64))
          if count > Int32::MAX.to_u64
            raise CorruptPartError.new("Array element count exceeds its supported in-memory domain")
          end
          child_occurrences = checked_add(child_occurrences, count)
          if child_occurrences > Int32::MAX.to_u64
            raise CorruptPartError.new("Compact columnar flattened Array count exceeds Int32")
          end
        end
        {% if flag?(:nested_columnar_profile) %}
          if prof = NestedColumnarProfile.current?
            prof.offset_ns += NestedColumnarProfile.elapsed(prof_started)
            prof.offset_calls += 1
            prof.offset_bytes += size_bytes.to_i64
          end
        {% end %}
        @logical_child_edges = checked_add(@logical_child_edges, child_occurrences)
        @array_offset_entry_count = checked_offset_entry_count(@array_offset_entry_count, occurrences)
        measure_node(@plan.child_at(node_index, 0), child_occurrences)
      when .tuple?
        edge_count = checked_multiply(occurrences, node.child_count.to_u64)
        @logical_child_edges = checked_add(@logical_child_edges, edge_count)
        node.child_count.times do |index|
          measure_node(@plan.child_at(node_index, index), occurrences)
        end
      when .nullable?
        lane = @lanes[node.nulls_slot]
        unless lane.size.to_u64 == occurrences
          raise CorruptPartError.new("Compact columnar Nullable lane extent differs from its occurrence grid")
        end
        {% if flag?(:nested_columnar_profile) %}
          prof_started = Time.instant
        {% end %}
        unless valid_null_map?(lane)
          raise CorruptPartError.new("Nullable bulk null-map flag must be zero or one")
        end
        {% if flag?(:nested_columnar_profile) %}
          if prof = NestedColumnarProfile.current?
            prof.null_ns += NestedColumnarProfile.elapsed(prof_started)
            prof.null_calls += 1
            prof.null_bytes += occurrences.to_i64
          end
        {% end %}
        @logical_child_edges = checked_add(@logical_child_edges, occurrences)
        measure_node(@plan.child_at(node_index, 0), occurrences)
      when .numeric?
        expected = checked_multiply(occurrences, node.width.to_u64)
        unless @lanes[node.data_slot].size.to_u64 == expected
          raise CorruptPartError.new("Compact columnar numeric lane extent differs from its occurrence grid")
        end
      when .string?
        size_bytes = checked_multiply(occurrences, sizeof(UInt64).to_u64)
        size_lane = @lanes[node.string_sizes_slot]
        unless size_lane.size.to_u64 == size_bytes
          raise CorruptPartError.new("Compact columnar String size lane extent differs from its occurrence grid")
        end
        byte_count = 0_u64
        {% if flag?(:nested_columnar_profile) %}
          prof_started = Time.instant
        {% end %}
        occurrences.to_i.times do |index|
          byte_count = checked_add(byte_count, read_u64_le(size_lane, index * sizeof(UInt64)))
          if byte_count > Int32::MAX.to_u64
            raise CorruptPartError.new("Compact columnar String payload exceeds its supported in-memory domain")
          end
        end
        {% if flag?(:nested_columnar_profile) %}
          if prof = NestedColumnarProfile.current?
            prof.offset_ns += NestedColumnarProfile.elapsed(prof_started)
            prof.offset_calls += 1
            prof.offset_bytes += size_bytes.to_i64
          end
        {% end %}
        actual_bytes = @lanes[node.data_slot].size.to_u64
        if actual_bytes < byte_count
          raise CorruptPartError.new("Compact callback tape is truncated")
        elsif actual_bytes > byte_count
          raise CorruptPartError.new("Compact mrk4 callback contains trailing bytes")
        end
        @string_offset_entry_count = checked_offset_entry_count(@string_offset_entry_count, occurrences)
      end
      nil
    end

    # OR preserves every set bit. A valid map can only set bit zero.
    private def valid_null_map?(lane : Bytes) : Bool
      bits = 0_u8
      lane.each { |byte| bits |= byte }
      bits <= 1_u8
    end

    private def build_offsets! : Nil
      {% if flag?(:nested_columnar_profile) %}
        prof_started = Time.instant
      {% end %}
      offset_read_bytes = 0_i64
      array_position = 0_i32
      string_position = 0_i32
      @plan.node_count.times do |node_index|
        node = @plan.node_at(node_index)
        case node.kind
        when .array?
          @array_offset_starts[node_index] = array_position
          @array_offsets[array_position] = 0_i32
          array_position += 1
          lane = @lanes[node.sizes_slot]
          {% if flag?(:nested_columnar_profile) %}
            offset_read_bytes += lane.size
          {% end %}
          cumulative = 0_u64
          @node_counts[node_index].times do |index|
            cumulative = checked_add(cumulative, read_u64_le(lane, index * sizeof(UInt64)))
            if cumulative > Int32::MAX.to_u64
              raise CorruptPartError.new("Compact columnar Array offset exceeds Int32")
            end
            @array_offsets[array_position] = cumulative.to_i32
            array_position += 1
          end
        when .string?
          @string_offset_starts[node_index] = string_position
          @string_offsets[string_position] = 0_i32
          string_position += 1
          lane = @lanes[node.string_sizes_slot]
          {% if flag?(:nested_columnar_profile) %}
            offset_read_bytes += lane.size
          {% end %}
          cumulative = 0_u64
          @node_counts[node_index].times do |index|
            cumulative = checked_add(cumulative, read_u64_le(lane, index * sizeof(UInt64)))
            if cumulative > Int32::MAX.to_u64
              raise CorruptPartError.new("Compact columnar String offset exceeds Int32")
            end
            @string_offsets[string_position] = cumulative.to_i32
            string_position += 1
          end
        else
          nil
        end
      end
      {% if flag?(:nested_columnar_profile) %}
        if prof = NestedColumnarProfile.current?
          prof.offset_ns += NestedColumnarProfile.elapsed(prof_started)
          prof.offset_calls += 1
          prof.offset_bytes += offset_read_bytes
        end
      {% end %}
      unless array_position.to_u64 == @array_offset_entry_count &&
             string_position.to_u64 == @string_offset_entry_count
        raise CorruptPartError.new("Compact columnar offset owner differs from its validated extent")
      end
      nil
    end

    private def bind_row_scalars(program : Slice(CompactRowInstruction), bound : Pointer(CompactBoundRowScalar)) : Nil
      program.each_with_index do |op, index|
        if op.op.numeric?
          (bound + index).value = CompactBoundRowScalar.new(@lanes[op.slot].to_unsafe, op.aux)
        elsif op.op.nullable_numeric?
          (bound + index).value = CompactBoundRowScalar.new(@lanes[op.aux].to_unsafe, op.jump, @lanes[op.slot].to_unsafe)
        end
      end
      nil
    end

    private def execute_row_program(
      output : Pointer(CompactColumnarRowBuffer),
      registers : Pointer(Int32),
      ends : Pointer(Int32),
    ) : Nil
      program = @plan.row_program
      instructions = program.to_unsafe
      length = program.size
      # The binding index is the instruction position. Only numeric leaves of
      # a proven run are read. Longer programs execute the original loop body.
      bindings = uninitialized StaticArray(CompactBoundRowScalar, 64)
      bound = Pointer(CompactBoundRowScalar).null
      if @plan.has_scalar_runs? && length <= bindings.size
        bound = bindings.to_unsafe
        bind_row_scalars(program, bound)
      end
      @row_count.times do |row|
        registers.value = row
        pc = 0_i32
        while pc < length
          op = (instructions + pc).value
          occurrence = (registers + op.register).value
          case op.op
          when .numeric?
            offset = occurrence.to_i64 * op.aux
            output.value.scalar(@lanes[op.slot].to_unsafe + offset, op.aux)
          when .string?
            base = @string_offset_starts[op.slot] + occurrence
            start = @string_offsets[base]
            finish = @string_offsets[base + 1]
            output.value.var_uint((finish - start).to_u64)
            output.value.copy(@lanes[op.aux].to_unsafe + start, finish - start)
          when .nullable_numeric?
            flag = @lanes[op.slot][occurrence]
            output.value.byte(flag)
            if flag == 0_u8
              output.value.scalar(@lanes[op.aux].to_unsafe + occurrence.to_i64 * op.jump, op.jump)
            end
          when .nullable?
            flag = @lanes[op.slot][occurrence]
            output.value.byte(flag)
            if flag == 1_u8
              pc = op.jump
              next
            end
          when .array_start?, .scalar_run_array?
            base = @array_offset_starts[op.slot] + occurrence
            first = @array_offsets[base]
            finish = @array_offsets[base + 1]
            output.value.var_uint((finish - first).to_u64)
            if op.op.scalar_run_array? && !bound.null?
              CompactBoundRowScalar.write_run(output, bound + pc + 1, op.aux, first, finish)
              pc = op.jump
              next
            end
            if first == finish
              pc = op.jump
              next
            end
            (registers + op.register + 1).value = first
            (ends + op.register + 1).value = finish
          when .array_next?
            cursor = registers + op.register + 1
            cursor.value += 1
            if cursor.value < (ends + op.register + 1).value
              pc = op.jump
              next
            end
          when .numeric_array?
            base = @array_offset_starts[op.slot] + occurrence
            first = @array_offsets[base]
            count = @array_offsets[base + 1] - first
            child = @plan.node_at(op.aux)
            output.value.var_uint(count.to_u64)
            output.value.copy(@lanes[child.data_slot].to_unsafe + first.to_i64 * child.width, count * child.width)
          end
          pc += 1
        end
      end
      nil
    end

    private def check_occurrence!(node_index : Int32, occurrence_index : Int32) : Nil
      if occurrence_index < 0 || occurrence_index >= @node_counts[node_index]
        raise IndexError.new("Compact columnar occurrence is outside its view")
      end
      nil
    end

    private def readonly_slice(bytes : Bytes, start : Int32, size : Int32) : Bytes
      if start < 0 || size < 0 || start > bytes.size || size > bytes.size - start
        raise CorruptPartError.new("Compact columnar borrowed leaf is outside its normalized lane")
      end
      prevalidated_lane_slice(bytes, start, size)
    end

    private def prevalidated_lane_slice(bytes : Bytes, start : Int32, size : Int32) : Bytes
      # The constructor checks exact numeric lane extents and bounds String
      # offsets by their lane size. The writer visits only complete logical
      # occurrences reached through these validated row and child grids.
      if size == 0
        Bytes.new(0, read_only: true)
      else
        Bytes.new(bytes.to_unsafe + start, size, read_only: true)
      end
    end

    private def checked_offset_entry_count(current : UInt64, occurrences : UInt64) : UInt64
      entries = checked_add(occurrences, 1_u64)
      total = checked_add(current, entries)
      if total > Int32::MAX.to_u64
        raise CorruptPartError.new("Compact columnar offset owner exceeds Int32")
      end
      total
    end

    private def read_u64_le(bytes : Bytes, offset : Int32) : UInt64
      if offset < 0 || offset > bytes.size || sizeof(UInt64) > bytes.size - offset
        raise CorruptPartError.new("Compact columnar size lane is truncated")
      end
      IO::ByteFormat::LittleEndian.decode(UInt64, bytes[offset, sizeof(UInt64)])
    end

    private def checked_add(left : UInt64, right : UInt64) : UInt64
      if left > UInt64::MAX - right
        raise CorruptPartError.new("Compact columnar size arithmetic overflows UInt64")
      end
      left + right
    end

    private def checked_multiply(left : UInt64, right : UInt64) : UInt64
      if right != 0_u64 && left > UInt64::MAX // right
        raise CorruptPartError.new("Compact columnar size arithmetic overflows UInt64")
      end
      left * right
    end

    private def limits_match?(left : BinaryCodecLimits, right : BinaryCodecLimits) : Bool
      left.max_depth == right.max_depth && left.max_nodes == right.max_nodes &&
        left.max_elements == right.max_elements && left.max_bytes == right.max_bytes
    end
  end
end
