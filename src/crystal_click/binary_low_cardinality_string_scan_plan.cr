module CrystalClick
  # Scan-local owner for the exact Compact root LowCardinality(String)
  # profile. It retains validated per-mark dictionary byte slices and the
  # immutable packed index lane; String values are copied only when a mark is
  # materialized.
  class BinaryLowCardinalityStringScanPlan
    struct Mark
      getter dictionary : Array(Bytes)
      getter row_ids_start : UInt64
      getter width : Int32
      getter row_count : UInt64
      getter dictionary_payload_bytes : UInt64

      def initialize(
        @dictionary : Array(Bytes),
        @row_ids_start : UInt64,
        @width : Int32,
        @row_count : UInt64,
        @dictionary_payload_bytes : UInt64,
      )
      end
    end

    @index_stream : BinaryBulkStream
    @marks : Array(Mark)
    @expected_mark_count : Int32
    @retained_workspace_bytes : UInt64?
    @max_materialized_rows : UInt64?

    def initialize(@index_stream : BinaryBulkStream)
      @expected_mark_count = @index_stream.mark_count
      @marks = [] of Mark
      @retained_workspace_bytes = nil
      @max_materialized_rows = nil
    end

    # Called only after the shared decoder has charged the complete mark-grid
    # metadata against its input budget.
    def reserve_marks! : Nil
      @marks = Array(Mark).new(@expected_mark_count)
      nil
    end

    def mark_count : Int32
      @marks.size.to_i32
    end

    def add_mark(dictionary : Array(Bytes), row_ids_start : UInt64, width : Int32, row_count : UInt64) : Nil
      payload_bytes = 0_u64
      dictionary.each do |key|
        payload_bytes = checked_add(payload_bytes, key.size.to_u64)
      end
      @marks << Mark.new(dictionary, row_ids_start, width, row_count, payload_bytes)
      nil
    end

    def complete!(budget : BinaryCodecBudget) : Nil
      unless @marks.size == @expected_mark_count
        raise CorruptPartError.new("Compact LowCardinality scan plan has an incomplete mark grid")
      end
      nodes = budget.node_count.to_u64
      elements = budget.element_count.to_u64
      node_room = nodes <= budget.limits.max_nodes.to_u64 ? budget.limits.max_nodes.to_u64 - nodes : 0_u64
      element_room = elements < budget.limits.max_elements.to_u64 ? budget.limits.max_elements.to_u64 - elements - 1_u64 : 0_u64
      node_rows = node_room // 2_u64
      @max_materialized_rows = node_rows < element_room ? node_rows : element_room
      @retained_workspace_bytes = calculate_retained_workspace_bytes
      nil
    end

    # The common storage decoder has already validated every ID, duplicate
    # key, and dictionary transition. This only follows the captured byte
    # spans and materializes keys referenced by this selected mark.
    def gather_mark(mark_index : Int32) : Array(String)
      mark = @marks[mark_index]
      max_rows = @max_materialized_rows || raise(CorruptPartError.new("Compact LowCardinality scan plan is incomplete"))
      if mark.row_count > max_rows
        raise CorruptPartError.new("LowCardinality selected mark exceeds its decoded row budget")
      end
      values = Array(String).new(mark.row_count.to_i)
      id_bytes = @index_stream.borrowed_slice(mark.row_ids_start, mark.row_count * mark.width.to_u64)
      resolved = Slice(String?).new(mark.dictionary.size) { nil.as(String?) }

      if mark.width == 1
        mark.row_count.times do |row|
          id = id_bytes[row.to_i].to_u64
          values << resolved_key(mark, id, resolved)
        end
      else
        byte_offset = 0
        mark.row_count.times do
          id = 0_u64
          mark.width.times do |byte_index|
            id |= id_bytes[byte_offset + byte_index].to_u64 << (byte_index * 8)
          end
          values << resolved_key(mark, id, resolved)
          byte_offset += mark.width
        end
      end
      values
    end

    # Charge selected row references, a direct-ID cache, and the maximum
    # strings this mark can reference. The retained plan owns the backing lane
    # and key slices; copied String storage belongs to this materialized mark.
    def materialized_mark_workspace_bytes(mark_index : Int32) : UInt64
      mark = @marks[mark_index]
      bytes = checked_add(
        instance_sizeof(Array(String)).to_u64,
        checked_multiply(mark.row_count, sizeof(Pointer(String)).to_u64),
      )
      bytes = checked_add(bytes, sizeof(Slice(String?)).to_u64)
      bytes = checked_add(bytes,
        checked_multiply(mark.dictionary.size.to_u64, sizeof(Pointer(String?)).to_u64))

      materialized_key_count = mark.row_count < mark.dictionary.size.to_u64 ? mark.row_count : mark.dictionary.size.to_u64
      bytes = checked_add(bytes,
        checked_multiply(materialized_key_count,
          (instance_sizeof(String) + 1).to_u64))
      checked_add(bytes, mark.dictionary_payload_bytes)
    end

    # Logical retained owner census. Key payloads remain in the detached
    # BinaryBulkStream; each dictionary entry is only a borrowed Slice header.
    def retained_workspace_bytes : UInt64
      @retained_workspace_bytes || raise(CorruptPartError.new("Compact LowCardinality scan plan is incomplete"))
    end

    private def calculate_retained_workspace_bytes : UInt64
      bytes = instance_sizeof(BinaryLowCardinalityStringScanPlan).to_u64
      bytes = checked_add(bytes, instance_sizeof(Array(Mark)).to_u64)
      bytes = checked_add(bytes, checked_multiply(@marks.size.to_u64, sizeof(Mark).to_u64))
      bytes = checked_add(bytes, instance_sizeof(BinaryBulkStream).to_u64)
      bytes = checked_add(bytes, @index_stream.byte_size.to_u64)
      bytes = checked_add(bytes,
        checked_multiply(@index_stream.offset_count.to_u64, sizeof(UInt64).to_u64))
      @marks.each do |mark|
        bytes = checked_add(bytes, instance_sizeof(Array(Bytes)).to_u64)
        bytes = checked_add(bytes,
          checked_multiply(mark.dictionary.size.to_u64, sizeof(Bytes).to_u64))
      end
      bytes
    end

    private def resolved_key(mark : Mark, id : UInt64, resolved : Slice(String?)) : String
      if id >= mark.dictionary.size.to_u64
        raise CorruptPartError.new("LowCardinality selected index is outside its validated dictionary")
      end
      index = id.to_i
      if value = resolved[index]
        return value
      end
      value = materialize_key(mark.dictionary[index])
      resolved[index] = value
      value
    end

    private def materialize_key(bytes : Bytes) : String
      # The borrowed bytes remain owned by @index_stream. Public mark values
      # need independent String storage, so this is the single copy per key
      # actually referenced by the selected mark.
      String.new(bytes)
    end

    private def checked_add(left : UInt64, right : UInt64) : UInt64
      raise CorruptPartError.new("Compact LowCardinality scan plan workspace overflows") if right > UInt64::MAX - left
      left + right
    end

    private def checked_multiply(left : UInt64, right : UInt64) : UInt64
      raise CorruptPartError.new("Compact LowCardinality scan plan workspace overflows") if left > 0_u64 && right > UInt64::MAX // left
      left * right
    end
  end
end
