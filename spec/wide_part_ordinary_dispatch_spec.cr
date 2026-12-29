require "./spec_helper"
require "file_utils"

private ORDINARY = {"String", "UInt8", "UInt16", "UInt32", "UInt64", "Int8", "Int16", "Int32", "Int64", "Float32", "Float64"}

private def dispatch_part(columns : Array({String, String}), &)
  root = File.tempname("crystal-click-ordinary-dispatch-")
  Dir.mkdir(root)
  begin
    File.write(File.join(root, "columns.txt"), String.build { |io|
      io << "columns format version: 1\n" << columns.size << " columns:\n"
      columns.each { |name, type| io << '`' << name << "` " << type << '\n' }
    })
    yield root
  ensure
    FileUtils.rm_rf(root)
  end
end

# Every specialized table owner, in dispatch order.
private def owner_admissions(part : String, column : String) : Array(String?)
  w = CrystalClick::WidePart
  [
    w.selected_json_declaration(part, column),
    w.selected_array_json_declaration(part, column),
    w.selected_recursive_json_declaration(part, column),
    w.selected_dynamic_bulk_declaration(part, column),
    w.selected_simple_aggregate_bulk_declaration(part, column),
    w.selected_aggregate_function_bulk_declaration(part, column),
    w.selected_qbit_bulk_declaration(part, column),
    w.selected_custom_geo_bulk_declaration(part, column),
    w.selected_generic_static_binary_bulk_declaration(part, column),
  ] of String?
end

private def with_written_part(&)
  root = File.tempname("crystal-click-ordinary-open-")
  begin
    table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
    table.insert(Slice[1_u64, 2_u64, 3_u64], Slice["a", "", "\0c"], rows_per_mark: 2)
    yield table.part_paths.first
  ensure
    FileUtils.rm_rf(root)
  end
end

private def open_pair(part : String)
  CrystalClick::WidePartTable.open_selected_typed([part], ["pk", "v"])
end

describe "ordinary Wide column dispatch" do
  it "skips owner probes only for types that every owner declines" do
    ORDINARY.each do |type|
      CrystalClick::WidePart.ordinary_typed_declaration?(type).should be_true
      CrystalClick::WidePart.supports_typed_type?(type).should be_true
      dispatch_part([{"pk", "UInt64"}, {"c", type}]) do |part|
        CrystalClick::WidePart.selected_stored_declaration(part, "c").should eq(type)
        owner_admissions(part, "c").compact.should be_empty
      end
    end
  end

  it "keeps the owner probes able to admit their own types" do
    {
      "JSON"                                            => 0,
      "Array(JSON)"                                     => 1,
      "Tuple(a UInt64, j JSON)"                         => 2,
      "Array(Dynamic)"                                  => 3,
      "SimpleAggregateFunction(anyLast, Array(UInt64))" => 4,
      "AggregateFunction(sum, UInt64)"                  => 5,
      "Array(QBit(Float32, 8))"                         => 6,
    }.each do |type, owner|
      CrystalClick::WidePart.ordinary_typed_declaration?(type).should be_false
      dispatch_part([{"c", type}]) do |part|
        CrystalClick::WidePart.selected_stored_declaration(part, "c").should eq(type)
        owner_admissions(part, "c")[owner].should eq(type)
      end
    end
  end

  it "does not treat wrapped, aliased or misspelled types as ordinary" do
    {"Nullable(String)", "Nullable(UInt64)", "LowCardinality(String)", "FixedString(8)", "Bool", "UInt128",
     "string", "String ", " UInt64", "UInt64, QBit(Float32, 8)", "Dynamic", ""}.each do |type|
      CrystalClick::WidePart.ordinary_typed_declaration?(type).should be_false
    end
  end

  it "reports a missing column and a JSON path that shadows a literal name" do
    dispatch_part([{"j", "JSON(a UInt64)"}, {"j.a", "UInt64"}, {"v", "String"}]) do |part|
      CrystalClick::WidePart.selected_stored_declaration(part, "absent").should be_nil
      CrystalClick::WidePart.selected_stored_declaration(part, "v").should eq("String")
      expect_raises(CrystalClick::UnsupportedFormatError, "ambiguous") do
        CrystalClick::WidePart.selected_stored_declaration(part, "j.a")
      end
    end
  end

  it "rejects damaged columns.txt before returning a reader" do
    with_written_part do |part|
      open_pair(part).column_types.should eq([{"pk", "UInt64"}, {"v", "String"}])
      columns = File.join(part, "columns.txt")
      original = File.read(columns)
      {
        original.rchop,
        original + "x\n",
        original.sub("version: 1", "version: 2"),
        original.sub("2 columns", "3 columns"),
        original.sub("`v`", "`pk`"),
        original.sub("`v` String", "`w` String"),
        original.sub("`v` String", "`v` UInt64"),
        original.sub("`v` String", "`v` Nullable(String)"),
        "",
      }.each do |damaged|
        damaged.should_not eq(original)
        File.write(columns, damaged)
        expect_raises(CrystalClick::Error) { open_pair(part) }
      end
      File.delete(columns)
      expect_raises(CrystalClick::InvalidPartError) { open_pair(part) }
      outside = "#{part}.columns"
      File.write(outside, original)
      File.symlink(outside, columns)
      expect_raises(CrystalClick::CorruptPartError, "symbolic link") { open_pair(part) }
      File.delete(columns)
      File.delete(outside)
      File.write(columns, original)
      open_pair(part).total_row_count.should eq(3_u64)
    end
  end
end
