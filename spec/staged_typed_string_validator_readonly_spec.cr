require "./spec_helper"

class CrystalClick::WidePart
  class_property staged_string_readonly_probe_enabled = false
  class_property staged_string_packed_probe_calls = [] of Tuple(String, Int32)
  class_property staged_string_materialized_probe_calls = [] of Tuple(String, Int32, Int32)

  def read_string_mark_range(column : String, first_mark : Int, mark_count : Int) : Array(String)
    if CrystalClick::WidePart.staged_string_readonly_probe_enabled
      CrystalClick::WidePart.staged_string_materialized_probe_calls << {
        column,
        first_mark.to_i32,
        mark_count.to_i32,
      }
    end
    previous_def
  end

  private def scan_packed_string_marks(column : String, max_bytes : Int, staged : StagedStringBuffer?, & : PackedStringMark, Int32 -> Nil) : Nil
    if CrystalClick::WidePart.staged_string_readonly_probe_enabled
      CrystalClick::WidePart.staged_string_packed_probe_calls << {column, mark_count}
    end
    previous_def do |packed, mark_index|
      yield packed, mark_index
    end
    nil
  end
end

module CrystalClick::WidePartWriter
  def self.test_validate_staged_string(
    stage : String,
    key_name : String,
    value_name : String,
    keys : Slice(UInt64),
    values : Slice(String),
    rows_per_mark : Int32,
  ) : Nil
    validate_staged_string_part(stage, key_name, value_name, keys, values, rows_per_mark)
  end
end

private def with_staged_string_view_parent(&)
  parent = File.tempname("crystal-click-staged-string-view-")
  Dir.mkdir(parent)
  begin
    yield parent
  ensure
    FileUtils.rm_rf(parent)
  end
end

private def capture_staged_string_mark_calls(&)
  CrystalClick::WidePart.staged_string_packed_probe_calls = [] of Tuple(String, Int32)
  CrystalClick::WidePart.staged_string_materialized_probe_calls = [] of Tuple(String, Int32, Int32)
  CrystalClick::WidePart.staged_string_readonly_probe_enabled = true
  begin
    yield
  ensure
    CrystalClick::WidePart.staged_string_readonly_probe_enabled = false
  end
  CrystalClick::WidePart.staged_string_packed_probe_calls.dup
end

describe "staged String read-only validation" do
  it "checks packed marks for shifted string boundaries and a same-length final-byte mismatch" do
    with_staged_string_view_parent do |parent|
      keys = [1_u64, 2_u64, 3_u64, 4_u64, 5_u64]
      values = ["", "a\0b", "middle", "", "tail\0x"]
      destination = File.join(parent, "part")

      calls = capture_staged_string_mark_calls do
        CrystalClick::WidePartWriter.write_uint64_string_pair(
          destination,
          "pk",
          keys.to_unsafe.to_slice(keys.size),
          "value",
          values.to_unsafe.to_slice(values.size),
          rows_per_mark: 2
        ).should eq(destination)
      end
      calls.should eq([{"value", 3}])
      CrystalClick::WidePart.staged_string_materialized_probe_calls.should be_empty

      reader = CrystalClick::WidePart.open_typed(destination, "value")
      reader.mark_row_counts.should eq([2_u64, 2_u64, 1_u64])
      reader.read_string_mark_range("value", 0, 3).should eq(values)

      stage = File.join(parent, "stage")
      FileUtils.cp_r(destination, stage)
      wrong_values = values.dup
      wrong_values[-1] = "tail\0y"
      wrong_values[-1].bytesize.should eq(values[-1].bytesize)

      shifted = values.dup
      shifted[0] = "a"
      shifted[1] = "\0b"
      shifted.join.should eq(values.join)

      {wrong_values, shifted}.each do |invalid|
        mismatch = expect_raises(CrystalClick::CorruptPartError) do
          capture_staged_string_mark_calls do
            CrystalClick::WidePartWriter.test_validate_staged_string(
              stage,
              "pk",
              "value",
              keys.to_unsafe.to_slice(keys.size),
              invalid.to_unsafe.to_slice(invalid.size),
              2
            )
          end
        end
        mismatch.message.should eq("staged String stream readback differs from input")
        CrystalClick::WidePart.staged_string_packed_probe_calls.should eq([{"value", 3}])
        CrystalClick::WidePart.staged_string_materialized_probe_calls.should be_empty
      end
    end
  end
end
