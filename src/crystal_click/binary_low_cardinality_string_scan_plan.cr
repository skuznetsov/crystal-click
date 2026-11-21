module CrystalClick
  # Scan-local owner for the exact Compact root LowCardinality(String)
  # profile. It retains validated per-mark dictionaries and the immutable
  # packed index lane; row values are gathered as references only when their
  # mark is materialized.
  class BinaryLowCardinalityStringScanPlan
    struct Mark
      getter dictionary : Array(String)
      getter row_ids_start : UInt64
      getter width : Int32
      getter row_count : UInt64

      def initialize(@dictionary : Array(String), @row_ids_start : UInt64, @width : Int32, @row_count : UInt64)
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

    def add_mark(dictionary : Array(String), row_ids_start : UInt64, width : Int32, row_count : UInt64) : Nil
      @marks << Mark.new(dictionary, row_ids_start, width, row_count)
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

    # The common storage decoder has already validated every ID and every
    # dictionary transition. This only follows the captured byte spans and
    # gathers references into the corresponding immutable key arrays.
    def gather_mark(mark_index : Int32) : Array(String)
      mark = @marks[mark_index]
      max_rows = @max_materialized_rows || raise(CorruptPartError.new("Compact LowCardinality scan plan is incomplete"))
      if mark.row_count > max_rows
        raise CorruptPartError.new("LowCardinality selected mark exceeds its decoded row budget")
      end
      values = Array(String).new(mark.row_count.to_i)
      byte_offset = mark.row_ids_start
      mark.row_count.times do
        id = 0_u64
        mark.width.times do |byte_index|
          id |= @index_stream.byte_at((byte_offset + byte_index.to_u64).to_i).to_u64 << (byte_index * 8)
        end
        values << mark.dictionary[id.to_i]
        byte_offset += mark.width.to_u64
      end
      values
    end

    # The selected-mark output owns only an Array(String) reference buffer;
    # key strings remain in this scan plan and are shared by every row hit.
    def materialized_mark_workspace_bytes(mark_index : Int32) : UInt64
      mark = @marks[mark_index]
      checked_add(
        instance_sizeof(Array(String)).to_u64,
        checked_multiply(mark.row_count, sizeof(Pointer(String)).to_u64),
      )
    end

    # Logical retained owner census. Key payloads are detached String owners;
    # the index stream is already detached by BinaryBulkStream.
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
        bytes = checked_add(bytes, instance_sizeof(Array(String)).to_u64)
        bytes = checked_add(bytes,
          checked_multiply(mark.dictionary.size.to_u64, sizeof(Pointer(String)).to_u64))
        mark.dictionary.each do |key|
          bytes = checked_add(bytes, instance_sizeof(String).to_u64)
          bytes = checked_add(bytes, key.bytesize.to_u64 + 1_u64)
        end
      end
      bytes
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
