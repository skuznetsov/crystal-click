module CrystalClick
  # Retained owner and exact typed view for one ordinary Compact
  # Array(Nullable(UInt64)) mark. The physical lanes stay borrowed and the
  # legacy nested arrays are built only if an old accessor is requested.
  class CompactArrayNullableUInt64Mark
    MAX_ITEMS             = (Int32::MAX - 1).to_u64
    NULL_MAP_LOW_BIT_MASK = 0x0101_0101_0101_0101_u64

    getter row_count : Int32
    getter element_count : UInt64
    getter present_count : UInt64
    getter carrier_estimate_bytes : UInt64

    private ROLES                       = ["root.elements.nested.data", "root.elements.nulls", "root.sizes"]
    private LEGACY_MUTEX_INITIALIZATION = Thread::Mutex.new

    private struct PreparedMark
      getter row_count : Int32
      getter element_count : UInt64
      getter present_count : UInt64
      getter carrier_estimate_bytes : UInt64
      getter streams : BinaryBulkStreams | CompactPartPhysicalWindow | CompactArrayNullableUInt64LaneOwner
      getter outer_sizes : Bytes
      getter nulls : Bytes
      getter uint64_values : Bytes

      def initialize(
        @row_count : Int32,
        @element_count : UInt64,
        @present_count : UInt64,
        @carrier_estimate_bytes : UInt64,
        @streams : BinaryBulkStreams | CompactPartPhysicalWindow | CompactArrayNullableUInt64LaneOwner,
        @outer_sizes : Bytes,
        @nulls : Bytes,
        @uint64_values : Bytes,
      )
      end
    end

    @streams : BinaryBulkStreams | CompactPartPhysicalWindow | CompactArrayNullableUInt64LaneOwner
    @nulls : Bytes
    @uint64_values : Bytes
    @row_offsets : Array(UInt32)
    @legacy_rows : Array(Array(UInt64?))?
    @legacy_rows_mutex : Atomic(Thread::Mutex?)

    private def initialize(
      @streams : BinaryBulkStreams | CompactPartPhysicalWindow | CompactArrayNullableUInt64LaneOwner,
      @nulls : Bytes,
      @uint64_values : Bytes,
      @row_offsets : Array(UInt32),
      @row_count : Int32,
      @element_count : UInt64,
      @present_count : UInt64,
      @carrier_estimate_bytes : UInt64,
    )
      @legacy_rows = nil
      @legacy_rows_mutex = Atomic(Thread::Mutex?).new(nil)
    end

    # :nodoc:
    # Validate and charge every lane before the mark is exposed to a callback.
    # The eventual preflight retains the existing conservative nested-carrier
    # bound even though the fast view itself owns only a row-prefix index.
    def self.materialize_typed(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      budget : BinaryCodecBudget,
      legacy_owner_charge : Proc(UInt64, UInt64, Nil),
      typed_output_preflight : Proc(UInt64, Nil),
    ) : CompactArrayNullableUInt64Mark
      materialize_prepared(type, streams, rows_per_mark, budget, legacy_owner_charge, typed_output_preflight, false)
    end

    # :nodoc:
    # The Compact direct reader calls this immediately after exact MRK4
    # normalization. Only all-authenticated lanes from one callback window
    # permit deriving the already-validated count from the nullable event
    # length; copied normalizer output retains the public census path.
    protected def self.materialize_normalized_typed(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      budget : BinaryCodecBudget,
      legacy_owner_charge : Proc(UInt64, UInt64, Nil),
      typed_output_preflight : Proc(UInt64, Nil),
    ) : CompactArrayNullableUInt64Mark
      materialize_prepared(
        type,
        streams,
        rows_per_mark,
        budget,
        legacy_owner_charge,
        typed_output_preflight,
        true,
      )
    end

    # :nodoc:
    # Materialize directly from the authenticated physical callback lanes.
    # The authenticated window or detached lane owner retains the borrowed slices.
    protected def self.materialize_authenticated_typed(
      type : BinaryDataType,
      authenticated : {owner: CompactPartPhysicalWindow | CompactArrayNullableUInt64LaneOwner, mark_index: Int32, row_count: UInt64, sizes: Bytes, nulls: Bytes, uint64_values: Bytes, element_count: UInt64, present_count: UInt64},
      budget : BinaryCodecBudget,
      legacy_owner_charge : Proc(UInt64, UInt64, Nil),
      typed_output_preflight : Proc(UInt64, Nil),
    ) : CompactArrayNullableUInt64Mark
      prepared = prepare_authenticated(type, authenticated, budget)
      materialize_prepared_owner(prepared, legacy_owner_charge, typed_output_preflight)
    end

    private def self.materialize_prepared(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      budget : BinaryCodecBudget,
      legacy_owner_charge : Proc(UInt64, UInt64, Nil),
      typed_output_preflight : Proc(UInt64, Nil),
      use_normalized_census : Bool,
    ) : CompactArrayNullableUInt64Mark
      prepared = prepare(type, streams, rows_per_mark, budget, use_normalized_census)

      materialize_prepared_owner(prepared, legacy_owner_charge, typed_output_preflight)
    end

    private def self.materialize_prepared_owner(
      prepared : PreparedMark,
      legacy_owner_charge : Proc(UInt64, UInt64, Nil),
      typed_output_preflight : Proc(UInt64, Nil),
    ) : CompactArrayNullableUInt64Mark
      legacy_owner_charge.call(prepared.element_count, prepared.present_count)
      output_bytes = nested_output_workspace_bytes(
        prepared.row_count.to_u64,
        prepared.element_count,
      )
      typed_output_preflight.call(output_bytes)

      row_offsets = materialize_row_offsets(prepared)
      new(
        prepared.streams,
        prepared.nulls,
        prepared.uint64_values,
        row_offsets,
        prepared.row_count,
        prepared.element_count,
        prepared.present_count,
        prepared.carrier_estimate_bytes,
      )
    end

    private def self.prepare_authenticated(
      type : BinaryDataType,
      authenticated : {owner: CompactPartPhysicalWindow | CompactArrayNullableUInt64LaneOwner, mark_index: Int32, row_count: UInt64, sizes: Bytes, nulls: Bytes, uint64_values: Bytes, element_count: UInt64, present_count: UInt64},
      budget : BinaryCodecBudget,
    ) : PreparedMark
      if budget.writing?
        raise ArgumentError.new("Compact Array(Nullable(UInt64)) reader requires a read-direction budget")
      end
      unless array_nullable_uint64_type?(type)
        raise UnsupportedFormatError.new("Compact direct reader requires exact Array(Nullable(UInt64))")
      end

      owner = authenticated[:owner]
      mark_index = authenticated[:mark_index]
      row_count = authenticated[:row_count]
      outer_sizes = authenticated[:sizes]
      null_bytes = authenticated[:nulls]
      data_bytes = authenticated[:uint64_values]
      element_count = authenticated[:element_count]
      present_count = authenticated[:present_count]
      if window = owner.as?(CompactPartPhysicalWindow)
        unless window.mode.mrk4? && window.mark_count == 1 && window.first_mark == mark_index
          raise ArgumentError.new("authenticated nullable-array mark owner does not match its physical window")
        end
      end
      unless outer_sizes.read_only? && null_bytes.read_only? && data_bytes.read_only?
        raise ArgumentError.new("authenticated nullable-array lanes must be read-only")
      end

      traversal = BinaryCodecContext.new(budget.limits, nil, false, budget, false, false)
      traversal.validate_type_tree(type)

      metadata_records = checked_add(checked_multiply(ROLES.size.to_u64, 2_u64), 1_u64)
      unless budget.try_charge_traversal(metadata_records, metadata_records)
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) metadata exceeds codec traversal limits")
      end

      if row_count > MAX_ITEMS
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) row count exceeds its supported domain")
      end
      size_bytes = checked_multiply(row_count, sizeof(UInt64).to_u64)
      unless outer_sizes.size.to_u64 == size_bytes
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) size lane differs from its parent row count")
      end

      wire_bytes = checked_add(
        checked_add(size_bytes, null_bytes.size.to_u64),
        data_bytes.size.to_u64,
      )
      budget.ensure_wire_bytes(wire_bytes)
      budget.charge_wire_bytes(wire_bytes)

      if element_count > MAX_ITEMS
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) element count exceeds its supported domain")
      end
      unless null_bytes.size.to_u64 == element_count
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) null lane differs from its size census")
      end

      prepare_materialization_tail(
        traversal,
        owner,
        row_count,
        element_count,
        present_count,
        outer_sizes,
        null_bytes,
        data_bytes,
        budget,
      )
    end

    private def self.prepare_materialization_tail(
      traversal : BinaryCodecContext,
      owner : BinaryBulkStreams | CompactPartPhysicalWindow | CompactArrayNullableUInt64LaneOwner,
      row_count : UInt64,
      element_count : UInt64,
      present_count : UInt64,
      outer_sizes : Bytes,
      null_bytes : Bytes,
      data_bytes : Bytes,
      budget : BinaryCodecBudget,
    ) : PreparedMark
      expected_data_bytes = checked_multiply(element_count, sizeof(UInt64).to_u64)
      unless data_bytes.size.to_u64 == expected_data_bytes
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) UInt64 lane differs from its element count")
      end
      callback_slices = checked_add(row_count, WidePartTable::MAX_BATCH_ROWS.to_u64 - 1_u64) // WidePartTable::MAX_BATCH_ROWS.to_u64
      carrier_estimate_bytes = BinaryValueTypedBatchAdapter.estimated_array_nullable_uint64_materialization_bytes(
        row_count,
        element_count,
        present_count,
        callback_slices,
      ) || raise(CorruptPartError.new("Compact Array(Nullable(UInt64)) has no bounded typed carrier estimate"))

      traversal.ensure_depth(1) if row_count > 0_u64
      if element_count > 0_u64
        traversal.ensure_depth(2)
        traversal.ensure_depth(3)
      end
      traversal_nodes = checked_add(row_count, checked_multiply(element_count, 2_u64))
      traversal_edges = checked_multiply(element_count, 2_u64)
      unless budget.try_charge_traversal(traversal_nodes, traversal_edges)
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) traversal exceeds codec limits")
      end
      if carrier_estimate_bytes > WidePartTable::MAX_MARK_MATERIALIZED_BYTES.to_u64
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) mark exceeds the materialization limit")
      end

      PreparedMark.new(
        row_count.to_i32,
        element_count,
        present_count,
        carrier_estimate_bytes,
        owner,
        outer_sizes,
        null_bytes,
        data_bytes,
      )
    end

    # Return a row-bounded view. The mark retains either its normalized streams
    # or the authenticated physical window that owns its borrowed lanes.
    def view(row_offset : Int, row_count : Int) : CompactArrayNullableUInt64View
      if row_offset < 0 || row_count < 0 || row_offset > @row_count - row_count
        raise IndexError.new("Compact Array(Nullable(UInt64)) row view is outside its mark")
      end
      CompactArrayNullableUInt64View.new(self, row_offset.to_i32, row_count.to_i32)
    end

    # :nodoc:
    # Read-only row-prefix index shared by every batch view of this mark.
    def row_offsets : Slice(UInt32)
      Slice.new(@row_offsets.to_unsafe, @row_offsets.size, read_only: true)
    end

    # :nodoc:
    # Legacy mutable nested arrays are materialized once per mark and shared
    # by both exact and generic accessors. The mutex protects retained batches
    # whose callers request these accessors concurrently.
    def legacy_rows_slice(row_offset : Int, row_count : Int) : Slice(Array(UInt64?))
      if row_offset < 0 || row_count < 0 || row_offset > @row_count - row_count
        raise IndexError.new("Compact Array(Nullable(UInt64)) legacy row view is outside its mark")
      end
      cached_rows = rows
      Slice.new(cached_rows.to_unsafe + row_offset, row_count)
    end

    # Preserve the original mark carrier accessor. Reading it opts into the
    # same lazy mutable nested rows used by the old batch accessors.
    def rows : Array(Array(UInt64?))
      mutex = @legacy_rows_mutex.get || LEGACY_MUTEX_INITIALIZATION.synchronize do
        @legacy_rows_mutex.get || Thread::Mutex.new.tap { |new_mutex| @legacy_rows_mutex.set(new_mutex) }
      end
      mutex.synchronize do
        @legacy_rows ||= materialize_legacy_rows
      end
    end

    # :nodoc:
    # Read a prevalidated nullable value without aligned or borrowed-pointer
    # loads. ByteFormat decodes little-endian UInt64 from its exact byte range.
    def value_at(element_index : UInt32) : UInt64?
      index = element_index.to_u64
      unless index < @element_count
        raise IndexError.new("Compact Array(Nullable(UInt64)) element index is outside its mark")
      end
      null_flag = @nulls[index.to_i]
      return nil if null_flag == 1_u8
      byte_offset = (index * sizeof(UInt64).to_u64).to_i
      IO::ByteFormat::LittleEndian.decode(UInt64, @uint64_values[byte_offset, sizeof(UInt64)])
    end

    # :nodoc:
    # Validate a complete Row range before exposing its borrowed lanes.
    # Invalid public Row.new handles must retain the scalar fallback because it
    # can yield a valid prefix before the first out-of-range value.
    protected def row_lanes_if_valid(
      first_element_index : UInt32,
      element_count : UInt32,
    ) : Tuple(Bytes, Bytes)?
      first = first_element_index.to_u64
      count_u64 = element_count.to_u64
      if first > @element_count || count_u64 > @element_count - first
        return nil
      end
      {@nulls, @uint64_values}
    end

    private def materialize_legacy_rows : Array(Array(UInt64?))
      Array(Array(UInt64?)).new(@row_count) do |row_index|
        first = @row_offsets[row_index]
        limit = @row_offsets[row_index + 1]
        Array(UInt64?).new((limit - first).to_i32) do |element_offset|
          value_at(first + element_offset.to_u32)
        end
      end
    end

    private def self.prepare(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      budget : BinaryCodecBudget,
      use_normalized_census : Bool,
    ) : PreparedMark
      if budget.writing?
        raise ArgumentError.new("Compact Array(Nullable(UInt64)) reader requires a read-direction budget")
      end
      unless array_nullable_uint64_type?(type)
        raise UnsupportedFormatError.new("Compact direct reader requires exact Array(Nullable(UInt64))")
      end
      unless streams.mark_count == 1 && rows_per_mark.size == 1
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) reader requires exactly one mark")
      end

      traversal = BinaryCodecContext.new(budget.limits, nil, false, budget, false, false)
      traversal.validate_type_tree(type)
      unless streams.role_count == ROLES.size
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) lane roster differs from its exact plan")
      end
      ROLES.each do |role|
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) lane is missing") unless streams.has_role?(role)
        validate_grid!(streams.stream(role))
      end

      # Keep the one-mark descriptor-grid charges aligned with the recursive
      # BinaryBulk decoder, before traversing the physical lanes.
      metadata_records = checked_add(checked_multiply(ROLES.size.to_u64, 2_u64), 1_u64)
      unless budget.try_charge_traversal(metadata_records, metadata_records)
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) metadata exceeds codec traversal limits")
      end

      row_count = rows_per_mark[0]
      if row_count > MAX_ITEMS
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) row count exceeds its supported domain")
      end
      size_bytes = checked_multiply(row_count, 8_u64)
      sizes_stream = streams.stream("root.sizes")
      unless sizes_stream.offset_at(1) - sizes_stream.offset_at(0) == size_bytes
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) size lane differs from its parent row count")
      end
      outer_sizes = sizes_stream.borrowed_slice(sizes_stream.offset_at(0), size_bytes)

      null_stream = streams.stream("root.elements.nulls")
      data_stream = streams.stream("root.elements.nested.data")
      null_bytes = null_stream.borrowed_slice(null_stream.offset_at(0), null_stream.offset_at(1) - null_stream.offset_at(0))
      data_bytes = data_stream.borrowed_slice(data_stream.offset_at(0), data_stream.offset_at(1) - data_stream.offset_at(0))
      use_normalized_census = use_normalized_census && budget.limits.same?(BinaryBulkCodec::DEFAULT_LIMITS) &&
                              sizes_stream.shares_authenticated_window_with?(null_stream) &&
                              sizes_stream.shares_authenticated_window_with?(data_stream)

      wire_bytes = streams.total_input_byte_size
      budget.ensure_wire_bytes(wire_bytes)
      budget.charge_wire_bytes(wire_bytes)

      # First count rows without walking the null map for every element. If
      # counts overflow or the null lane has a different length, rerun the
      # original interleaved checks so malformed-input precedence stays exact.
      element_count = 0_u64
      counts_are_bounded = true
      if use_normalized_census
        element_count = null_bytes.size.to_u64
        if element_count > MAX_ITEMS
          raise CorruptPartError.new("Compact Array(Nullable(UInt64)) element count exceeds its supported domain")
        end
      else
        row_count.to_i.times do |row_index|
          count = read_u64_le(outer_sizes, row_index * sizeof(UInt64))
          if count > MAX_ITEMS || element_count > MAX_ITEMS - count
            counts_are_bounded = false
            break
          end
          element_count += count
        end
      end

      present_count = 0_u64
      if counts_are_bounded && element_count == null_bytes.size.to_u64
        null_count = count_null_flags_fast(null_bytes)
        present_count = element_count - null_count
      else
        element_count = 0_u64
        null_cursor = 0
        row_count.to_i.times do |row_index|
          count = read_u64_le(outer_sizes, row_index * sizeof(UInt64))
          if count > MAX_ITEMS || element_count > MAX_ITEMS - count
            raise CorruptPartError.new("Compact Array(Nullable(UInt64)) element count exceeds its supported domain")
          end
          element_count += count

          count.to_i.times do
            flag = null_bytes[null_cursor]?
            unless flag == 0_u8 || flag == 1_u8
              raise CorruptPartError.new("Nullable bulk null-map flag must be zero or one")
            end
            if flag == 0_u8
              present_count += 1_u64
            end
            null_cursor += 1
          end
        end

        unless null_cursor == null_bytes.size
          raise CorruptPartError.new("Compact Array(Nullable(UInt64)) null lane differs from its size census")
        end
      end

      prepare_materialization_tail(
        traversal,
        streams,
        row_count,
        element_count,
        present_count,
        outer_sizes,
        null_bytes,
        data_bytes,
        budget,
      )
    end

    private def self.materialize_row_offsets(prepared : PreparedMark) : Array(UInt32)
      offsets = Array(UInt32).new(prepared.row_count + 1, 0_u32)
      cursor = 0_u64
      prepared.row_count.times do |row_index|
        offsets[row_index] = cursor.to_u32
        cursor += read_u64_le(prepared.outer_sizes, row_index * 8)
      end
      offsets[prepared.row_count] = cursor.to_u32
      unless cursor == prepared.element_count
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) row-prefix index differs from its census")
      end
      offsets
    end

    protected def self.nested_output_workspace_bytes(rows : UInt64, elements : UInt64) : UInt64
      bytes = instance_sizeof(CompactArrayNullableUInt64Mark).to_u64
      # Include the UInt32 prefix index and the mutex and nested arrays that
      # a later legacy accessor may initialize.
      bytes = checked_add(bytes, instance_sizeof(Thread::Mutex).to_u64)
      bytes = checked_add(bytes, instance_sizeof(Array(UInt32)).to_u64)
      bytes = checked_add(bytes, checked_multiply(checked_add(rows, 1_u64), sizeof(UInt32).to_u64))
      bytes = checked_add(bytes, instance_sizeof(Array(Array(UInt64?))).to_u64)
      bytes = checked_add(bytes, checked_multiply(rows, sizeof(Pointer(Array(UInt64?))).to_u64))
      bytes = checked_add(bytes, checked_multiply(rows, instance_sizeof(Array(UInt64?)).to_u64))
      bytes = checked_add(bytes, checked_multiply(elements, sizeof(UInt64?).to_u64))
      bytes
    end

    private def self.validate_grid!(stream : BinaryBulkStream) : Nil
      unless stream.mark_count == 1 && stream.offset_count == 2 && stream.offset_at(0) == 0_u64
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) lane has an invalid mark grid")
      end
      unless stream.offset_at(1) == stream.byte_size.to_u64
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) lane terminal offset is invalid")
      end
    end

    private def self.array_nullable_uint64_type?(type : BinaryDataType) : Bool
      type.name == "Array(Nullable(UInt64))" && type.tag == BinaryDataType::TAG_ARRAY &&
        type.child_count == 1 && type.child_at(0).tag == BinaryDataType::TAG_NULLABLE &&
        type.child_at(0).child_count == 1 && type.child_at(0).child_at(0).tag == BinaryDataType::TAG_UINT64 &&
        type.child_at(0).child_at(0).child_count == 0
    end

    private def self.read_u64_le(bytes : Bytes, offset : Int) : UInt64
      if offset < 0 || offset > bytes.size - 8
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) UInt64 lane is truncated")
      end
      IO::ByteFormat::LittleEndian.decode(UInt64, bytes[offset, sizeof(UInt64)])
    end

    private def self.count_null_flags_fast(bytes : Bytes) : UInt64
      null_count = 0_u64
      cursor = 0
      while cursor <= bytes.size - sizeof(UInt64)
        flags = IO::ByteFormat::LittleEndian.decode(UInt64, bytes[cursor, sizeof(UInt64)])
        unless (flags & ~NULL_MAP_LOW_BIT_MASK) == 0_u64
          raise CorruptPartError.new("Nullable bulk null-map flag must be zero or one")
        end
        null_count += flags.popcount.to_u64
        cursor += sizeof(UInt64)
      end

      while cursor < bytes.size
        flag = bytes[cursor]
        unless flag == 0_u8 || flag == 1_u8
          raise CorruptPartError.new("Nullable bulk null-map flag must be zero or one")
        end
        null_count += flag.to_u64
        cursor += 1
      end
      null_count
    end

    private def self.checked_add(left : UInt64, right : UInt64) : UInt64
      raise CorruptPartError.new("Compact Array(Nullable(UInt64)) size overflows UInt64") if left > UInt64::MAX - right
      left + right
    end

    private def self.checked_multiply(left : UInt64, right : UInt64) : UInt64
      raise CorruptPartError.new("Compact Array(Nullable(UInt64)) size overflows UInt64") if right > 0_u64 && left > UInt64::MAX // right
      left * right
    end
  end
end
