require "set"

module CrystalClick
  # :nodoc:
  # The embedded table holds a shared filesystem lock throughout a scan.
  # Refuse adapter writes to a table being scanned in this process, including
  # through a separately opened handle. This prevents a transfer callback from
  # trying to upgrade its own lock. Other cooperating processes still use the
  # table's filesystem locks.
  module EmbeddedBatchAccess
    @@mutex = Mutex.new
    @@readers = Hash(String, Int32).new(0)
    @@writers = Set(String).new

    # Run a scan while registering its table identity.
    def self.read(identity : String, &block : -> T) : T forall T
      @@mutex.synchronize do
        raise ArgumentError.new("embedded table adapter write is active") if @@writers.includes?(identity)
        @@readers[identity] += 1
      end
      begin
        yield
      ensure
        @@mutex.synchronize do
          count = @@readers[identity] - 1
          if count == 0
            @@readers.delete(identity)
          else
            @@readers[identity] = count
          end
        end
      end
    end

    # Run a write only when no adapter holds this table.
    def self.write(identity : String, &block : -> T) : T forall T
      @@mutex.synchronize do
        if @@readers[identity] > 0 || @@writers.includes?(identity)
          raise ArgumentError.new("embedded table adapter is already reading or writing this table")
        end
        @@readers.delete(identity)
        @@writers.add(identity)
      end
      begin
        yield
      ensure
        @@mutex.synchronize { @@writers.delete(identity) }
      end
    end
  end

  # Use `require "crystal-click/storage"` for the full table implementation.
  # Create a fresh table with `.create(root, "pk", "value")` or use `.open(root)`
  # to reopen a committed inventory. The SDK reference covers its batch adapters.
  class EmbeddedMergeTreeTable
    # Canonical local filesystem identity for coordinating batch adapters.
    # Re-resolve on construction so separate handles and ancestor symlinks agree.
    def embedded_batch_identity : String
      File.realpath(@root)
    end
  end

  # :nodoc:
  # The batch schema is UInt64 followed by String, or by the declared scalar
  # JSON paths in manifest order. JSON paths are exposed as separate fields
  # named "<value>.<path>". No JSON text parsing or type coercion is performed.
  module EmbeddedBatchSchema
    # Check the declared physical file hashes for one immutable part. The
    # ordinary Wide scan checks sizes by default. Mapping one bounded file at
    # a time adds content verification without retaining whole-part buffers.
    def self.verify_part!(path : String) : Nil
      checksums = PartChecksums.open(path)
      checksums.entries.each do |name, entry|
        checksums.validate_selected_entries(path, name)
        if entry.physical_size > WidePart::MAX_DATA_FILE_BYTES.to_u64
          raise BoundsError.new("embedded part file exceeds the verification limit")
        end
        if entry.physical_size == 0
          raise CorruptPartError.new("embedded empty file hash differs") unless entry.file_hash == {0_u64, 0_u64}
        else
          MMapDataSource.with_file(File.join(path, name), entry.physical_size.to_i64, WidePart::MAX_DATA_FILE_BYTES) do |bytes|
            unless CityHashV1.file_hash(bytes) == entry.file_hash
              raise CorruptPartError.new("embedded part file hash differs")
            end
          end
        end
      end
      nil
    end

    # Describe the exact ordered fields exposed by this table.
    def self.fields(table : EmbeddedMergeTreeTable) : Array(Field)
      fields = [Field.new(table.key_name, ColumnType::UInt64)]
      paths = table.json_paths
      if paths.empty?
        fields << Field.new(table.value_name, ColumnType::String)
      else
        paths.each do |name, type|
          fields << Field.new("#{table.value_name}.#{name}", ColumnType.parse(type))
        end
      end
      fields
    end

    # Copy the callback-scoped Wide slices into owned columns.
    def self.copy_column(view : WidePartTableBatch, field : Field) : Column
      name = field.name
      case field.type
      when ColumnType::String
        Column.string(name, view.strings_for(name).to_a.map { |value| String.new(value.to_slice) })
      when ColumnType::UInt8
        Column.uint8(name, view.values_for(name, UInt8))
      when ColumnType::UInt16
        Column.uint16(name, view.values_for(name, UInt16).to_a)
      when ColumnType::UInt32
        Column.uint32(name, view.values_for(name, UInt32).to_a)
      when ColumnType::UInt64
        Column.uint64(name, view.values_for(name, UInt64).to_a)
      when ColumnType::Int8
        Column.int8(name, view.values_for(name, Int8).to_a)
      when ColumnType::Int16
        Column.int16(name, view.values_for(name, Int16).to_a)
      when ColumnType::Int32
        Column.int32(name, view.values_for(name, Int32).to_a)
      when ColumnType::Int64
        Column.int64(name, view.values_for(name, Int64).to_a)
      when ColumnType::Float32
        Column.float32(name, view.values_for(name, Float32).to_a)
      when ColumnType::Float64
        Column.float64(name, view.values_for(name, Float64).to_a)
      else
        raise UnsupportedFormatError.new("unsupported embedded batch field #{field.type_name}")
      end
    end

    # Convert one exact scalar field to a declared JSON path column.
    def self.path_column(batch : Batch, ordinal : Int32, path : String, type : String) : WidePartWriter::JSONTypedPathColumn
      column = batch[ordinal]
      case type
      when "String"
        values = Array(String).new(batch.row_count) { |i| column[i].as(String) }
        WidePartWriter::JSONTypedPathColumn.new(path, type, values)
      when "UInt8"
        values = Array(UInt8).new(batch.row_count) { |i| column[i].as(UInt8) }
        WidePartWriter::JSONTypedPathColumn.new(path, type, values)
      when "UInt16"
        values = Array(UInt16).new(batch.row_count) { |i| column[i].as(UInt16) }
        WidePartWriter::JSONTypedPathColumn.new(path, type, values)
      when "UInt32"
        values = Array(UInt32).new(batch.row_count) { |i| column[i].as(UInt32) }
        WidePartWriter::JSONTypedPathColumn.new(path, type, values)
      when "UInt64"
        values = Array(UInt64).new(batch.row_count) { |i| column[i].as(UInt64) }
        WidePartWriter::JSONTypedPathColumn.new(path, type, values)
      when "Int8"
        values = Array(Int8).new(batch.row_count) { |i| column[i].as(Int8) }
        WidePartWriter::JSONTypedPathColumn.new(path, type, values)
      when "Int16"
        values = Array(Int16).new(batch.row_count) { |i| column[i].as(Int16) }
        WidePartWriter::JSONTypedPathColumn.new(path, type, values)
      when "Int32"
        values = Array(Int32).new(batch.row_count) { |i| column[i].as(Int32) }
        WidePartWriter::JSONTypedPathColumn.new(path, type, values)
      when "Int64"
        values = Array(Int64).new(batch.row_count) { |i| column[i].as(Int64) }
        WidePartWriter::JSONTypedPathColumn.new(path, type, values)
      when "Float32"
        values = Array(Float32).new(batch.row_count) { |i| column[i].as(Float32) }
        WidePartWriter::JSONTypedPathColumn.new(path, type, values)
      when "Float64"
        values = Array(Float64).new(batch.row_count) { |i| column[i].as(Float64) }
        WidePartWriter::JSONTypedPathColumn.new(path, type, values)
      else
        raise UnsupportedFormatError.new("unsupported embedded batch field #{type}")
      end
    end
  end

  # A single-pass scan of the currently committed parts. Each delivered batch
  # owns its values. Positions refer to the inventory observed under the shared
  # lock. Callbacks run while that lock is held and must not write to this table.
  # A same-table EmbeddedSink is refused while the scan is active. Before
  # yielding the first rows of each part, the source checks its declared
  # physical file hashes. Treat part paths as provenance after the scan
  # releases its lock. Concurrent maintenance may reclaim those files.
  class EmbeddedSource < BatchSource
    @schema : Schema
    @identity : String

    # Create a single-pass source with a bounded callback size.
    def initialize(@table : EmbeddedMergeTreeTable, @batch_rows : Int32 = WidePartTable::DEFAULT_BATCH_ROWS)
      PartSource.validate_batch_rows!(@batch_rows)
      @schema = Schema.new(EmbeddedBatchSchema.fields(@table))
      @identity = @table.embedded_batch_identity
    end

    # Return the table's exact ordered batch schema.
    def schema : Schema?
      @schema
    end

    protected def produce(& : Batch, BatchPosition -> Nil) : Nil
      fields = EmbeddedBatchSchema.fields(@table)
      names = fields.map(&.name)
      offset = 0_u64
      verified_part = nil.as(Int32?)
      EmbeddedBatchAccess.read(@identity) do
        @table.scan_typed(names, batch_rows: @batch_rows) do |view|
          if verified_part != view.part_index
            EmbeddedBatchSchema.verify_part!(view.part_path)
            verified_part = view.part_index
          end
          raise CorruptPartError.new("embedded source row offset is discontinuous") unless view.source_row_offset == offset
          batch = Batch.new(fields.map { |field| EmbeddedBatchSchema.copy_column(view, field) })
          expected = view.row_count || raise(CorruptPartError.new("embedded source row count is unavailable"))
          raise CorruptPartError.new("embedded source row count differs") unless expected == batch.row_count
          raise CorruptPartError.new("embedded source row offset overflows") if expected > UInt64::MAX - offset
          yield batch, PartSource.position(view)
          offset += expected
        end
      end
      nil
    end
  end

  # Publish each nonempty batch as one sorted part. Validation failures are
  # rejected before insertion. Once insertion begins, an exception is Unknown
  # because the commit marker may already exist. Reconcile against the table
  # before retrying an Unknown receipt. No retry or cross-batch atomicity is
  # provided. Keys must be nondecreasing within each batch.
  class EmbeddedSink < BatchSink
    @schema : Schema
    @identity : String

    # Create a sink with the requested physical mark size.
    def initialize(@table : EmbeddedMergeTreeTable, @rows_per_mark : Int32 = 8192)
      unless 0 < @rows_per_mark <= WidePartWriter::MAX_ROWS_PER_MARK
        raise ArgumentError.new("rows_per_mark is outside the writer limit")
      end
      @schema = Schema.new(EmbeddedBatchSchema.fields(@table))
      @identity = @table.embedded_batch_identity
    end

    # Return the table's exact ordered batch schema.
    def schema : Schema?
      @schema
    end

    # Publish one batch or return a rejection or uncertain outcome.
    def accept(batch : Batch) : BatchReceipt
      attempted = false
      begin
        raise ArgumentError.new("embedded batch schema differs") unless batch.schema == @schema
        raise ArgumentError.new("embedded batch must be nonempty") if batch.row_count == 0
        raise ArgumentError.new("embedded batch exceeds the writer row limit") if batch.row_count.to_u64 > WidePart::MAX_ROWS
        keys = Array(UInt64).new(batch.row_count) { |i| batch[0][i].as(UInt64) }
        keys.each_cons_pair do |left, right|
          raise ArgumentError.new("primary keys must be nondecreasing") if left > right
        end
        paths = @table.json_paths
        if paths.empty?
          values = Array(String).new(batch.row_count) { |i| batch[1][i].as(String) }
          name = EmbeddedBatchAccess.write(@identity) do
            attempted = true
            @table.insert(keys.to_unsafe.to_slice(keys.size), values.to_unsafe.to_slice(values.size), @rows_per_mark)
          end
        else
          columns = paths.map_with_index do |(path, type), index|
            EmbeddedBatchSchema.path_column(batch, index + 1, path, type)
          end
          name = EmbeddedBatchAccess.write(@identity) do
            attempted = true
            @table.insert_json(keys.to_unsafe.to_slice(keys.size), columns, @rows_per_mark)
          end
        end
        BatchReceipt.new(BatchStatus::Published, name)
      rescue ex
        BatchReceipt.new(attempted ? BatchStatus::Unknown : BatchStatus::Rejected, nil, ex)
      end
    end
  end
end
