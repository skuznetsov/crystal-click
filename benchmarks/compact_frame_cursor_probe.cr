# Deterministic work counters for the MRK4 recursive reader. Build with
# -Dwithout_mt -Dread_rows_profile so thread-local counters follow the scan.
require "file_utils"
require "../scripts/support/compact_columnar_mark_fixture"

{% unless flag?(:without_mt) && flag?(:read_rows_profile) %}
  {% raise "Build with -Dwithout_mt -Dread_rows_profile" %}
{% end %}

module CompactFrameCursorProbe
  extend self

  # Eight rows with seven tuples. Encode independently of the library.
  private def oracle(rows : Int32) : Bytes
    expected = IO::Memory.new
    motif = [
      [] of {UInt32, Int32?}, [{0x12345678_u32, 7}, {0x90abcdef_u32, nil}],
      [{0x01020304_u32, -2}], [] of {UInt32, Int32?},
      [{99_u32, nil}, {100_u32, 11}], [{0xaabbccdd_u32, Int32::MIN}],
      [] of {UInt32, Int32?}, [{UInt32::MAX, -123456789}],
    ]
    (rows // 8).times do
      motif.each do |items|
        expected.write_byte(items.size.to_u8)
        items.each do |(x, y)|
          expected.write_bytes(x, IO::ByteFormat::LittleEndian)
          expected.write_byte(y.nil? ? 1_u8 : 0_u8)
          expected.write_bytes(y, IO::ByteFormat::LittleEndian) if y
        end
      end
    end
    expected.to_slice
  end

  # Each mark contains UInt64 keys, UInt64 array sizes and nine bytes
  # per tuple (including the physical default of every NULL child).
  private def selected_frames(n, marks, frame_size)
    rows = n // marks
    stride = rows * 16 + (rows // 8) * 7 * 9
    frames = Set(Int32).new
    marks.times do |m|
      first = (m * stride + rows * 8) // frame_size
      last = ((m + 1) * stride - 1) // frame_size
      (first..last).each { |index| frames << index }
    end
    {frames.size, frames.sum { |index| Math.min(frame_size, marks * stride - index * frame_size) }}
  end

  def run(root : String)
    type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.tuple(
      [CrystalClick::BinaryDataType.primitive("UInt32"), CrystalClick::BinaryDataType.nullable(CrystalClick::BinaryDataType.primitive("Int32"))],
      ["x", "y"]))
    motif = CompactColumnarMarkFixture.ccm_rows(type)
    puts "frame_bytes rows marks data_bytes opens mmaps lz4_calls decoded_bytes rowbinary_bytes records mode"
    {16384, 65536, 262144}.each do |frame_size|
      [{8192, 4}, {8192, 64}, {8192, 256}, {65536, 64}, {65536, 256}].each do |(n, marks)|
        part = File.join(root, "#{frame_size}-#{n}-#{marks}", "all_1_1_0")
        rows = Array.new(n) { |i| motif[i % motif.size] }
        CompactColumnarMarkFixture.ccm_write_part(part, "items", type, rows,
          rows_per_mark: n // marks, frame_bytes: frame_size)
        size = File.size(File.join(part, "data.bin"))
        physical_frames = (n // 8 * 191 + frame_size - 1) // frame_size
        {false, true}.each do |immutable|
          budget = CrystalClick::CompressedStreamBudget.read_default
          reader = CrystalClick::CompactBinaryBulkColumnReader.open(part, "items", type,
            transport_budget: budget, columnar: true)
          start = budget.charge_snapshot
          output = IO::Memory.new
          seen = 0
          profile = CrystalClick::ReadRowsProfile::Worker.new(0)
          CrystalClick::ReadRowsProfile.with_worker(profile) do
            reader.each_columnar_mark(0, marks, immutable: immutable) do |mark|
              raise "wrong batch size" unless mark.row_count == n // marks
              mark.write_row_binary(output)
              seen += 1
            end
          end
          decoded = budget.decoded_byte_count - start.decoded_bytes
          records = budget.record_count - start.records
          puts [frame_size, n, marks, size, profile.file_open_calls, profile.mmap_calls,
                profile.lz4_calls, decoded, output.size, records, immutable ? "immutable" : "strict"].join(" ")
          raise "RowBinary mismatch" unless seen == marks && output.to_slice == oracle(n)
          raise "unexpected mapping count" unless profile.mmap_calls == 1
          raise "unexpected file opens" unless profile.file_open_calls == (immutable ? 1 : marks)
          raise "unexpected file charge" unless budget.file_byte_count - start.file_bytes == size
          count, bytes = selected_frames(n, marks, frame_size)
          raise "unexpected frame work" unless profile.lz4_calls == count && decoded == bytes
          # Four physical lanes cost 13 records per mark, plus one
          # record per header for each full geometry pass.
          passes = immutable ? 1 : marks
          raise "unexpected geometry work" unless records == marks * 13 + passes * physical_frames
        end
      end
    end
  end
end

root = File.tempname("compact-cursor")
Dir.mkdir(root)
begin
  CompactFrameCursorProbe.run(root)
ensure
  FileUtils.rm_rf(root)
end
