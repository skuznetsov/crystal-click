module CrystalClick
  # Read-only typed projection into a validated CompactColumnarMark. Views
  # carry an occurrence span, so tuple children share their parent's rows and
  # Array children address the exact flattened elements for one selected row.
  struct CompactColumnarView
    @mark : CompactColumnarMark
    @node_index : Int32
    @first_occurrence : Int32

    getter count : Int32

    protected def initialize(
      @mark : CompactColumnarMark,
      @node_index : Int32,
      @first_occurrence : Int32,
      @count : Int32,
    )
      @mark.view_validate_span!(@node_index, @first_occurrence, @count)
    end

    def kind : CompactColumnarNodeKind
      @mark.view_kind(@node_index)
    end

    # Returns the flattened child-occurrence interval for this Array row. The
    # endpoint is exclusive, including the zero-length Array case.
    def array_range(index : Int) : Range(Int32, Int32)
      occurrence = occurrence_at(index)
      @mark.view_array_range(@node_index, occurrence)
    end

    # A borrowed view of the Array elements for one row. It retains the same
    # mark owner and performs no element or String materialization.
    def array_values(index : Int) : CompactColumnarView
      range = array_range(index)
      CompactColumnarView.new(
        @mark,
        @mark.view_array_child(@node_index),
        range.begin,
        range.end - range.begin,
      )
    end

    # Tuple field views preserve the same occurrence span as the Tuple view.
    def tuple_child(field_index : Int) : CompactColumnarView
      child_index = @mark.view_child_node(@node_index, field_index)
      CompactColumnarView.new(@mark, child_index, @first_occurrence, @count)
    end

    def nullable_null?(index : Int) : Bool
      @mark.view_nullable_null?(@node_index, occurrence_at(index))
    end

    # The child of a NULL Nullable is absent in RowBinary even though its
    # normalized physical lane was still validated. Non-NULL returns a
    # one-occurrence child view.
    def nullable_child(index : Int) : CompactColumnarView?
      occurrence = occurrence_at(index)
      return nil if @mark.view_nullable_null?(@node_index, occurrence)

      CompactColumnarView.new(
        @mark,
        @mark.view_nullable_child(@node_index),
        occurrence,
        1_i32,
      )
    end

    # Numeric bytes are the raw little-endian lane bytes; String bytes are the
    # corresponding validated payload slice. Both are read-only borrowed
    # slices whose owner remains reachable through this view.
    def leaf_bytes(index : Int) : Bytes
      @mark.view_leaf_bytes(@node_index, occurrence_at(index))
    end

    private def occurrence_at(index : Int) : Int32
      unless index >= 0 && index < @count
        raise IndexError.new("Compact columnar view index is outside its occurrence span")
      end
      @first_occurrence + index.to_i32
    end
  end
end
