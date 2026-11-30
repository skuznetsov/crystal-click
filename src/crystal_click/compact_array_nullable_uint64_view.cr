module CrystalClick
  # Immutable row view over one exact Array(Nullable(UInt64)) mark. Copying a
  # view or row keeps the mark, authenticated lane owner, and any lazy legacy
  # cache alive independently of the callback batch.
  struct CompactArrayNullableUInt64View
    # Immutable values for one selected row. Iteration decodes each UInt64 from
    # its little-endian byte range and never exposes the borrowed lane itself.
    struct Row
      @owner : CompactArrayNullableUInt64Mark
      @first_element_index : UInt32
      @element_count : UInt32

      def initialize(
        @owner : CompactArrayNullableUInt64Mark,
        @first_element_index : UInt32,
        @element_count : UInt32,
      )
      end

      def size : Int32
        @element_count.to_i32
      end

      def [](index : Int) : UInt64?
        unless index >= 0 && index < @element_count
          raise IndexError.new("Compact Array(Nullable(UInt64)) row index is outside its view")
        end
        @owner.value_at(@first_element_index + index.to_u32)
      end

      def each(&block : UInt64? ->) : self
        @element_count.to_i32.times do |index|
          yield @owner.value_at(@first_element_index + index.to_u32)
        end
        self
      end

      def to_a : Array(UInt64?)
        values = Array(UInt64?).new(@element_count.to_i32)
        each { |value| values << value }
        values
      end
    end

    @owner : CompactArrayNullableUInt64Mark
    @first_row_index : Int32
    @row_count : Int32

    def initialize(
      @owner : CompactArrayNullableUInt64Mark,
      @first_row_index : Int32,
      @row_count : Int32,
    )
    end

    def size : Int32
      @row_count
    end

    def [](index : Int) : Row
      unless index >= 0 && index < @row_count
        raise IndexError.new("Compact Array(Nullable(UInt64)) row index is outside its view")
      end
      row_index = @first_row_index + index
      offsets = @owner.row_offsets
      first = offsets[row_index]
      limit = offsets[row_index + 1]
      Row.new(@owner, first, limit - first)
    end

    def each(&block : Row ->) : self
      @row_count.times do |row_index|
        yield self.[](row_index)
      end
      self
    end

    # :nodoc:
    # Exact legacy mutable rows are shared by mark and by both legacy batch
    # accessors; obtaining this slice is the sole materialization boundary.
    def legacy_rows_slice : Slice(Array(UInt64?))
      @owner.legacy_rows_slice(@first_row_index, @row_count)
    end
  end
end
