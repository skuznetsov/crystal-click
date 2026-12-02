module CrystalClick
  # The projection key and the parent's row order are independent. Bind the
  # offset lane to both before the existing writers start staging any files.
  private module OfflineProjectionParentOffsets
    extend self

    STORED_COLUMN = "_parent_part_offset"

    def validate!(
      projection : WidePartProjection | CompactPartProjection,
      output : WidePartTransformOutput | CompactPartTransformOutput,
      key_name : String,
      parent_primary_key : String,
      parent_rows_per_mark : Int32,
    ) : Nil
      child_columns = projection.columns
      offset_column = child_columns.first?
      unless child_columns.size == 1 && offset_column && offset_column.transform_uint64_column?(STORED_COLUMN)
        raise UnsupportedFormatError.new("transform parent-offset projection child schema is not exact")
      end

      parent_column = unless key_name == parent_primary_key
        output.columns.find { |column| column.transform_uint64_column?(key_name) } ||
        raise UnsupportedFormatError.new("transform parent projection key must be a plain UInt64 BinaryBulk column")
      end

      # The catalog has matched both row counts and the projection constructor
      # bounded them by WidePart::MAX_ROWS. Unique in-range offsets on equal
      # row counts cover the entire parent, including ties in the child key.
      row_count = projection.row_count
      seen = Array(UInt64).new(((row_count + 63_u64) // 64_u64).to_i, 0_u64)
      child_rows_per_mark = projection.rows_per_mark
      row_count.to_i.times do |child_row|
        offset = offset_column.transform_uint64_value_at(child_row.to_u64, row_count, child_rows_per_mark) ||
                 raise(UnsupportedFormatError.new("transform projection offset must be a row-aligned UInt64 BinaryBulk column"))
        if offset >= row_count
          raise UnsupportedFormatError.new("transform projection offset is outside the parent row range")
        end

        word = (offset // 64_u64).to_i
        bit = 1_u64 << (offset % 64_u64).to_i
        if (seen[word] & bit) != 0_u64
          raise UnsupportedFormatError.new("transform projection offset repeats a parent row")
        end
        seen[word] |= bit

        parent_key = if parent_column
                       parent_column.transform_uint64_value_at(offset, row_count, parent_rows_per_mark)
                     else
                       output.transform_key_at(offset.to_i)
                     end
        unless parent_key == projection.transform_key_at(child_row)
          raise UnsupportedFormatError.new("transform projection offset key does not match the parent key at that row")
        end
      end
    end

    # Read a scalar from the column owner's retained, immutable mark grid.
    def value_at(granules : Array(Array(BinaryValue)), row : UInt64, row_count : UInt64, rows_per_mark : Int32) : UInt64?
      return nil if row >= row_count || rows_per_mark <= 0

      mark_rows = rows_per_mark.to_u64
      mark_count = (row_count - 1_u64) // mark_rows + 1_u64
      return nil unless granules.size.to_u64 == mark_count

      mark = row // mark_rows
      mark_start = mark * mark_rows
      expected_rows = Math.min(row_count - mark_start, mark_rows)
      granule = granules[mark.to_i]?
      return nil unless granule && granule.size.to_u64 == expected_rows

      value = granule[(row - mark_start).to_i]
      return nil unless value.type.tag == BinaryDataType::TAG_UINT64
      value.as_uint64
    end
  end
end
