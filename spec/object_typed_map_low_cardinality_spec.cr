require "./spec_helper"

private module TypedJsonMapLowCardinalityFixture
  extend self

  alias Entry = Tuple(String, UInt64)

  MAP_TYPE      = "Map(LowCardinality(String), UInt64)"
  JSON_TYPE     = "JSON(payload #{MAP_TYPE})"
  ROWS_PER_MARK = 2

  def rows : Array(Array(Entry))
    [
      [] of Entry,
      [] of Entry,
      [{"alpha", 12_u64}, {"", 0_u64}, {"alpha", 19_u64}],
      [] of Entry,
      [] of Entry,
      [] of Entry,
      [{"alpha", UInt64::MAX}, {"nul\0key", 4_u64}],
      [{"café", 7_u64}],
      [] of Entry,
    ]
  end

  def map_type : CrystalClick::BinaryDataType
    key = CrystalClick::BinaryDataType.low_cardinality(CrystalClick::BinaryDataType.primitive("String"))
    CrystalClick::BinaryDataType.map(key, CrystalClick::BinaryDataType.primitive("UInt64"))
  end

  def granules(rows : Array(Array(Entry)), type : CrystalClick::BinaryDataType) : Array(Array(CrystalClick::ObjectDocument))
    key = type.child_at(0)
    rows.in_groups_of(ROWS_PER_MARK).map do |mark|
      mark.compact.map do |entries|
        values = [] of CrystalClick::BinaryValue
        entries.each do |name, value|
          values << CrystalClick::BinaryValue.low_cardinality(key, CrystalClick::BinaryValue.string(name))
          values << CrystalClick::BinaryValue.uint64(value)
        end
        CrystalClick::ObjectDocument.new({"payload" => CrystalClick::BinaryValue.map(type, values)})
      end
    end
  end

  def plan(schema : CrystalClick::ObjectDocumentSchema) : CrystalClick::ObjectDocumentPlan
    statistics = CrystalClick::StructureStatistics.new([] of UInt64, [] of CrystalClick::StructureStatistic)
    object = CrystalClick::ObjectStructure.new([] of String, statistics: statistics)
    structures = CrystalClick::ObjectDynamicStructureSet.new(object, {} of String => CrystalClick::DynamicStructure)
    CrystalClick::ObjectDocumentPlan.new(structures, schema.typed_paths)
  end

  def entries(document : CrystalClick::ObjectDocument, type : CrystalClick::BinaryDataType) : Array(Entry)
    map = document.value_for("payload")
    map.type.should eq(type)
    map.child_count.even?.should be_true
    Array(Entry).new(map.child_count // 2) do |entry|
      key = map.child_at(entry * 2)
      value = map.child_at(entry * 2 + 1)
      key.type.should eq(type.child_at(0))
      value.type.should eq(type.child_at(1))
      {key.child_at(0).as_string, value.as_uint64}
    end
  end

  def write_part(
    part : String,
    layout : CrystalClick::CompactMarkFormat?,
    rows : Array(Array(Entry)),
    schema : CrystalClick::ObjectDocumentSchema,
  ) : String
    marks = granules(rows, schema.typed_paths["payload"])
    keys = Slice(UInt64).new(rows.size) { |row| row.to_u64 }
    object_plan = plan(schema)
    if layout
      columns = marks.map do |mark|
        mark.map { |document| CrystalClick::StorageColumnValue.object_document(document) }
      end
      context = CrystalClick::CompactJsonWriteContext.new({"root" => object_plan})
      column = CrystalClick::CompactPartColumn.json("j", CrystalClick::StorageColumnSchema.object(schema, JSON_TYPE), columns, context)
      CrystalClick::CompactPartWriter.write_uint64_columns(
        part, "id", keys, [column],
        rows_per_mark: ROWS_PER_MARK, mark_format: layout, frame_bytes: 64,
      )
    else
      CrystalClick::WidePartWriter.write_uint64_object_pair(
        part, "id", keys, "j", schema, object_plan, marks,
        rows_per_mark: ROWS_PER_MARK, frame_bytes: 64,
      )
    end
  end

  def window(table : CrystalClick::TypedPartTable, type : CrystalClick::BinaryDataType, start : Int32, count : Int32) : Array(Tuple(UInt64, Array(Entry)))
    actual = [] of Tuple(UInt64, Array(Entry))
    table.scan_typed_window(start.to_u64, count) do |batch|
      keys = batch.values_for("id")
      documents = batch.object_documents_for("j")
      keys.size.should eq(documents.size)
      keys.each_with_index { |key, row| actual << {key, entries(documents[row], type)} }
      nil
    end
    actual
  end

  def check_mrk4_dictionary_lanes(part : String) : Nil
    physical = CrystalClick::CompactPartPhysicalContext.open(part)
    physical.read_window("j", 0, physical.granule_count).granules.each_with_index do |granule, mark|
      prefix = granule.shards.find! { |shard| shard.stream_name == "j.payload%2Ekeys.dict_prefix" }
      dictionary = granule.shards.find! { |shard| shard.stream_name == "j.payload%2Ekeys.dict" }
      indexes = granule.shards.find! { |shard| shard.stream_name == "j.payload%2Ekeys" }
      prefix.bytes.should eq(Bytes[1, 0, 0, 0, 0, 0, 0, 0])
      dictionary.bytes.should be_empty
      if mark == 1 || mark == 3
        # UInt8 indices with an inline dictionary and local state update.
        indexes.bytes[0, 8].should eq(Bytes[0, 6, 0, 0, 0, 0, 0, 0])
      else
        indexes.bytes.should be_empty
      end
    end
  end
end

describe "LowCardinality(String) Map keys in typed JSON" do
  fixture = TypedJsonMapLowCardinalityFixture

  it "accounts for the dictionary key's nested descriptor on both admission paths" do
    bytes = TypedJsonMapLowCardinalityFixture::MAP_TYPE.to_slice
    type = fixture.map_type
    limits = CrystalClick::BinaryCodecLimits.new(max_depth: 3, max_nodes: 4, max_elements: 3, max_bytes: 1024)
    text = CrystalClick::ObjectRecursiveDeclaration.preflight_slice(bytes, 0, bytes.size, limits).not_nil!
    descriptor = CrystalClick::ObjectRecursiveDeclaration.measure_descriptor(type, limits).not_nil!
    text.materialize.should eq(type)
    text.metrics.should eq(descriptor)
    declaration = TypedJsonMapLowCardinalityFixture::JSON_TYPE
    CrystalClick::ObjectDocumentSchema.parse_declaration(declaration).typed_paths.should eq({"payload" => type})
    CrystalClick::ObjectDocumentSchema.new({"payload" => type}).declaration.should eq(declaration)

    { {2, 4, 3}, {3, 3, 3}, {3, 4, 2} }.each do |depth, nodes, elements|
      one_short = CrystalClick::BinaryCodecLimits.new(max_depth: depth, max_nodes: nodes, max_elements: elements, max_bytes: 1024)
      expect_raises(CrystalClick::UnsupportedFormatError) do
        CrystalClick::ObjectRecursiveDeclaration.preflight_slice(bytes, 0, bytes.size, one_short)
      end
      expect_raises(CrystalClick::UnsupportedFormatError) do
        CrystalClick::ObjectRecursiveDeclaration.measure_descriptor(type, one_short)
      end
    end
  end

  it "rejects malformed or nullable map keys at the Object boundary" do
    [
      "Map(LowCardinality(Nullable(String)), UInt64)",
      "Map(LowCardinality(UInt8), UInt64)",
      "Map(LowCardinality(String)junk, UInt64)",
      "Map(UInt8, String)",
    ].each do |map_type|
      expect_raises(CrystalClick::UnsupportedFormatError) do
        CrystalClick::ObjectDocumentSchema.parse_declaration("JSON(payload #{map_type})")
      end
    end
    key = CrystalClick::BinaryDataType.low_cardinality(CrystalClick::BinaryDataType.primitive("UInt8"))
    unsupported = CrystalClick::BinaryDataType.map(key, CrystalClick::BinaryDataType.primitive("UInt64"))
    CrystalClick::ObjectRecursiveDeclaration.measure_descriptor(unsupported, CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS).should be_nil
  end

  it "checks indexes in the dictionary history even for an empty selected window" do
    schema = CrystalClick::ObjectDocumentSchema.parse_declaration(TypedJsonMapLowCardinalityFixture::JSON_TYPE)
    rows = fixture.granules(fixture.rows, schema.typed_paths["payload"])
    encoded = CrystalClick::ObjectDocumentCodec.encode(fixture.plan(schema), rows)
    typed = encoded.typed_for("payload")
    role = "root.elements.field.0.indexes"
    indexes = typed.stream(role)
    indexes.offset_at(0).should eq(indexes.offset_at(1))
    indexes.offset_at(2).should eq(indexes.offset_at(3))
    indexes.offset_at(3).should be < indexes.offset_at(4)
    key_bytes = indexes.bytes
    key_bytes[indexes.offset_at(4).to_i - 1] = 0xff_u8
    streams = typed.roles.to_h do |name|
      lane = name == role ? CrystalClick::BinaryBulkStream.new(key_bytes, indexes.offsets) : typed.stream(name)
      {name, lane}
    end
    damaged = CrystalClick::ObjectDocumentStreams.new(
      encoded.structures,
      encoded.rows_per_mark,
      {"payload" => CrystalClick::BinaryBulkStreams.new(typed.mark_count, streams)},
      {} of String => CrystalClick::DynamicValueStreams,
      encoded.shared,
    )
    expect_raises(CrystalClick::CorruptPartError) do
      CrystalClick::ObjectDocumentCodec.decode(schema.typed_paths, damaged, first_mark: rows.size, mark_count: 0)
    end
  end

  {
    "Wide"         => nil,
    "Compact MRK3" => CrystalClick::CompactMarkFormat::Mrk3,
    "Compact MRK4" => CrystalClick::CompactMarkFormat::Mrk4,
  }.each do |name, layout|
    it "round-trips #{name} with empty entry granules and stable key order" do
      parent = File.tempname("crystal-click-json-map-lc-")
      Dir.mkdir(parent)
      begin
        schema = CrystalClick::ObjectDocumentSchema.parse_declaration(TypedJsonMapLowCardinalityFixture::JSON_TYPE)
        type = schema.typed_paths["payload"]
        rows = fixture.rows
        part = File.join(parent, "all_1_1_0")
        fixture.write_part(part, layout, rows, schema).should eq(part)
        fixture.check_mrk4_dictionary_lanes(part) if layout == CrystalClick::CompactMarkFormat::Mrk4
        table = CrystalClick::TypedPartTable.open_selected_typed([part], ["id", "j"])
        expected = rows.map_with_index { |entries, index| {index.to_u64, entries} }
        table.part_mark_row_counts.should eq([[2_u64, 2_u64, 2_u64, 2_u64, 1_u64]])
        fixture.window(table, type, 6, 2).should eq(expected[6, 2])
        fixture.window(table, type, 1, 6).should eq(expected[1, 6])
        fixture.window(table, type, 0, rows.size).should eq(expected)
        fixture.window(table, type, rows.size, 1).should be_empty

        empty_rows = [rows[0], rows[1], rows[3]]
        empty_part = File.join(parent, "all_2_2_0")
        fixture.write_part(empty_part, layout, empty_rows, schema).should eq(empty_part)
        empty_table = CrystalClick::TypedPartTable.open_selected_typed([empty_part], ["id", "j"])
        empty_expected = empty_rows.map_with_index { |entries, index| {index.to_u64, entries} }
        fixture.window(empty_table, type, 0, empty_rows.size).should eq(empty_expected)
      ensure
        FileUtils.rm_rf(parent)
      end
    end
  end
end
