require "./spec_helper"

# Observe the existing publication point without instrumentation in the SDK.
class CrystalClick::WidePart::PackedStringMark::Window
  def view_spec_published? : Bool
    !@values.get.nil?
  end
end

struct CrystalClick::WidePartTableBatch
  def view_spec_published? : Bool
    @column_values.as(PackedStringPairValues).view.view_spec_published?
  end
end

private def with_view_fixture(&)
  root = File.tempname("crystal-click-string-view-")
  begin
    table = CrystalClick::EmbeddedMergeTreeTable.create(root, "pk", "v")
    values = ["", "a\0b", "\xff\x80", "é", "last", "", "", "", "", "", "z" * 65537, "tail"]
    keys = Array(UInt64).new(values.size, &.to_u64)
    table.insert(keys.to_unsafe.to_slice(keys.size), values.to_unsafe.to_slice(values.size), rows_per_mark: 5)
    yield table, values
  ensure
    FileUtils.rm_rf(root)
  end
end

private class CapturingStringIO < IO
  getter captured = Bytes.empty

  def read(slice : Bytes) : Int32
    0
  end

  def write(slice : Bytes) : Nil
    @captured = slice
  end
end

describe "read-only WidePart Strings" do
  # Crystal also grants protected access to unrelated types in the same
  # namespace. A mutable span may only be used on self inside the value.
  {% for method in CrystalClick::ReadOnlyString.methods %}
    {% if method.name == "span" && method.visibility != :private %}
      {% raise "ReadOnlyString must keep its backing span private" %}
    {% end %}
  {% end %}

  it "reads every byte and retains rows across collection without publishing any Strings" do
    rows = [] of CrystalClick::ReadOnlyString
    expected = [] of String
    with_view_fixture do |table, values|
      expected = values
      table.scan_typed(["pk", "v"], batch_rows: 2) do |batch|
        view : CrystalClick::WideStringView = batch.string_view_for("v")
        view.size.to_u64.should eq(batch.row_count)
        first = batch.source_row_offset.to_i
        view.each_with_index do |value, i|
          source = values[first + i]
          value.should eq(view[i])
          value.bytes_equal?(source.to_slice).should be_true
          value.bytes_equal?((source + "\0").to_slice).should be_false
          value.bytesize.should eq(source.bytesize)
          value.empty?.should eq(source.empty?)
          position = 0
          value.each_byte do |byte|
            value[position].should eq(byte)
            byte.should eq(source.byte_at(position))
            position += 1
          end
          position.should eq(source.bytesize)
          rows << value
        end
        batch.view_spec_published?.should be_false
      end
    end
    GC.collect
    rows.map(&.to_s).should eq(expected)
    rows.map(&.to_bytes).should eq(expected.map(&.to_slice))
  end

  it "checks batch and byte bounds before narrowing and keeps the payload private" do
    with_view_fixture do |table, values|
      table.scan_typed(["pk", "v"], batch_rows: 2) do |batch|
        view = batch.string_view_for("v")
        [-1, view.size, Int64::MAX, UInt64::MAX].each do |i|
          expect_raises(CrystalClick::BoundsError) { view[i] }
        end
        value = view[0]
        [-1, value.bytesize, Int64::MAX, UInt64::MAX].each do |i|
          expect_raises(CrystalClick::BoundsError) { value[i] }
        end
        value.responds_to?(:to_unsafe).should be_false
        value.responds_to?(:to_slice).should be_false
        value.responds_to?(:[]=).should be_false
        copy = value.to_bytes
        copy.fill(0_u8)
        original = values[batch.source_row_offset.to_i]
        value.to_s.should eq(original)
        batch.view_spec_published?.should be_false
        owned : Slice(String) = batch.strings_for("v")
        owned[0].should eq(original)
        owned[0] = "replacement"
        batch.strings_for("v")[0].should eq("replacement")
        batch.string_view_for("v")[0].to_s.should eq(original)
        expect_raises(CrystalClick::UnsupportedFormatError) { batch.string_view_for("pk") }
        expect_raises(CrystalClick::UnsupportedFormatError) { batch.string_view_for("absent") }
      end
    end
  end

  it "reads the split column directly and rejects a non-String reader" do
    with_view_fixture do |table, values|
      rows = [] of CrystalClick::ReadOnlyString
      part = table.part_paths.first
      reader = CrystalClick::WidePart.open_typed(part, "v")
      reader.each_string_view("v") do |view, mark|
        rows.size.should eq(mark * 5)
        view.each { |value| rows << value }
      end
      rows.map(&.to_s).should eq(values)
      expect_raises(CrystalClick::UnsupportedFormatError) do
        CrystalClick::WidePart.open_typed(part, "pk").each_string_view("pk") { fail "unexpected view" }
      end
    end
  end

  it "does not lend the decoded storage to an IO or a mutable copy" do
    with_view_fixture do |table, values|
      table.scan_typed(["pk", "v"]) do |batch|
        view = batch.string_view_for("v")
        view.each_with_index do |value, index|
          source = values[batch.source_row_offset.to_i + index]
          sink = CapturingStringIO.new
          value.to_s(sink)
          sink.captured.should eq(source.to_slice)
          sink.captured.to_unsafe.clear(sink.captured.size) unless sink.captured.empty?
          value.bytes_equal?(source).should be_true
          value.hash.should eq(view[index].hash)
        end
        batch.view_spec_published?.should be_false
      end
    end
  end

  it "rejects ordinary materialized batches instead of disguising a copy as a packed view" do
    with_view_fixture do |table, values|
      reader = CrystalClick::WidePartTable.open_selected_typed(table.part_paths, ["v"])
      actual = [] of String
      reader.scan_typed do |batch|
        expect_raises(CrystalClick::UnsupportedFormatError) { batch.string_view_for("v") }
        actual.concat(batch.strings_for("v").to_a)
      end
      actual.should eq(values)
    end
  end
end
