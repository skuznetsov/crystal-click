module CrystalClick
  # Copies selected Wide or Compact typed part batches into owned SDK batches.
  #
  # The caller supplies immutable, quiescent parts. A scan follows the part
  # order selected by TypedPartTable and preserves physical mark coordinates.
  # Supported declarations are exact UInt64, String, Nullable(UInt64),
  # Nullable(String), Array(UInt64), and Array(String). Other declarations are
  # rejected before scanning. The physical reader can further narrow this list.
  # For example Compact admits UInt64, String and Nullable(UInt64) in the
  # qualified profile. No implicit conversion or pruning is performed.
  # The reader's SizeChecked status validates selected file sizes, not the
  # complete file hashes in checksums.txt. The underlying reader validates
  # compressed framing but does not verify the frame checksum.
  class PartSource < BatchSource
    DEFAULT_BATCH_ROWS = WidePartTable::DEFAULT_BATCH_ROWS

    @schema : Schema

    # Bind an already opened typed table to a single-pass source. The batch
    # limit is measured in rows and may split a physical mark.
    def initialize(@table : TypedPartTable, @batch_rows : Int32 = DEFAULT_BATCH_ROWS)
      PartSource.validate_batch_rows!(@batch_rows)
      types = @table.column_types
      names = @table.columns
      unless types.size == names.size && types.map(&.[0]) == names
        raise CorruptPartError.new("typed part column roster differs from the selected columns")
      end
      @schema = PartSource.schema_for(types)
    end

    # Return the exact selected fields in reader order.
    def schema : Schema?
      @schema
    end

    # Return the underlying reader's evidence level. SizeChecked does not
    # certify the complete contents of each selected file.
    def checksum_verification : ChecksumVerification
      @table.checksum_verification
    end

    # Build a schema only for the explicitly qualified physical declarations.
    # The returned schema preserves the caller's selected column order.
    def self.schema_for(types : Array({String, String})) : Schema
      raise BoundsError.new("no columns selected") if types.empty?
      fields = types.map do |name, declaration|
        type = case declaration
               when "UInt64"           then ColumnType::UInt64
               when "String"           then ColumnType::String
               when "Nullable(UInt64)" then ColumnType::NullableUInt64
               when "Nullable(String)" then ColumnType::NullableString
               when "Array(UInt64)"    then ColumnType::ArrayUInt64
               when "Array(String)"    then ColumnType::ArrayString
               else
                 raise UnsupportedFormatError.new("unsupported storage batch type #{declaration.inspect}")
               end
        Field.new(String.new(name.to_slice), type)
      end
      unless fields.map(&.name).uniq.size == fields.size
        raise UnsupportedFormatError.new("duplicate storage batch column")
      end
      Schema.new(fields)
    end

    # Check the same bounds as the underlying typed readers.
    def self.validate_batch_rows!(rows : Int32) : Nil
      if rows <= 0 || rows > WidePartTable::MAX_BATCH_ROWS
        raise BoundsError.new("storage batch row count is out of range")
      end
    end

    # Copy a borrowed reader callback into a detached batch. Array lengths are
    # converted into cumulative ends by Column's array factories. String bytes
    # are copied explicitly because reader-owned storage may be reused.
    def self.convert(view : WidePartTableBatch) : Batch
      names = view.column_names
      raise CorruptPartError.new("empty storage batch column roster") if names.empty?
      unless names.uniq.size == names.size
        raise CorruptPartError.new("duplicate storage batch column")
      end
      expected = view.row_count || raise(CorruptPartError.new("storage batch row count is unavailable"))
      if expected == 0 || expected > Int32::MAX.to_u64
        raise CorruptPartError.new("storage batch row count is out of range")
      end

      columns = names.map do |name|
        owned_name = String.new(name.to_slice)
        column = case declaration = view.column_type_for(name)
                 when "UInt64"
                   Column.uint64(owned_name, view.values_for(name, UInt64).to_a)
                 when "String"
                   Column.string(owned_name, view.strings_for(name).to_a.map { |value| String.new(value.to_slice) })
                 when "Nullable(UInt64)"
                   Column.nullable_uint64(owned_name, view.nullable_values_for(name, UInt64).to_a)
                 when "Nullable(String)"
                   values = view.nullable_strings_for(name).to_a.map do |value|
                     value.try { |string| String.new(string.to_slice) }
                   end
                   Column.nullable_string(owned_name, values)
                 when "Array(UInt64)"
                   Column.array_uint64(owned_name, view.array_uint64s_for(name).to_a.map(&.dup))
                 when "Array(String)"
                   rows = view.array_strings_for(name).to_a.map do |row|
                     row.map { |value| String.new(value.to_slice) }
                   end
                   Column.array_string(owned_name, rows)
                 else
                   raise UnsupportedFormatError.new("unsupported storage batch type #{declaration.inspect}")
                 end
        unless column.row_count.to_u64 == expected
          raise CorruptPartError.new("storage batch column row count differs")
        end
        column
      end
      Batch.new(columns)
    end

    # Preserve all coordinates of the reader's borrowed callback. Offsets are
    # row offsets, except for the optional byte offset, which is unavailable
    # from this reader.
    def self.position(view : WidePartTableBatch) : BatchPosition
      BatchPosition.new(
        view.source_row_offset,
        view.part_index,
        String.new(view.part_name.to_slice),
        String.new(view.part_path.to_slice),
        view.mark_index,
        view.mark_row_offset,
        view.part_row_offset,
      )
    end

    protected def produce(& : Batch, BatchPosition -> Nil) : Nil
      offset = 0_u64
      @table.scan_typed(@batch_rows) do |view|
        unless view.source_row_offset == offset
          raise CorruptPartError.new("typed part source row offset is discontinuous")
        end
        batch = PartSource.convert(view)
        unless batch.schema == @schema
          raise CorruptPartError.new("typed part source schema changed")
        end
        count = batch.row_count.to_u64
        raise CorruptPartError.new("typed part source row offset overflows") if count > UInt64::MAX - offset
        yield batch, PartSource.position(view)
        offset += count
      end
      unless offset == @table.total_row_count
        raise CorruptPartError.new("typed part source row count differs")
      end
      nil
    end
  end

  # Adapt an offline catalog table after the caller has ensured that its DDL,
  # candidate directories, and files remain quiescent for the entire scan.
  # OfflineTable resolves covering parts and validates selected DDL against
  # physical metadata. It cannot establish ClickHouse server Active state or
  # prevent concurrent publication. The explicit guarantee is required.
  # Selected file size checks follow the typed reader's policy and do not
  # establish complete file hash verification.
  class OfflineSource < BatchSource
    @columns : Array(String)
    @schema : Schema

    # Select exact non-alias DDL columns. The caller must guarantee quiescence
    # of the catalog and physical parts until consumption finishes.
    def initialize(
      @table : OfflineTable,
      columns : Array(String),
      @batch_rows : Int32 = PartSource::DEFAULT_BATCH_ROWS,
      *,
      quiescent : Bool,
    )
      unless quiescent
        raise UnsupportedFormatError.new("offline batch scans require a quiescent catalog and parts")
      end
      PartSource.validate_batch_rows!(@batch_rows)
      @columns = columns.map { |name| String.new(name.to_slice) }
      ddl = @table.columns
      selected_types = @columns.map do |name|
        matches = ddl.select { |column| column.name == name }
        unless matches.size == 1
          raise UnsupportedFormatError.new("offline batch source requires one exact declared column #{name.inspect}")
        end
        column = matches.first
        if column.alias_column
          raise UnsupportedFormatError.new("offline batch source cannot read ALIAS column #{name.inspect}")
        end
        {name, column.type}
      end
      @schema = PartSource.schema_for(selected_types)
      # Validate the engine, candidate identities and unsupported scan features
      # even for an empty catalog. The scan resolves them again at consumption.
      @table.resolved_scan_parts
    end

    # Return the selected DDL fields in caller order.
    def schema : Schema?
      @schema
    end

    protected def produce(& : Batch, BatchPosition -> Nil) : Nil
      offset = 0_u64
      @table.scan_typed(@columns, @batch_rows) do |view|
        unless view.source_row_offset == offset
          raise CorruptPartError.new("offline source row offset is discontinuous")
        end
        batch = PartSource.convert(view)
        unless batch.schema == @schema
          raise CorruptPartError.new("offline source schema differs from selected DDL")
        end
        count = batch.row_count.to_u64
        raise CorruptPartError.new("offline source row offset overflows") if count > UInt64::MAX - offset
        yield batch, PartSource.position(view)
        offset += count
      end
      nil
    end
  end
end
