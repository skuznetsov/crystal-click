require "./spec_helper"

module CrystalClick
  module PairSchemaProbe
    class_property path : String?
    class_property reads = [] of String
    class_property parses = 0
    class_property change : Proc(Nil)?

    def self.observe(part : String, &)
      self.reads = [] of String
      self.parses = 0
      self.path = part
      yield
    ensure
      self.path = nil
      self.change = nil
    end
  end

  module PartMetadataSnapshot
    def self.read!(path : String, stamp : File::Info, limit : Int64) : Bytes
      bytes = previous_def(path, stamp, limit)
      if (part = PairSchemaProbe.path) && File.dirname(path) == part
        name = File.basename(path)
        PairSchemaProbe.reads << name
        if name == "columns_substreams.txt" && (change = PairSchemaProbe.change)
          PairSchemaProbe.change = nil
          change.call
        end
      end
      bytes
    end
  end

  class WidePart::PartMetadataTextParser
    def self.parse_columns(text : String) : Array({String, String})
      PairSchemaProbe.parses += 1 if PairSchemaProbe.path
      previous_def(text)
    end
  end
end

private def with_reader_pair(&)
  root = File.tempname("wide-pair-metadata-")
  Dir.mkdir(root)
  begin
    part = File.join(root, "all_1_1_0")
    CrystalClick::WidePartWriter.write_uint64_string_pair(
      part, "pk", Slice[1_u64, 2_u64, 3_u64], "v", Slice["a", "", "xyz"], rows_per_mark: 2)
    yield part
  ensure
    FileUtils.rm_rf(root)
  end
end

describe "Wide direct pair schema admission" do
  it "parses once per open, observes each column and keeps the numeric-only API narrow" do
    with_reader_pair do |part|
      [["pk", "v"], ["v", "pk"]].each do |names|
        CrystalClick::WidePart.open_primitive_numeric_columns(part, names).should be_nil
        CrystalClick::PairSchemaProbe.observe(part) do
          table = CrystalClick::WidePartTable.open_selected_typed([part], names)
          table.total_row_count.should eq(3)
          CrystalClick::PairSchemaProbe.reads.count("columns.txt").should eq(2)
          CrystalClick::PairSchemaProbe.parses.should eq(1)
          CrystalClick::PairSchemaProbe.reads.count("columns_substreams.txt").should eq(2)
          CrystalClick::PairSchemaProbe.reads.count("count.txt").should eq(2)
        end
      end
    end
  end

  it "rejects same-size same-mtime schema drift between columns and admits a repaired part" do
    with_reader_pair do |part|
      path = File.join(part, "columns.txt")
      original = File.read(path)
      stamp = File.info(path).modification_time
      [["pk", "v"], ["v", "pk"]].each do |names|
        CrystalClick::PairSchemaProbe.observe(part) do
          CrystalClick::PairSchemaProbe.change = -> {
            File.write(path, original.sub("UInt64", "UInt32"))
            File.touch(path, stamp)
            File.size(path).should eq(original.bytesize)
            File.info(path).modification_time.should eq(stamp)
            nil
          }
          expect_raises(CrystalClick::CorruptPartError, /columns.txt changed/) do
            CrystalClick::WidePartTable.open_selected_typed([part], names)
          end
          CrystalClick::PairSchemaProbe.change.should be_nil
        end
        File.write(path, original)
        CrystalClick::WidePartTable.open_selected_typed([part], names).total_row_count.should eq(3)
      end
    end
  end

  it "keeps escaped names, reversed declarations and extra columns on the general path" do
    with_reader_pair do |part|
      path = File.join(part, "columns.txt")
      streams = File.join(part, "columns_substreams.txt")
      columns = File.read(path)
      roster = File.read(streams)
      [
        {columns.sub("`pk`", "`\\x70k`"), roster},
        {columns.sub("`pk` UInt64\n`v` String", "`v` String\n`pk` UInt64"),
         "columns substreams version: 1\n2 columns:\n2 substreams for column `v`:\n\tv.size\n\tv\n1 substreams for column `pk`:\n\tpk\n"},
        {columns.sub("2 columns:", "3 columns:") + "`other` UInt64\n",
         roster.sub("2 columns:", "3 columns:") + "1 substreams for column `other`:\n\tother\n"},
      ].each do |schema, substreams|
        File.write(path, schema)
        File.write(streams, substreams)
        CrystalClick::PairSchemaProbe.observe(part) do
          table = CrystalClick::WidePartTable.open_selected_typed([part], ["pk", "v"])
          table.total_row_count.should eq(3)
          CrystalClick::PairSchemaProbe.reads.count("columns.txt").should eq(5)
          CrystalClick::PairSchemaProbe.parses.should eq(3)
        end
      end
    end
  end
end
