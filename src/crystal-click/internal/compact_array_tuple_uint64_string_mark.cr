module CrystalClick
  # Owned flat representation of one exact Compact
  # Array(Tuple(a UInt64, b String)) mark. The slices borrow this result's
  # buffers and are exposed as read-only slices; String payload bytes are
  # copied from authenticated normalized lanes before this owner is returned.
  class CompactArrayTupleUInt64StringMark
    MAX_ITEMS = (Int32::MAX - 1).to_u64

    # Validated borrowed lanes and measured owner bounds shared by both output
    # forms. Kept private so callers cannot retain borrowed normalized bytes.
    private struct PreparedMark
      getter row_count : Int32
      getter element_count : Int32
      getter string_byte_count : Int32
      getter physical_workspace_bytes : UInt64
      getter normalized_workspace_bytes : UInt64
      getter flat_output_workspace_bytes : UInt64
      getter nested_contents_workspace_bytes : UInt64
      getter with_size_stream : Bool
      getter outer_sizes : Bytes
      getter uint64_values : Bytes
      getter string_data : Bytes
      getter string_sizes : Bytes?
      getter traversal : BinaryCodecContext

      @owner : BinaryBulkStreams | CompactPartPhysicalWindow

      def initialize(
        @row_count : Int32,
        @element_count : Int32,
        @string_byte_count : Int32,
        @physical_workspace_bytes : UInt64,
        @normalized_workspace_bytes : UInt64,
        @flat_output_workspace_bytes : UInt64,
        @nested_contents_workspace_bytes : UInt64,
        @with_size_stream : Bool,
        @owner : BinaryBulkStreams | CompactPartPhysicalWindow,
        @outer_sizes : Bytes,
        @uint64_values : Bytes,
        @string_data : Bytes,
        @string_sizes : Bytes?,
        @traversal : BinaryCodecContext,
      )
      end
    end

    # The shared output cursor is used by flat and nested emitters, so row
    # widths, tuple traversal charges, String extents, and terminal checks have
    # one implementation.
    private struct Cursor
      @prepared : PreparedMark
      @row_index : Int32
      @element_index : Int32
      @payload_cursor : Int32
      @string_size_cursor : Int32
      @string_context : BinaryCodecContext?
      @traversal_precharged : Bool

      def initialize(@prepared : PreparedMark, @traversal_precharged : Bool)
        @row_index = 0
        @element_index = 0
        @payload_cursor = 0
        @string_size_cursor = 0
        @string_context = if @prepared.with_size_stream
                            nil
                          else
                            BinaryCodecContext.new(
                              @prepared.traversal.limits,
                              @prepared.string_data,
                              false,
                              @prepared.traversal.budget,
                              false,
                              false,
                            )
                          end
      end

      def next_row_count : Int32
        if @row_index >= @prepared.row_count
          raise CorruptPartError.new("Compact flat Array(Tuple) row cursor exceeds its preflight")
        end
        count = CompactArrayTupleUInt64StringMark.read_u64_le(@prepared.outer_sizes, @row_index * 8)
        unless @traversal_precharged
          @prepared.traversal.visit_node(1)
          @prepared.traversal.preflight_children(count)
          @prepared.traversal.ensure_depth(2) if count > 0_u64
        end
        @row_index += 1
        count.to_i32
      end

      def next_tuple : Tuple(UInt64, Bytes)
        if @element_index >= @prepared.element_count
          raise CorruptPartError.new("Compact flat Array(Tuple) element cursor exceeds its preflight")
        end
        traversal = @prepared.traversal
        unless @traversal_precharged
          traversal.visit_node(2)
          traversal.preflight_children(2_u64)
          traversal.ensure_depth(3)
          traversal.visit_node(3)
          traversal.visit_node(3)
        end

        value = CompactArrayTupleUInt64StringMark.read_u64_le(@prepared.uint64_values, @element_index * 8)
        length = if sizes = @prepared.string_sizes
                   CompactArrayTupleUInt64StringMark.read_u64_le(sizes, @element_index * 8)
                 else
                   (@string_context || raise(CorruptPartError.new("Compact flat String cursor is missing"))).read_var_uint
                 end
        data = @prepared.string_data
        part = if @prepared.string_sizes
                 if @payload_cursor > data.size || length > (data.size - @payload_cursor).to_u64
                   raise CorruptPartError.new("Compact flat String extent is outside its payload lane")
                 end
                 data[@payload_cursor, length.to_i32]
               else
                 (@string_context || raise(CorruptPartError.new("Compact flat String cursor is missing"))).read_slice(length)
               end
        @payload_cursor += part.size
        @string_size_cursor += 8 if @prepared.string_sizes
        @element_index += 1
        {value, part}
      end

      def element_cursor : Int32
        @element_index
      end

      def payload_cursor : Int32
        @payload_cursor
      end

      def ensure_consumed! : Nil
        @string_context.try(&.ensure_consumed)
        unless @row_index == @prepared.row_count && @element_index == @prepared.element_count &&
               @payload_cursor == @prepared.string_byte_count &&
               (!@prepared.string_sizes || @string_size_cursor == @prepared.string_sizes.not_nil!.size)
          raise CorruptPartError.new("Compact flat Array(Tuple) traversal differs from its preflight")
        end
        nil
      end
    end

    # Callback-scoped, single-pass access to one validated normalized mark.
    # This heap owner keeps the detached decoded lanes alive while row handles
    # borrow their String byte slices. It is deliberately not a public
    # materialized column representation.
    class View
      # Stack-only row handle. It points back to the per-mark heap owner rather
      # than to a Cursor local, and the generation check rejects use after the
      # row callback has advanced or returned.
      struct Row
        @view : View
        getter row_index : Int32
        getter tuple_count : Int32

        def initialize(@view : View, @row_index : Int32, @tuple_count : Int32)
        end

        def each_tuple(&block : UInt64, Bytes -> Nil) : Nil
          @view.consume_row_tuples(@row_index, @tuple_count) do |value, string_bytes|
            yield value, string_bytes
          end
          nil
        end
      end

      getter row_count : Int32

      @prepared : PreparedMark
      @cursor : Cursor
      @iteration_started : Bool
      @active_row_index : Int32?
      @active_tuple_count : Int32
      @active_tuple_remaining : Int32
      @active_tuples_consumed : Bool
      @invalid : Bool

      def initialize(@prepared : PreparedMark, @cursor : Cursor)
        @row_count = @prepared.row_count
        @iteration_started = false
        @active_row_index = nil
        @active_tuple_count = 0
        @active_tuple_remaining = 0
        @active_tuples_consumed = false
        @invalid = false
      end

      def each_row(&block : Int32, Row -> Nil) : Nil
        raise ArgumentError.new("Compact Array(Tuple) view expired after its callback") if @invalid
        if @iteration_started
          raise ArgumentError.new("Compact Array(Tuple) view can only be traversed once")
        end
        @iteration_started = true
        begin
          @row_count.times do |row_index|
            tuple_count = @cursor.next_row_count
            @active_row_index = row_index
            @active_tuple_count = tuple_count
            @active_tuple_remaining = tuple_count
            @active_tuples_consumed = false
            yield row_index, Row.new(self, row_index, tuple_count)
            finish_active_row!
            @active_row_index = nil
          end
          @cursor.ensure_consumed!
          nil
        ensure
          @active_row_index = nil
        end
      end

      # :nodoc:
      # Called by the stack row handle; every borrowed value remains valid only
      # while the enclosing batch callback keeps this view alive.
      def consume_row_tuples(row_index : Int32, tuple_count : Int32, &block : UInt64, Bytes -> Nil) : Nil
        raise ArgumentError.new("Compact Array(Tuple) view expired after its callback") if @invalid
        unless @active_row_index == row_index && @active_tuple_count == tuple_count && !@active_tuples_consumed
          raise ArgumentError.new("Compact Array(Tuple) row handle is stale or already consumed")
        end
        @active_tuples_consumed = true
        tuple_count.times do
          value, string_bytes = @cursor.next_tuple
          @active_tuple_remaining -= 1
          yield value, Bytes.new(string_bytes.to_unsafe, string_bytes.size, read_only: true)
        end
        nil
      end

      # :nodoc:
      # Prevent a retained batch from extending the lexical view's usable life.
      def invalidate! : Nil
        @invalid = true
        @active_row_index = nil
        nil
      end

      private def finish_active_row! : Nil
        while @active_tuple_remaining > 0
          @cursor.next_tuple
          @active_tuple_remaining -= 1
        end
        nil
      end
    end

    @row_offsets : Array(UInt64)
    @uint64_values : Array(UInt64)
    @string_offsets : Array(UInt64)
    @string_payload : Bytes
    @retained_workspace_bytes : UInt64

    getter row_count : Int32
    getter element_count : Int32
    getter string_byte_count : Int32

    private def initialize(
      @row_count : Int32,
      @element_count : Int32,
      @string_byte_count : Int32,
      @row_offsets : Array(UInt64),
      @uint64_values : Array(UInt64),
      @string_offsets : Array(UInt64),
      @string_payload : Bytes,
      @retained_workspace_bytes : UInt64,
    )
    end

    # Borrowed read-only views over this result's owned buffers. Keep this owner
    # alive for as long as any returned slice is used.
    def row_offsets : Slice(UInt64)
      Slice.new(@row_offsets.to_unsafe, @row_offsets.size, read_only: true)
    end

    def uint64_values : Slice(UInt64)
      Slice.new(@uint64_values.to_unsafe, @uint64_values.size, read_only: true)
    end

    def string_offsets : Slice(UInt64)
      Slice.new(@string_offsets.to_unsafe, @string_offsets.size, read_only: true)
    end

    def string_payload : Bytes
      Bytes.new(@string_payload.to_unsafe, @string_payload.size, read_only: true)
    end

    def string_bytes_at(element_index : Int) : Bytes
      unless element_index >= 0 && element_index < @element_count
        raise IndexError.new("Array(Tuple) element index is outside the selected mark")
      end
      first = @string_offsets[element_index]
      limit = @string_offsets[element_index + 1]
      Bytes.new(@string_payload.to_unsafe + first.to_i32, (limit - first).to_i32, read_only: true)
    end

    # :nodoc:
    # Logical owner size while this flat mark is retained during conversion.
    def retained_workspace_bytes : UInt64
      @retained_workspace_bytes
    end

    # :nodoc:
    # The table reserves this exact outer Array before reading its mark.
    def self.nested_rows_outer_workspace_bytes(row_count : UInt64) : UInt64
      bytes = instance_sizeof(Array(Array(Tuple(UInt64, String)))).to_u64
      self.checked_add(bytes, self.checked_multiply(row_count, sizeof(Pointer(Array(Tuple(UInt64, String)))).to_u64))
    end

    # :nodoc:
    # :nodoc:
    # Build the established nested typed carrier once per mark. Each String
    # owns a byte-exact copy, including empty strings and invalid UTF-8.
    def to_nested_rows : Array(Array(Tuple(UInt64, String)))
      Array(Array(Tuple(UInt64, String))).new(@row_count) do |row_index|
        first = @row_offsets[row_index].to_i
        limit = @row_offsets[row_index + 1].to_i
        Array(Tuple(UInt64, String)).new(limit - first) do |relative_index|
          element_index = first + relative_index
          {@uint64_values[element_index], String.new(string_bytes_at(element_index))}
        end
      end
    end

    # :nodoc:
    # Validate one normalized exact-type mark without BinaryValue construction.
    # Both the standalone flat owner and typed carrier use this same census.
    private def self.prepare(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      profile : BinaryBulkProfile,
      budget : BinaryCodecBudget,
      physical_workspace_bytes : UInt64,
    ) : PreparedMark
      if budget.writing?
        raise ArgumentError.new("Compact exact Array(Tuple) reader requires a read-direction budget")
      end
      unless type.name == WideTypePlan::TYPE_ARRAY_TUPLE_UINT64_STRING &&
             type.tag == BinaryDataType::TAG_ARRAY
        raise UnsupportedFormatError.new("Compact flat Array(Tuple) reader requires its exact named declaration")
      end
      tuple_type = type.child_at(0)
      unless tuple_type.tag == BinaryDataType::TAG_NAMED_TUPLE && tuple_type.child_count == 2 &&
             tuple_type.field_name_at(0) == "a" && tuple_type.field_name_at(1) == "b" &&
             tuple_type.child_at(0).tag == BinaryDataType::TAG_UINT64 &&
             tuple_type.child_at(1).tag == BinaryDataType::TAG_STRING
        raise CorruptPartError.new("Compact flat Array(Tuple) descriptor differs from its exact declaration")
      end
      unless streams.mark_count == 1 && rows_per_mark.size == 1
        raise CorruptPartError.new("Compact flat Array(Tuple) reader requires exactly one normalized mark")
      end

      traversal = BinaryCodecContext.new(budget.limits, nil, false, budget, false, false)
      traversal.validate_type_tree(type)
      plan = BinaryBulkTypePlan.new(type, profile, nil, budget.limits, false)
      roles = plan.roles
      unless plan.ordinary_role_count == roles.size && streams.role_count == roles.size
        raise CorruptPartError.new("Compact flat Array(Tuple) lane count differs from its exact plan")
      end
      roles.each do |role|
        unless streams.has_role?(role)
          raise CorruptPartError.new("Compact flat Array(Tuple) lane is missing")
        end
      end
      validate_grids!(streams, roles)

      # Match BinaryBulkDecoder's descriptor-grid accounting for a one-mark,
      # non-LowCardinality root after normalization's own grid charges.
      mark_count = streams.mark_count.to_u64
      offsets_per_role = checked_add(mark_count, 1_u64)
      metadata_records = checked_add(checked_multiply(roles.size.to_u64, offsets_per_role), mark_count)
      traversal.preflight_children(metadata_records)
      metadata_records.times { budget.charge_node }

      row_count = rows_per_mark[0]
      if row_count >= Int32::MAX.to_u64
        raise CorruptPartError.new("Compact flat Array(Tuple) row count exceeds its supported domain")
      end
      budget.ensure_future_nodes(row_count)

      wire_bytes = streams.total_input_byte_size
      budget.ensure_wire_bytes(wire_bytes)
      budget.charge_wire_bytes(wire_bytes)

      sizes = streams.stream("root.sizes")
      values = streams.stream("root.elements.field.0.data")
      string_data = streams.stream("root.elements.field.1.data")
      string_sizes = if profile.with_size_stream?
                       streams.stream("root.elements.field.1.string_sizes")
                     else
                       nil
                     end

      sizes_start = sizes.offset_at(0)
      sizes_end = sizes.offset_at(1)
      size_bytes = checked_multiply(row_count, 8_u64)
      unless sizes_end - sizes_start == size_bytes
        raise CorruptPartError.new("Compact flat Array(Tuple) size lane differs from the parent row count")
      end
      outer_sizes = sizes.borrowed_slice(sizes_start, size_bytes)

      element_count = 0_u64
      row_count.to_i.times do |row_index|
        count = read_u64_le(outer_sizes, row_index * 8)
        if count > MAX_ITEMS || element_count > MAX_ITEMS - count
          raise CorruptPartError.new("Compact flat Array(Tuple) element count exceeds its supported domain")
        end
        element_count += count
      end

      fixed_bytes = checked_multiply(element_count, 8_u64)
      value_bytes = lane_slice!(values, fixed_bytes, "UInt64 field")
      size_lane_bytes = if lane = string_sizes
                          lane_slice!(lane, fixed_bytes, "String size")
                        else
                          nil
                        end
      data_bytes = lane_slice!(string_data, nil, "String data")

      string_byte_count = 0_u64
      if profile.with_size_stream?
        string_size_bytes = size_lane_bytes || raise(CorruptPartError.new("Compact flat String size lane is missing"))
        element_count.to_i.times do |index|
          string_byte_count = checked_add(string_byte_count, read_u64_le(string_size_bytes, index * 8))
        end
        unless string_byte_count == data_bytes.size.to_u64
          raise CorruptPartError.new("Compact flat String size lane differs from its payload")
        end
      else
        data_context = BinaryCodecContext.new(budget.limits, data_bytes, false, budget, false, false)
        element_count.to_i.times do
          length = data_context.read_var_uint
          data_context.read_slice(length)
          string_byte_count = checked_add(string_byte_count, length)
        end
        data_context.ensure_consumed
      end
      if string_byte_count > Int32::MAX.to_u64
        raise CorruptPartError.new("Compact flat String payload exceeds its supported domain")
      end

      tuple_edges = checked_multiply(element_count, 3_u64)
      tuple_nodes = checked_multiply(element_count, 3_u64)
      budget.ensure_future_elements(tuple_edges)
      budget.ensure_future_nodes(checked_add(row_count, tuple_nodes))

      result_bytes = flat_result_workspace_bytes(row_count, element_count, string_byte_count)
      if result_bytes > WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
        raise CorruptPartError.new("Compact flat Array(Tuple) mark exceeds the materialization limit")
      end

      retained_normalized = retained_stream_workspace_bytes(streams, roles)
      flat_output_workspace = flat_output_workspace_bytes(row_count, element_count, string_byte_count)
      row_count_i32 = row_count.to_i32
      element_count_i32 = element_count.to_i32
      payload_size = string_byte_count.to_i32
      nested_contents_workspace = nested_rows_contents_workspace_bytes(
        row_count_i32,
        element_count_i32,
        payload_size,
      )

      PreparedMark.new(
        row_count_i32,
        element_count_i32,
        payload_size,
        physical_workspace_bytes,
        retained_normalized,
        flat_output_workspace,
        nested_contents_workspace,
        profile.with_size_stream?,
        streams,
        outer_sizes,
        value_bytes,
        data_bytes,
        size_lane_bytes,
        traversal,
      )
    end

    # Validate a single exact borrowed event view without constructing the
    # generic BinaryBulk role plan or normalized stream owner. The authenticated
    # normalizer has already checked the four physical lanes in serializer
    # order; this repeats the established typed descriptor and codec preflight.
    private def self.prepare_authenticated_event_view(
      type : BinaryDataType,
      lanes : CompactArrayTupleUInt64StringEventLanes,
      profile : BinaryBulkProfile,
      budget : BinaryCodecBudget,
      physical_workspace_bytes : UInt64,
    ) : PreparedMark
      if budget.writing?
        raise ArgumentError.new("Compact exact Array(Tuple) reader requires a read-direction budget")
      end
      # The reader-open admission binds this descriptor to the exact canonical
      # declaration before the protected direct lane carrier can be created.
      # Repeat the structural guard here without recursively rebuilding its
      # canonical name for every borrowed mark.
      unless type.tag == BinaryDataType::TAG_ARRAY && type.child_count == 1
        raise UnsupportedFormatError.new("Compact flat Array(Tuple) reader requires its exact named declaration")
      end
      tuple_type = type.child_at(0)
      unless tuple_type.tag == BinaryDataType::TAG_NAMED_TUPLE && tuple_type.child_count == 2 &&
             tuple_type.field_name_at(0) == "a" && tuple_type.field_name_at(1) == "b" &&
             tuple_type.child_at(0).tag == BinaryDataType::TAG_UINT64 &&
             tuple_type.child_at(1).tag == BinaryDataType::TAG_STRING
        raise CorruptPartError.new("Compact flat Array(Tuple) descriptor differs from its exact declaration")
      end
      unless profile.with_size_stream? && lanes[:mark_index] == lanes[:owner].first_mark
        raise CorruptPartError.new("Compact flat Array(Tuple) reader requires exactly one normalized mark")
      end

      traversal = BinaryCodecContext.new(budget.limits, nil, false, budget, false, false)
      traversal.validate_type_tree(type)

      # Match BinaryBulkDecoder's descriptor-grid accounting for one mark and
      # four ordinary roles, without constructing a role list or offset grids.
      mark_count = 1_u64
      role_count = 4_u64
      metadata_records = checked_add(checked_multiply(role_count, checked_add(mark_count, 1_u64)), mark_count)
      traversal.preflight_children(metadata_records)
      metadata_records.times { budget.charge_node }

      row_count = lanes[:row_count]
      if row_count >= Int32::MAX.to_u64
        raise CorruptPartError.new("Compact flat Array(Tuple) row count exceeds its supported domain")
      end
      budget.ensure_future_nodes(row_count)

      wire_bytes = checked_add(
        checked_add(lanes[:outer_sizes].size.to_u64, lanes[:uint64_values].size.to_u64),
        checked_add(lanes[:string_sizes].size.to_u64, lanes[:string_data].size.to_u64),
      )
      budget.ensure_wire_bytes(wire_bytes)
      budget.charge_wire_bytes(wire_bytes)

      outer_sizes = lanes[:outer_sizes]
      # The direct normalizer already proved exact row/value/String-size
      # extents and returned their bounded sums from immutable physical lanes.
      # Reuse that census instead of re-reading the same size arrays here.
      element_count = lanes[:element_count]
      value_bytes = lanes[:uint64_values]
      size_lane_bytes = lanes[:string_sizes]
      data_bytes = lanes[:string_data]
      string_byte_count = lanes[:string_byte_count]

      tuple_edges = checked_multiply(element_count, 3_u64)
      tuple_nodes = checked_multiply(element_count, 3_u64)
      budget.ensure_future_elements(tuple_edges)
      budget.ensure_future_nodes(checked_add(row_count, tuple_nodes))

      result_bytes = flat_result_workspace_bytes(row_count, element_count, string_byte_count)
      if result_bytes > WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
        raise CorruptPartError.new("Compact flat Array(Tuple) mark exceeds the materialization limit")
      end

      retained_normalized = retained_event_stream_workspace_bytes(wire_bytes)
      flat_output_workspace = flat_output_workspace_bytes(row_count, element_count, string_byte_count)
      row_count_i32 = row_count.to_i32
      element_count_i32 = element_count.to_i32
      payload_size = string_byte_count.to_i32
      nested_contents_workspace = nested_rows_contents_workspace_bytes(
        row_count_i32,
        element_count_i32,
        payload_size,
      )

      PreparedMark.new(
        row_count_i32,
        element_count_i32,
        payload_size,
        physical_workspace_bytes,
        retained_normalized,
        flat_output_workspace,
        nested_contents_workspace,
        true,
        lanes[:owner],
        outer_sizes,
        value_bytes,
        data_bytes,
        size_lane_bytes,
        traversal,
      )
    end

    private def self.retained_event_stream_workspace_bytes(total_input_bytes : UInt64) : UInt64
      roles = {
        "root.sizes",
        "root.elements.field.0.data",
        "root.elements.field.1.string_sizes",
        "root.elements.field.1.data",
      }
      retained_stream_workspace_upper_bound(total_input_bytes, roles)
    end

    # :nodoc:
    # Decode one already-normalized exact-type mark into the standalone flat
    # owner. The caller owns Compact grammar/authentication; prepare proves
    # exact normalized roles, extents, budgets, and output bounds.
    def self.decode(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      profile : BinaryBulkProfile,
      budget : BinaryCodecBudget,
      workspace_observer : Proc(UInt64, Nil),
      physical_workspace_bytes : UInt64,
    ) : CompactArrayTupleUInt64StringMark
      prepared = prepare(type, streams, rows_per_mark, profile, budget, physical_workspace_bytes)
      workspace_observer.call(flat_decode_workspace_bytes(prepared))
      materialize_flat(prepared)
    end

    # :nodoc:
    # The old flat decode phase is kept as a named bound for typed readers that
    # may use its conversion fallback to preserve the former admission limit.
    private def self.flat_decode_workspace_bytes(prepared : PreparedMark) : UInt64
      checked_add(
        prepared.physical_workspace_bytes,
        checked_add(prepared.normalized_workspace_bytes, prepared.flat_output_workspace_bytes),
      )
    end

    # :nodoc:
    # The old post-decode conversion phase bounds flat and final typed owners.
    private def self.flat_conversion_workspace_bytes(prepared : PreparedMark) : UInt64
      checked_add(prepared.flat_output_workspace_bytes, prepared.nested_contents_workspace_bytes)
    end

    # :nodoc:
    # Conservatively include the read-window estimate while final rows and
    # Strings are constructed from detached normalized lanes.
    private def self.direct_typed_workspace_bytes(prepared : PreparedMark) : UInt64
      checked_add(
        prepared.physical_workspace_bytes,
        checked_add(prepared.normalized_workspace_bytes, prepared.nested_contents_workspace_bytes),
      )
    end

    # :nodoc:
    # The borrowed view retains the normalized physical owner and one cursor.
    # The row handle itself is a stack struct, so no per-row objects accumulate.
    private def self.view_workspace_bytes : UInt64
      checked_add(instance_sizeof(View).to_u64, sizeof(View::Row).to_u64)
    end

    # :nodoc:
    # Try to account the already-preflighted row/tuple traversal once after all
    # caller callbacks. If a callback consumed shared capacity, the cursor
    # retains its incremental charging path and its established partial-failure
    # counters. Type-tree validation already proves depths 1/2/3, including for
    # empty marks, and the immutable limits make that proof stable here.
    private def self.try_charge_traversal(prepared : PreparedMark) : Bool
      tuples = prepared.element_count.to_u64
      elements = checked_multiply(tuples, 3_u64)
      nodes = checked_add(prepared.row_count.to_u64, elements)
      prepared.traversal.budget.try_charge_traversal(nodes, elements)
    end

    # :nodoc:
    # Emit nested rows directly when the conservative live-workspace bound fits;
    # otherwise return a flat owner for conversion after normalized sources
    # leave this reader call. Both former workspace phases remain admission
    # guards on either route.
    def self.materialize_typed_or_flat(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      profile : BinaryBulkProfile,
      budget : BinaryCodecBudget,
      physical_workspace_bytes : UInt64,
      workspace_fits : Proc(UInt64, Bool),
      workspace_observer : Proc(UInt64, Nil),
    ) : {Array(Array(Tuple(UInt64, String))) | CompactArrayTupleUInt64StringMark, UInt64}
      prepared = prepare(type, streams, rows_per_mark, profile, budget, physical_workspace_bytes)
      workspace_observer.call(flat_decode_workspace_bytes(prepared))
      ensure_typed_shape_limits!(prepared.row_count.to_u64, prepared.element_count.to_u64, prepared.string_byte_count.to_u64)
      flat_conversion_workspace = flat_conversion_workspace_bytes(prepared)
      direct_workspace = direct_typed_workspace_bytes(prepared)
      if workspace_fits.call(direct_workspace)
        # Keep the old flat+typed conversion bound as an admission guard, but
        # charge direct output once with the physical, normalized, and final
        # owner estimates.
        workspace_observer.call(flat_conversion_workspace)
        workspace_observer.call(direct_workspace)
        rows = materialize_nested_rows(prepared)
        {rows, prepared.nested_contents_workspace_bytes}
      else
        flat = materialize_flat(prepared)
        {flat, prepared.nested_contents_workspace_bytes}
      end
    end

    # :nodoc:
    # Build one detached-lane view after the same flat-decode and flat-to-nested
    # admission checks as the owned reader. All codec traversal charges finish
    # before the view can be published to a callback.
    def self.borrow_typed_view(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      profile : BinaryBulkProfile,
      budget : BinaryCodecBudget,
      physical_workspace_bytes : UInt64,
      workspace_observer : Proc(UInt64, Nil),
    ) : {View, UInt64}
      prepared = prepare(type, streams, rows_per_mark, profile, budget, physical_workspace_bytes)
      publish_typed_view(prepared, workspace_observer)
    end

    # :nodoc:
    # Publish a view directly from the exact authenticated four-lane event
    # carrier. Only the reader's admitted MRK4 WithSizeStream route can create
    # this protected input.
    protected def self.borrow_authenticated_typed_view(
      type : BinaryDataType,
      lanes : CompactArrayTupleUInt64StringEventLanes,
      profile : BinaryBulkProfile,
      budget : BinaryCodecBudget,
      physical_workspace_bytes : UInt64,
      workspace_observer : Proc(UInt64, Nil),
    ) : {View, UInt64}
      prepared = prepare_authenticated_event_view(type, lanes, profile, budget, physical_workspace_bytes)
      publish_typed_view(prepared, workspace_observer)
    end

    private def self.publish_typed_view(
      prepared : PreparedMark,
      workspace_observer : Proc(UInt64, Nil),
    ) : {View, UInt64}
      workspace_observer.call(flat_decode_workspace_bytes(prepared))
      ensure_typed_shape_limits!(prepared.row_count.to_u64, prepared.element_count.to_u64, prepared.string_byte_count.to_u64)
      workspace_observer.call(flat_conversion_workspace_bytes(prepared))

      retained_view_bytes = checked_add(
        prepared.physical_workspace_bytes,
        checked_add(prepared.normalized_workspace_bytes, view_workspace_bytes),
      )
      workspace_observer.call(retained_view_bytes)

      precharged = try_charge_traversal(prepared)
      unless precharged
        # Bulk reservation may fail atomically because another shared budget
        # consumer ran first. Complete the existing incremental charge path
        # now, before publication, then use a precharged cursor in callbacks.
        preflight_cursor = Cursor.new(prepared, false)
        prepared.row_count.times do
          tuple_count = preflight_cursor.next_row_count
          tuple_count.times { preflight_cursor.next_tuple }
        end
        preflight_cursor.ensure_consumed!
      end

      view = View.new(prepared, Cursor.new(prepared, true))
      {view, retained_view_bytes}
    end

    # Build the established standalone flat owner after the shared census.
    private def self.materialize_flat(prepared : PreparedMark) : CompactArrayTupleUInt64StringMark
      row_count_i32 = prepared.row_count
      element_count_i32 = prepared.element_count
      payload_size = prepared.string_byte_count
      row_offsets = Array(UInt64).new(row_count_i32 + 1, 0_u64)
      uint64_values = Array(UInt64).new(element_count_i32, 0_u64)
      string_offsets = Array(UInt64).new(element_count_i32 + 1, 0_u64)
      string_payload = Bytes.new(payload_size)
      cursor = Cursor.new(prepared, try_charge_traversal(prepared))

      row_count_i32.times do |row_index|
        row_elements = cursor.next_row_count
        row_elements.times do
          value, part = cursor.next_tuple
          element_index = cursor.element_cursor - 1
          payload_start = cursor.payload_cursor - part.size
          uint64_values[element_index] = value
          string_offsets[element_index] = payload_start.to_u64
          part.copy_to(string_payload.to_unsafe + payload_start, part.size)
        end
        row_offsets[row_index + 1] = cursor.element_cursor.to_u64
      end
      cursor.ensure_consumed!
      string_offsets[element_count_i32] = cursor.payload_cursor.to_u64

      new(
        row_count_i32,
        element_count_i32,
        payload_size,
        row_offsets,
        uint64_values,
        string_offsets,
        string_payload,
        prepared.flat_output_workspace_bytes,
      )
    end

    # :nodoc:
    # Construct the existing owned nested row carrier directly from borrowed
    # normalized lanes. String.new copies each exact byte slice into its own
    # storage; no flat payload or offset buffers are created.
    private def self.materialize_nested_rows(prepared : PreparedMark) : Array(Array(Tuple(UInt64, String)))
      row_count = prepared.row_count
      cursor = Cursor.new(prepared, try_charge_traversal(prepared))
      rows = Array(Array(Tuple(UInt64, String))).new(row_count) do |row_index|
        row_elements = cursor.next_row_count
        Array(Tuple(UInt64, String)).new(row_elements) do
          value, part = cursor.next_tuple
          {value, String.new(part)}
        end
      end
      cursor.ensure_consumed!
      rows
    end

    # :nodoc:
    private def self.nested_rows_contents_workspace_bytes(
      row_count : Int32,
      element_count : Int32,
      string_byte_count : Int32,
    ) : UInt64
      nested_rows_contents_workspace_bytes(row_count.to_u64, element_count.to_u64, string_byte_count.to_u64)
    end

    private def self.nested_rows_contents_workspace_bytes(
      row_count : UInt64,
      element_count : UInt64,
      string_byte_count : UInt64,
    ) : UInt64
      bytes = checked_multiply(row_count, instance_sizeof(Array(Tuple(UInt64, String))).to_u64)
      bytes = checked_add(bytes, checked_multiply(element_count, sizeof(Tuple(UInt64, String)).to_u64))
      string_owner_bytes = checked_add(instance_sizeof(String).to_u64, 1_u64)
      bytes = checked_add(bytes, checked_multiply(element_count, string_owner_bytes))
      checked_add(bytes, string_byte_count)
    end

    private def self.ensure_typed_shape_limits!(rows : UInt64, tuples : UInt64, string_bytes : UInt64) : Nil
      # These are the recursive object visitor totals for this exact type.
      nodes = 1_u64 + 9_u64 * rows + 14_u64 * tuples
      elements = 4_u64 * rows + 5_u64 * tuples
      tuple_cells = 3_u64 * tuples
      unless nodes <= OfflineTable::MAX_MATERIALIZED_VALUES_ARRAY_ELEMENTS &&
             elements <= OfflineTable::MAX_MATERIALIZED_VALUES_ARRAY_ELEMENTS &&
             tuple_cells <= OfflineTable::MAX_MATERIALIZED_VALUES_TUPLE_CELLS &&
             string_bytes <= OfflineTable::MAX_MATERIALIZED_VALUES_STRING_BYTES
        raise CorruptPartError.new("Compact selected mark exceeds aggregate materialization limit")
      end
      nil
    end

    private def self.validate_grids!(streams : BinaryBulkStreams, roles : Array(String)) : Nil
      roles.each do |role|
        stream = streams.stream(role)
        unless stream.mark_count == 1 && stream.offset_count == 2 && stream.offset_at(0) == 0_u64
          raise CorruptPartError.new("Compact flat Array(Tuple) lane has an invalid mark grid")
        end
        terminal = stream.offset_at(1)
        unless terminal == stream.byte_size.to_u64
          raise CorruptPartError.new("Compact flat Array(Tuple) lane terminal offset is invalid")
        end
      end
    end

    private def self.lane_slice!(stream : BinaryBulkStream, expected_size : UInt64?, label : String) : Bytes
      first = stream.offset_at(0)
      finish = stream.offset_at(1)
      size = finish - first
      if expected = expected_size
        unless size == expected
          raise CorruptPartError.new("Compact flat #{label} lane differs from its element count")
        end
      end
      stream.borrowed_slice(first, size)
    end

    private def self.retained_stream_workspace_bytes(streams : BinaryBulkStreams, roles : Array(String)) : UInt64
      retained_stream_workspace_upper_bound(streams.total_input_byte_size, roles)
    end

    private def self.retained_stream_workspace_upper_bound(total_input_bytes : UInt64, roles : Array(String)) : UInt64
      role_bytes = 0_u64
      roles.each { |role| role_bytes = checked_add(role_bytes, role.bytesize.to_u64) }
      retained_stream_workspace_upper_bound(total_input_bytes, roles.size.to_u64, role_bytes)
    end

    private def self.retained_stream_workspace_upper_bound(total_input_bytes : UInt64, roles : Tuple) : UInt64
      role_bytes = 0_u64
      roles.each { |role| role_bytes = checked_add(role_bytes, role.bytesize.to_u64) }
      retained_stream_workspace_upper_bound(total_input_bytes, roles.size.to_u64, role_bytes)
    end

    private def self.retained_stream_workspace_upper_bound(
      total_input_bytes : UInt64,
      role_count : UInt64,
      role_bytes : UInt64,
    ) : UInt64
      bytes = checked_add(instance_sizeof(BinaryBulkStreams).to_u64, instance_sizeof(Hash(String, BinaryBulkStream)).to_u64)
      bytes = checked_add(bytes, total_input_bytes)
      offsets = checked_multiply(checked_multiply(role_count, 2_u64), sizeof(UInt64).to_u64)
      bytes = checked_add(bytes, offsets)
      stream_owner = checked_add(instance_sizeof(BinaryBulkStream).to_u64, instance_sizeof(String).to_u64)
      stream_owner = checked_add(stream_owner, sizeof(Bytes).to_u64)
      stream_owner = checked_add(stream_owner, instance_sizeof(Array(UInt64)).to_u64)
      bytes = checked_add(bytes, checked_multiply(role_count, stream_owner))
      bytes = checked_add(bytes, role_bytes)
      checked_add(bytes, role_count)
    end

    # Upper bound for the three observer phases of the exact one-mark view
    # path. WithSize encodes 8 bytes per row, 16 bytes per tuple, and payload
    # bytes, so each individual extent is bounded by the complete coalesced
    # interval. Exact role names preserve its metadata charge.
    def self.event_snapshot_view_workspace_upper_bound(
      physical_workspace_bytes : UInt64,
      logical_bytes : UInt64,
      max_rows : UInt64,
      roles : Array(String),
    ) : UInt64?
      return nil unless roles.size == 4

      max_tuples = logical_bytes // 16_u64
      flat = flat_output_workspace_bytes(max_rows, max_tuples, logical_bytes)
      result_bytes = flat_result_workspace_bytes(max_rows, max_tuples, logical_bytes)
      return nil if result_bytes > WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64

      retained_streams = retained_stream_workspace_upper_bound(logical_bytes, roles)
      nested = nested_rows_contents_workspace_bytes(max_rows, max_tuples, logical_bytes)
      view = view_workspace_bytes
      decode_phase = checked_add(
        physical_workspace_bytes,
        checked_add(retained_streams, flat),
      )
      conversion_phase = checked_add(flat, nested)
      view_phase = checked_add(
        physical_workspace_bytes,
        checked_add(retained_streams, view),
      )
      Math.max(decode_phase, Math.max(conversion_phase, view_phase))
    rescue ex : CorruptPartError | BoundsError | OverflowError
      nil
    end

    private def self.flat_result_workspace_bytes(
      row_count : UInt64,
      element_count : UInt64,
      string_byte_count : UInt64,
    ) : UInt64
      checked_add(
        checked_multiply(checked_add(row_count, 1_u64), 8_u64),
        checked_add(
          checked_multiply(checked_add(element_count, 1_u64), 8_u64),
          checked_add(checked_multiply(element_count, 8_u64), string_byte_count),
        ),
      )
    end

    private def self.flat_output_workspace_bytes(
      row_count : UInt64,
      element_count : UInt64,
      string_byte_count : UInt64,
    ) : UInt64
      result_bytes = flat_result_workspace_bytes(row_count, element_count, string_byte_count)
      array_headers = checked_multiply(instance_sizeof(Array(UInt64)).to_u64, 3_u64)
      checked_add(
        instance_sizeof(CompactArrayTupleUInt64StringMark).to_u64,
        checked_add(result_bytes, checked_add(array_headers, sizeof(Bytes).to_u64)),
      )
    end

    # :nodoc:
    def self.read_u64_le(bytes : Bytes, offset : Int) : UInt64
      if offset < 0 || offset > bytes.size - sizeof(UInt64)
        raise CorruptPartError.new("Compact flat Array(Tuple) UInt64 lane is truncated")
      end
      # The lane can begin at an unaligned frame offset. ByteFormat copies
      # the eight validated bytes without requiring pointer alignment.
      lane = Bytes.new(bytes.to_unsafe + offset, sizeof(UInt64), read_only: true)
      IO::ByteFormat::LittleEndian.decode(UInt64, lane)
    end

    private def self.checked_add(left : UInt64, right : UInt64) : UInt64
      if left > UInt64::MAX - right
        raise CorruptPartError.new("Compact flat Array(Tuple) size overflows UInt64")
      end
      left + right
    end

    private def self.checked_multiply(left : UInt64, right : UInt64) : UInt64
      if right > 0_u64 && left > UInt64::MAX // right
        raise CorruptPartError.new("Compact flat Array(Tuple) size overflows UInt64")
      end
      left * right
    end
  end

  alias CompactArrayTupleUInt64StringView = CompactArrayTupleUInt64StringMark::View
end
