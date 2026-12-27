module CrystalClick
  # Caller-materialized, non-nested projection part input. This value records
  # physical rows only; it makes no claim about a SQL SELECT or freshness.
  class WidePartProjection
    getter rows_per_mark : Int32
    getter compress_marks : Bool
    getter compress_primary_key : Bool

    @name : String
    @key_name : String
    @keys : Array(UInt64)
    @columns : Array(WidePartColumn)
    @count_total : UInt128?
    @aggregate_columns : Array(WidePartProjectionAggregate)
    @schema_binding : WidePartSchemaBinding?
    @additional_key_names : Array(String)
    @additional_key_columns : Array(Array(UInt64))

    private def initialize(
      @name : String,
      @key_name : String,
      @keys : Array(UInt64),
      @columns : Array(WidePartColumn),
      @rows_per_mark : Int32,
      @count_total : UInt128? = nil,
      @schema_binding : WidePartSchemaBinding? = nil,
      @aggregate_columns : Array(WidePartProjectionAggregate) = [] of WidePartProjectionAggregate,
      @additional_key_names : Array(String) = [] of String,
      @additional_key_columns : Array(Array(UInt64)) = [] of Array(UInt64),
      @compress_marks : Bool = false,
      @compress_primary_key : Bool = false,
    )
    end

    # Retains an independent key snapshot and the typed value-column owners.
    # WidePartColumn itself is immutable and already retains its input values.
    def self.precomputed(
      name : String,
      key_name : String,
      keys : Slice(UInt64),
      columns : Array(WidePartColumn),
      rows_per_mark : Int32 = 8192,
    ) : WidePartProjection
      validate_projection_name!(name)
      validate_column_name!(key_name)
      unless rows_per_mark > 0 && rows_per_mark <= WidePartWriter::MAX_ROWS_PER_MARK
        raise ArgumentError.new("projection rows_per_mark is outside the admitted range")
      end
      if keys.empty? || keys.size.to_u64 > WidePart::MAX_ROWS
        raise ArgumentError.new("a projection requires a bounded nonempty UInt64 key stream")
      end
      if columns.empty?
        raise ArgumentError.new("a projection requires at least one typed value column")
      end
      if columns.size + 1 > WidePart::MAX_METADATA_COLUMNS
        raise UnsupportedFormatError.new("projection column count is outside the metadata limit")
      end

      retained_keys = Array(UInt64).new(keys.size)
      keys.each { |key| retained_keys << key }
      new(
        String.new(name.to_slice), String.new(key_name.to_slice),
        retained_keys, columns.dup, rows_per_mark
      )
    end

    # Retains sorted distinct group keys and positive caller-computed counts
    # for the stock `count()` AggregateFunction projection column.
    def self.precomputed_count(
      name : String,
      key_name : String,
      keys : Slice(UInt64),
      counts : Slice(UInt64),
      *,
      rows_per_mark : Int32 = 8192,
      compress_marks : Bool = false,
      compress_primary_key : Bool = false,
    ) : WidePartProjection
      validate_projection_name!(name)
      validate_column_name!(key_name)
      unless rows_per_mark > 0 && rows_per_mark <= WidePartWriter::MAX_ROWS_PER_MARK
        raise ArgumentError.new("projection rows_per_mark is outside the admitted range")
      end
      if keys.empty? || keys.size.to_u64 > WidePart::MAX_ROWS
        raise ArgumentError.new("a count projection requires a bounded nonempty UInt64 key stream")
      end
      unless counts.size == keys.size
        raise ArgumentError.new("count projection keys and counts must have equal lengths")
      end

      count_aggregate = WidePartProjectionAggregate.count(counts)
      retained_keys = Array(UInt64).new(keys.size)
      keys.each_with_index do |key, index|
        if index > 0 && key <= retained_keys[index - 1]
          raise ArgumentError.new("count projection keys must be strictly increasing")
        end
        retained_keys << key
      end

      new(
        String.new(name.to_slice), String.new(key_name.to_slice),
        retained_keys, [] of WidePartColumn, rows_per_mark,
        count_aggregate.count_total, nil, [count_aggregate] of WidePartProjectionAggregate,
        compress_marks: compress_marks,
        compress_primary_key: compress_primary_key,
      )
    end

    # Retains strictly sorted distinct group keys and caller-computed states
    # for the corresponding Count, UInt64 Sum, Min, and Max aggregates.
    def self.precomputed_aggregate(
      name : String,
      key_name : String,
      keys : Slice(UInt64),
      aggregate_columns : Array(WidePartProjectionAggregate),
      *,
      rows_per_mark : Int32 = 8192,
      compress_marks : Bool = false,
      compress_primary_key : Bool = false,
    ) : WidePartProjection
      validate_projection_name!(name)
      validate_column_name!(key_name)
      unless rows_per_mark > 0 && rows_per_mark <= WidePartWriter::MAX_ROWS_PER_MARK
        raise ArgumentError.new("projection rows_per_mark is outside the admitted range")
      end
      if keys.empty? || keys.size.to_u64 > WidePart::MAX_ROWS
        raise ArgumentError.new("an aggregate projection requires a bounded nonempty UInt64 key stream")
      end
      retained_keys = Array(UInt64).new(keys.size)
      previous_key = 0_u64
      retained_aggregates, count_total = retain_aggregate_columns(aggregate_columns, keys.size)

      keys.each_with_index do |key, index|
        if index > 0 && key <= previous_key
          raise ArgumentError.new("aggregate projection keys must be strictly increasing")
        end
        retained_keys << key
        previous_key = key
      end

      new(
        String.new(name.to_slice), String.new(key_name.to_slice),
        retained_keys, [] of WidePartColumn, rows_per_mark,
        count_total, nil, retained_aggregates,
        compress_marks: compress_marks,
        compress_primary_key: compress_primary_key,
      )
    end

    # Retains two ordered group-key snapshots and caller-computed aggregate
    # states. The first key may repeat while the ordered pair remains distinct.
    def self.precomputed_aggregate(
      name : String,
      key_names : Tuple(String, String),
      keys : Tuple(Slice(UInt64), Slice(UInt64)),
      aggregate_columns : Array(WidePartProjectionAggregate),
      *,
      rows_per_mark : Int32 = 8192,
      compress_marks : Bool = false,
      compress_primary_key : Bool = false,
    ) : WidePartProjection
      validate_projection_name!(name)
      validate_column_name!(key_names[0])
      validate_column_name!(key_names[1])
      if key_names[0] == key_names[1]
        raise ArgumentError.new("aggregate projection key names must be distinct")
      end
      unless rows_per_mark > 0 && rows_per_mark <= WidePartWriter::MAX_ROWS_PER_MARK
        raise ArgumentError.new("projection rows_per_mark is outside the admitted range")
      end
      first_keys = keys[0]
      second_keys = keys[1]
      if first_keys.empty? || first_keys.size.to_u64 > WidePart::MAX_ROWS
        raise ArgumentError.new("a two-key aggregate projection requires a bounded nonempty UInt64 key stream")
      end
      unless second_keys.size == first_keys.size
        raise ArgumentError.new("two-key aggregate projection key columns must have equal lengths")
      end
      validate_compound_index_size!(first_keys.size, rows_per_mark)
      retained_aggregates, count_total = retain_aggregate_columns(aggregate_columns, first_keys.size)

      retained_first_keys = Array(UInt64).new(first_keys.size)
      retained_second_keys = Array(UInt64).new(second_keys.size)
      previous_first = 0_u64
      previous_second = 0_u64
      first_keys.each_with_index do |first, index|
        second = second_keys[index]
        if index > 0 && (first < previous_first || (first == previous_first && second <= previous_second))
          raise ArgumentError.new("aggregate projection key pairs must be strictly increasing lexicographically")
        end
        retained_first_keys << first
        retained_second_keys << second
        previous_first = first
        previous_second = second
      end

      new(
        String.new(name.to_slice), String.new(key_names[0].to_slice),
        retained_first_keys, [] of WidePartColumn, rows_per_mark,
        count_total, nil, retained_aggregates,
        [String.new(key_names[1].to_slice)] of String, [retained_second_keys] of Array(UInt64),
        compress_marks: compress_marks,
        compress_primary_key: compress_primary_key,
      )
    end

    # Retains ordered UInt64 group-key columns and caller-computed aggregate
    # states. The returned primary-index tuple follows key_names order.
    def self.precomputed_aggregate(
      name : String,
      key_names : Array(String),
      keys : Array(Slice(UInt64)),
      aggregate_columns : Array(WidePartProjectionAggregate),
      *,
      rows_per_mark : Int32 = 8192,
      compress_marks : Bool = false,
      compress_primary_key : Bool = false,
    ) : WidePartProjection
      validate_projection_name!(name)
      key_names.each { |key_name| validate_column_name!(key_name) }
      unless rows_per_mark > 0 && rows_per_mark <= WidePartWriter::MAX_ROWS_PER_MARK
        raise ArgumentError.new("projection rows_per_mark is outside the admitted range")
      end
      unless key_names.size > 0 && key_names.size == keys.size && !keys.empty?
        raise ArgumentError.new("aggregate projection key names and columns must share one nonempty roster")
      end
      if keys[0].empty? || keys[0].size.to_u64 > WidePart::MAX_ROWS
        raise ArgumentError.new("an aggregate projection requires a bounded nonempty UInt64 key stream")
      end

      retained_aggregates, count_total = retain_aggregate_columns(aggregate_columns, keys[0].size)
      retained_names, retained_key_columns = ProjectionUInt64Keys.snapshot(
        key_names,
        keys,
        rows_per_mark,
        retained_aggregates.size,
        WidePart::MAX_METADATA_COLUMNS,
        WidePartWriter::MAX_MARKS,
      )
      additional_names = Array(String).new(retained_names.size - 1) do |index|
        retained_names[index + 1]
      end
      additional_keys = Array(Array(UInt64)).new(retained_key_columns.size - 1) do |index|
        retained_key_columns[index + 1]
      end

      new(
        String.new(name.to_slice), retained_names[0], retained_key_columns[0],
        [] of WidePartColumn, rows_per_mark, count_total, nil, retained_aggregates,
        additional_names, additional_keys,
        compress_marks: compress_marks,
        compress_primary_key: compress_primary_key,
      )
    end

    # Public accessors return detached containers and strings; callers cannot
    # mutate the retained projection identity or key schedule through them.
    def name : String
      String.new(@name.to_slice)
    end

    def key_name : String
      String.new(@key_name.to_slice)
    end

    # Returns the physical group-key order. Existing projections continue to
    # report their original one-key roster.
    def key_names : Array(String)
      names = [String.new(@key_name.to_slice)] of String
      @additional_key_names.each { |name| names << String.new(name.to_slice) }
      names
    end

    def additional_key_columns : Array(Array(UInt64))
      @additional_key_columns.map(&.dup)
    end

    # :nodoc:
    def secondary_key_name : String?
      @additional_key_names.first?.try { |name| String.new(name.to_slice) }
    end

    # :nodoc:
    def secondary_keys : Array(UInt64)?
      @additional_key_columns.first?.try(&.dup)
    end

    def keys : Array(UInt64)
      @keys.dup
    end

    # :nodoc:
    def transform_key_at(row : Int32) : UInt64
      @keys[row]
    end

    def columns : Array(WidePartColumn)
      @columns.dup
    end

    # :nodoc:
    def count_total : UInt128?
      @count_total
    end

    # :nodoc:
    def count_values : Array(UInt64)?
      @aggregate_columns.find(&.count?).try(&.values)
    end

    # Retains the caller-supplied aggregate order while detaching the roster.
    def aggregate_columns : Array(WidePartProjectionAggregate)
      @aggregate_columns.dup
    end

    # :nodoc:
    def aggregate_projection? : Bool
      !@aggregate_columns.empty?
    end

    # :nodoc:
    def row_count : UInt64
      @keys.size.to_u64
    end

    # Internal transform bridge: binds the already-detached inputs to a
    # catalog-derived schema without copying their keys or column owners.
    # :nodoc:
    def with_schema_binding(binding : PartSchemaBinding) : WidePartProjection
      self.class.with_schema_binding(self, binding)
    end

    # :nodoc:
    protected def self.with_schema_binding(
      source : WidePartProjection,
      binding : PartSchemaBinding,
    ) : WidePartProjection
      new(
        source.@name, source.@key_name, source.@keys, source.@columns,
        source.@rows_per_mark, source.@count_total,
        WidePartSchemaBinding.new(binding), source.@aggregate_columns,
        source.@additional_key_names, source.@additional_key_columns,
        compress_marks: source.@compress_marks,
        compress_primary_key: source.@compress_primary_key,
      )
    end

    private def self.validate_compound_index_size!(row_count : Int, rows_per_mark : Int32) : Nil
      mark_count = (row_count.to_i64 + rows_per_mark.to_i64 - 1_i64) // rows_per_mark.to_i64
      entries = mark_count + 1_i64
      if entries > PrimaryKeyIndex::MAX_INDEX_ENTRIES.to_i64 ||
         entries > PrimaryKeyIndex::MAX_INDEX_FILE_BYTES // 16_i64
        raise ArgumentError.new("compound primary index exceeds reader limit")
      end
      nil
    end

    private def self.retain_aggregate_columns(
      aggregate_columns : Array(WidePartProjectionAggregate),
      expected_values : Int,
    ) : Tuple(Array(WidePartProjectionAggregate), UInt128?)
      unless aggregate_columns.size > 0 && aggregate_columns.size <= 4
        raise ArgumentError.new("an aggregate projection requires one to four aggregate columns")
      end

      retained = aggregate_columns.dup
      count_total : UInt128? = nil
      seen_functions = Set(WidePartProjectionAggregateDescriptor::Function).new
      retained.each do |aggregate|
        unless aggregate.value_count == expected_values
          raise ArgumentError.new("aggregate projection keys and values must have equal lengths")
        end
        unless seen_functions.add?(aggregate.descriptor.function)
          raise ArgumentError.new("aggregate projection may contain each admitted function only once")
        end
        count_total = aggregate.count_total if aggregate.count?
      end
      {retained, count_total}
    end

    # :nodoc:
    def schema_binding : WidePartSchemaBinding?
      @schema_binding
    end

    private def self.validate_projection_name!(name : String) : Nil
      max_bytes = WidePartTable::MAX_PART_NAME_BYTES - ".proj".bytesize
      unless name.bytesize > 0 && name.bytesize <= max_bytes &&
             /\A[A-Za-z0-9_]+\z/.matches?(name)
        raise ArgumentError.new("projection name must be a bounded ASCII identifier")
      end
      nil
    end

    private def self.validate_column_name!(name : String) : Nil
      unless name.bytesize > 0 && name.bytesize <= WidePartWriter::MAX_COLUMN_NAME_BYTES &&
             /\A[A-Za-z_][A-Za-z0-9_]*\z/.matches?(name)
        raise ArgumentError.new("column name must be a bounded ASCII identifier")
      end
      nil
    end
  end
end
