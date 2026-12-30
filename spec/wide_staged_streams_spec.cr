require "./spec_helper"

class CrystalClick::WidePart
  class_property staged_pair_sizes : Array(Int32)?
  class_property staged_key_reader : UInt64?

  def each_packed_uint64_mark(column : String, & : Slice(UInt64), Int32 -> Nil) : Nil
    CrystalClick::WidePart.staged_key_reader = Fiber.current.object_id
    previous_def { |keys, mark| yield keys, mark }
  end

  def each_packed_string_pair_slices(column : String, values : WidePart, value_column : String, max_bytes : Int,
                                     & : Slice(UInt64), PackedStringMark, Int32 -> Nil) : Nil
    previous_def do |keys, strings, index|
      CrystalClick::WidePart.staged_pair_sizes.try &.push(keys.size)
      yield keys, strings, index
    end
  end
end

module CrystalClick::WidePartWriter
  class_property staged_stream_edit : Proc(String, Nil)?

  private def self.validate_staged_string_part(
    stage : String,
    key_name : String,
    value_name : String,
    keys : Slice(UInt64),
    values : Slice(String),
    rows_per_mark : Int32,
    parallel_eligible : Bool = false,
  ) : Nil
    staged_stream_edit.try &.call(stage)
    previous_def
  end
end

private def with_staged_stream_inputs(&)
  parent = File.tempname("wide-staged-streams")
  Dir.mkdir(parent)
  begin
    keys = Slice(UInt64).new(131) { |i| UInt64::MAX - 130 + i }
    strings = Slice(String).new(131) { |i| i.even? ? "" : "a\0b" }
    yield parent, keys, strings
  ensure
    CrystalClick::WidePart.staged_pair_sizes = nil
    CrystalClick::WidePartWriter.staged_stream_edit = nil
    FileUtils.rm_rf(parent)
  end
end

# Both fixtures have exactly three marks, with the same last three rows.
private def replace_third_frame(stage, column, malformed = false)
  path = File.join(stage, "#{CrystalClick::StreamName.hash(column)}.bin")
  bytes = File.read(path).to_slice.dup
  offset = 0
  2.times do
    offset += 16 + IO::ByteFormat::LittleEndian.decode(UInt32, bytes[offset + 17, 4]).to_i
  end
  raw = CrystalClick::CompressedBlock.decode_all(bytes[offset..]).dup
  case column
  when "v.size"
    # Preserve total payload bytes, move the boundary by one.
    raw[0] = 1_u8
    raw[8] = 2_u8
  when "pk"
    raw[16] ^= 1_u8
  else
    raw[-1] ^= 1_u8
  end
  frame = CrystalClick::PartWriterInfrastructure::StreamEncoding.encode_lz4_frame(raw)
  frame.size.should eq(bytes.size - offset)
  frame.copy_to(bytes[offset..])
  # Keep the file size unchanged so this reaches the physical reader.
  IO::ByteFormat::LittleEndian.encode(0_u32, bytes[offset + 17, 4]) if malformed
  File.write(path, bytes)
end

describe "physical WidePart streams" do
  it "verifies paired slices through the short final mark" do
    with_staged_stream_inputs do |parent, keys, strings|
      sizes = [] of Int32
      CrystalClick::WidePart.staged_pair_sizes = sizes
      path = File.join(parent, "part")
      CrystalClick::WidePartWriter.write_uint64_string_pair(path, "pk", keys, "v", strings, 64)
      sizes.should eq([64, 64, 3])
      CrystalClick::WidePart.open(path, "pk").read_uint64_mark_range("pk", 0, 3).should eq(keys.to_a)
    end
  end

  {"pk", "v.size", "v"}.each do |column|
    it "rejects a different valid final #{column} frame before publication" do
      with_staged_stream_inputs do |parent, keys, strings|
        edited = false
        CrystalClick::WidePartWriter.staged_stream_edit = ->(stage : String) {
          replace_third_frame(stage, column)
          edited = true
          nil
        }
        expect_raises(CrystalClick::CorruptPartError, /readback differs/) do
          CrystalClick::WidePartWriter.write_uint64_string_pair(File.join(parent, "part"), "pk", keys, "v", strings, 64)
        end
        edited.should be_true
        Dir.children(parent).should be_empty
      end
    end
  end

  {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
    it "releases both writer admissions after invalid input" do
      parent = File.tempname("invalid-pairs")
      Dir.mkdir(parent)
      begin
        keys = Slice(UInt64).new(8192) { |i| i.to_u64 }
        values = Slice(String).new(keys.size, "value")
        writer = CrystalClick::WidePartWriter
        table = CrystalClick::EmbeddedMergeTreeTable.create(File.join(parent, "embedded"), "pk", "v")
        expect_raises(ArgumentError, /nondecreasing/) do
          writer.write_uint64_string_pair(File.join(parent, "bad"), "pk", Slice[2_u64, 1_u64], "v", values[0, 2])
        end
        expect_raises(ArgumentError, /rows_per_mark exceeds/) do
          table.insert(keys, values, rows_per_mark: 65_537)
        end
        CrystalClick::WidePart.staged_key_reader = nil
        table.insert(keys, values).should eq("all_1_1_0")
        CrystalClick::WidePart.staged_key_reader.should_not be_nil
      ensure
        CrystalClick::WidePart.staged_key_reader = nil
        FileUtils.rm_rf(parent)
      end
    end

    it "reserves the available worker for encoding while another writer remains active" do
      parent = File.tempname("contending-pairs")
      Dir.mkdir(parent)
      begin
        keys = Slice(UInt64).new(8193) { |i| i.to_u64 }
        values = Slice(String).new(keys.size, "value")
        writer = CrystalClick::WidePartWriter
        table = CrystalClick::EmbeddedMergeTreeTable.create(File.join(parent, "embedded"), "pk", "v")
        nested = false
        # The outer insert has drained its encoder but has not dispatched
        # verification. The nested writer gets an otherwise free slot.
        writer.staged_stream_edit = ->(_stage : String) {
          writer.staged_stream_edit = nil
          CrystalClick::WidePart.staged_key_reader = nil
          writer.write_uint64_string_pair(File.join(parent, "other"), "pk", keys, "v", values)
          CrystalClick::WidePart.staged_key_reader.should be_nil
          nested = true
          nil
        }
        table.insert(keys, values)
        nested.should be_true
        CrystalClick::WidePart.staged_key_reader.should_not be_nil
      ensure
        CrystalClick::WidePart.staged_key_reader = nil
        CrystalClick::WidePartWriter.staged_stream_edit = nil
        FileUtils.rm_rf(parent)
      end
    end

    {"pk", "v.size", "v"}.each do |column|
      {false, true}.each do |malformed|
        it "rejects #{malformed ? "malformed" : "different"} final #{column} data on insert, then allows a clean retry" do
          parent = File.tempname("staged-insert")
          begin
            keys = Slice(UInt64).new(8195) { |i| UInt64::MAX - 8194 + i }
            strings = Slice(String).new(keys.size) { |i| i.even? ? "" : "a\0b" }
            table = CrystalClick::EmbeddedMergeTreeTable.create(parent, "pk", "v")
            edited = false
            CrystalClick::WidePartWriter.staged_stream_edit = ->(stage : String) {
              replace_third_frame(stage, column, malformed)
              edited = true
              nil
            }
            CrystalClick::WidePart.staged_key_reader = nil
            error = expect_raises(CrystalClick::CorruptPartError) do
              table.insert(keys, strings, rows_per_mark: 4096)
            end
            edited.should be_true
            CrystalClick::WidePart.staged_key_reader.should_not be_nil
            CrystalClick::WidePart.staged_key_reader.should_not eq(Fiber.current.object_id)
            error.message.should match(/readback differs/) unless malformed
            Dir.children(File.join(parent, "parts")).should be_empty
            Dir.children(File.join(parent, "committed")).should be_empty

            CrystalClick::WidePartWriter.staged_stream_edit = nil
            table.insert(keys, strings, rows_per_mark: 4096).should eq("all_1_1_0")
            start = 0
            table.scan_typed(["pk", "v"], batch_rows: 257) do |batch|
              observed = batch.values_for("pk", UInt64)
              observed.to_a.should eq(keys[start, observed.size].to_a)
              batch.strings_for("v").to_a.should eq(strings[start, observed.size].to_a)
              start += observed.size
            end
            start.should eq(keys.size)
          ensure
            CrystalClick::WidePart.staged_key_reader = nil
            CrystalClick::WidePartWriter.staged_stream_edit = nil
            FileUtils.rm_rf(parent)
          end
        end
      end
    end
  {% end %}
end

describe "staged packed String comparison" do
  it "checks every boundary and byte of a sliced, binary input" do
    values = ["ignored", "", "\0", "a\0b", "", "\xff\x80", "x" * 255, "", "tail", "", "ignored"]
    expected = values.to_unsafe.to_slice(values.size)[1, values.size - 2]
    lengths = IO::Memory.new
    payload = IO::Memory.new
    expected.each do |value|
      lengths.write_bytes(value.bytesize.to_u64, IO::ByteFormat::LittleEndian)
      payload.write(value.to_slice)
    end
    mark = CrystalClick::WidePart::PackedStringMark.read(lengths.to_slice, payload.size) { |_| payload.to_slice }
    mark.matches_input?(expected).should be_true
    mark.matches_input?(expected[0, expected.size - 1]).should be_false
    mark.matches_input?(values.to_unsafe.to_slice(values.size)).should be_false

    expected.each_with_index do |value, i|
      {0, value.bytesize - 1}.each do |byte|
        next if value.empty?
        changed = expected.dup
        bytes = value.to_slice.dup
        bytes[byte] ^= 1_u8
        changed[i] = String.new(bytes)
        mark.matches_input?(changed).should be_false
      end
      next if i == 0 || value.empty?
      shifted = expected.dup
      shifted[i - 1] += value.byte_slice(0, 1)
      shifted[i] = value.byte_slice(1, value.bytesize - 1)
      shifted.join.should eq(expected.join)
      mark.matches_input?(shifted).should be_false
    end
  end
end
