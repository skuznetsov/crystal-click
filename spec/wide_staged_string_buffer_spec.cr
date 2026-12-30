require "./spec_helper"

# Observe lengths only. No probe retains a pointer into retired storage.
class CrystalClick::WidePart
  class_property staged_releases : Array(Int32)?

  private class StagedStringBuffer
    def release : Nil
      size = @bytes.size
      previous_def
      raise "released allocation still owned" unless @bytes.empty?
      CrystalClick::WidePart.staged_releases.try(&.push(size)) unless size == 0
      nil
    end
  end
end

private def with_staged_payload(values, per_mark, &)
  parent = File.tempname("staged-buffer")
  Dir.mkdir(parent)
  begin
    keys = Slice(UInt64).new(values.size) { |i| i.to_u64 }
    path = File.join(parent, "part")
    releases = [] of Int32
    CrystalClick::WidePart.staged_releases = releases
    CrystalClick::WidePartWriter.write_uint64_string_pair(path, "k", keys, "v", values, per_mark)
    yield CrystalClick::WidePart.open_typed(path, "v"), releases
  ensure
    CrystalClick::WidePart.staged_releases = nil
    FileUtils.rm_rf(parent)
  end
end

describe "staged String decode buffer ownership" do
  it "retires a whole padded frame only after comparison and leaves escaped public views intact" do
    value = "a\0\xffb" * 80_000
    values = Slice[value, "", "end"]
    with_staged_payload(values, 3) do |part, releases|
      size = value.bytesize + 3 + CrystalClick::LZ4::PADDING_SIZE
      {% unless flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}
        releases.should eq([size])
      {% end %}
      releases.clear
      saved = [] of CrystalClick::WideStringView
      part.each_string_view("v") { |view, _| saved << view }
      releases.should be_empty
      wrong = Slice[value, "", "enD"]
      expect_raises(CrystalClick::CorruptPartError, "readback differs from input") do
        part.verify_staged_string_marks("v", wrong, [3_u64])
      end
      expect_raises(CrystalClick::CorruptPartError, "row count does not match") do
        part.verify_staged_string_marks("v", values, [3_u64, 1_u64])
      end
      releases.should be_empty
      3.times { part.verify_staged_string_marks("v", values, [3_u64]) }
      releases.should eq([size] * 3)
      GC.collect
      saved.size.should eq(1)
      values.each_with_index { |s, i| saved.first[i].bytes_equal?(s).should be_true }
    end
  end

  it "leaves an allocated destination to the collector when LZ4 decoding raises" do
    values = Slice["abcd" * 80_000]
    with_staged_payload(values, 1) do |part, releases|
      releases.clear
      path = File.join(part.path, CrystalClick::StreamName.hash("v") + ".bin")
      info = File.info(path)
      original = File.read(path)
      frame = original.to_slice.dup
      # A valid envelope with a first match at distance zero reaches the
      # decoder after the allocation. Keep the on-disk frame size unchanged.
      frame[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE, 3].fill(0_u8)
      hash = CrystalClick::CityHashV1.hash128(frame[CrystalClick::CompressedBlock::CHECKSUM_SIZE..])
      hash.each_with_index { |word, i| IO::ByteFormat::LittleEndian.encode(word, frame[i * 8, 8]) }
      File.write(path, frame)
      File.utime(info.modification_time, info.modification_time, path)
      expect_raises(CrystalClick::CorruptPartError, "invalid LZ4 match distance") do
        part.verify_staged_string_marks("v", values, [1_u64])
      end
      releases.should be_empty
      File.write(path, original)
      File.utime(info.modification_time, info.modification_time, path)
      GC.collect
      part.verify_staged_string_marks("v", values, [1_u64])
      releases.should eq([values[0].bytesize + CrystalClick::LZ4::PADDING_SIZE])
    end
  end

  it "keeps lookahead, empty marks and ordinary small allocations under GC ownership" do
    values = Slice["a" * 300_000, "b" * 400_000, "", "last"]
    with_staged_payload(values, 1) do |part, releases|
      part.verify_staged_string_marks("v", values, [1_u64] * 4)
      releases.should be_empty
      seen = [] of CrystalClick::WideStringView
      part.each_string_view("v") { |view, _| seen << view }
      GC.collect
      seen.size.should eq(4)
      values.each_with_index { |s, i| seen[i][0].bytes_equal?(s).should be_true }
      releases.should be_empty
    end
    with_staged_payload(values[3, 1], 1) do |part, releases|
      part.verify_staged_string_marks("v", values[3, 1], [1_u64])
      releases.should be_empty
    end
  end
end
