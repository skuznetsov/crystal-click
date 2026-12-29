require "./spec_helper"

class CrystalClick::WidePart
  class_property staged_pair_sizes : Array(Int32)?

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
          File.write(path, bytes)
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
