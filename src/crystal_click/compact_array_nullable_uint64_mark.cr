module CrystalClick
  # Exact owned typed carrier for one ordinary Compact
  # Array(Nullable(UInt64)) mark. The nested arrays retain the public legacy
  # carrier while the row's BinaryValue tree is never built.
  class CompactArrayNullableUInt64Mark
    MAX_ITEMS = (Int32::MAX - 1).to_u64

    getter rows : Array(Array(UInt64?))
    getter element_count : UInt64
    getter present_count : UInt64
    getter carrier_estimate_bytes : UInt64

    private ROLES = ["root.elements.nested.data", "root.elements.nulls", "root.sizes"]

    private struct PreparedMark
      getter row_count : Int32
      getter element_count : UInt64
      getter present_count : UInt64
      getter carrier_estimate_bytes : UInt64
      getter outer_sizes : Bytes
      getter nulls : Bytes
      getter uint64_values : Bytes

      def initialize(
        @row_count : Int32,
        @element_count : UInt64,
        @present_count : UInt64,
        @carrier_estimate_bytes : UInt64,
        @outer_sizes : Bytes,
        @nulls : Bytes,
        @uint64_values : Bytes,
      )
      end
    end

    private def initialize(
      @rows : Array(Array(UInt64?)),
      @element_count : UInt64,
      @present_count : UInt64,
      @carrier_estimate_bytes : UInt64,
    )
    end

    # :nodoc:
    # Validate normalized lanes, reserve legacy-equivalent BinaryValue owner
    # usage, and preflight the eventual typed carrier before allocating rows.
    def self.materialize_typed(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      budget : BinaryCodecBudget,
      legacy_owner_charge : Proc(UInt64, UInt64, Nil),
      typed_output_preflight : Proc(UInt64, Nil),
    ) : CompactArrayNullableUInt64Mark
      prepared = prepare(
        type,
        streams,
        rows_per_mark,
        budget,
      )

      legacy_owner_charge.call(prepared.element_count, prepared.present_count)
      output_bytes = nested_output_workspace_bytes(
        prepared.row_count.to_u64,
        prepared.element_count,
      )
      typed_output_preflight.call(output_bytes)

      rows = materialize_rows(prepared)
      new(
        rows,
        prepared.element_count,
        prepared.present_count,
        prepared.carrier_estimate_bytes,
      )
    end

    private def self.prepare(
      type : BinaryDataType,
      streams : BinaryBulkStreams,
      rows_per_mark : Array(UInt64),
      budget : BinaryCodecBudget,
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
      # BinaryBulk decoder, before allocating or traversing the physical lanes.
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

      wire_bytes = streams.total_input_byte_size
      budget.ensure_wire_bytes(wire_bytes)
      budget.charge_wire_bytes(wire_bytes)

      element_count = 0_u64
      present_count = 0_u64
      null_cursor = 0
      row_count.to_i.times do |row_index|
        count = read_u64_le(outer_sizes, row_index * 8)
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
        outer_sizes,
        null_bytes,
        data_bytes,
      )
    end

    private def self.materialize_rows(prepared : PreparedMark) : Array(Array(UInt64?))
      rows = Array(Array(UInt64?)).new(prepared.row_count)
      null_cursor = 0
      value_cursor = 0
      prepared.row_count.times do |row_index|
        count = read_u64_le(prepared.outer_sizes, row_index * 8)
        if count > MAX_ITEMS
          raise CorruptPartError.new("Compact Array(Nullable(UInt64)) row exceeds its supported domain")
        end
        row = Array(UInt64?).new(count.to_i32)
        count.to_i.times do
          flag = prepared.nulls[null_cursor]?
          if flag == 1_u8
            row << nil
          else
            value = IO::ByteFormat::LittleEndian.decode(UInt64, prepared.uint64_values[value_cursor, sizeof(UInt64)])
            row << value
          end
          null_cursor += 1
          value_cursor += 8
        end
        rows << row
      end

      unless rows.size == prepared.row_count && null_cursor == prepared.nulls.size &&
             value_cursor == prepared.uint64_values.size
        raise CorruptPartError.new("Compact Array(Nullable(UInt64)) traversal differs from its lane census")
      end
      rows
    end

    private def self.nested_output_workspace_bytes(rows : UInt64, elements : UInt64) : UInt64
      bytes = instance_sizeof(CompactArrayNullableUInt64Mark).to_u64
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
      value = 0_u64
      8.times { |index| value |= bytes[offset + index].to_u64 << (index * 8) }
      value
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
