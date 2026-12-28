require "./spec_helper"
require "../src/crystal-click/internal/wide_merge_cursor"
require "../src/crystal-click/internal/wide_merge_sink"

private def write_cursor_test_part(parent : String, name : String) : String
  keys = Slice[1_u64, 1_u64, 8_u64, 9_u64, UInt64::MAX]
  binary = String.new(Bytes[0_u8, 255_u8, 65_u8])
  values = [binary, "middle", "", "", "last"]
  part = File.join(parent, name)
  CrystalClick::WidePartWriter.write_uint64_string_pair(
    part,
    "pk",
    keys,
    "payload",
    values.to_unsafe.to_slice(values.size),
    rows_per_mark: 2
  )
end

describe CrystalClick::WideMergeCursor do
  it "reads writer-produced UInt64/String marks including an all-empty String mark" do
    parent = File.tempname("crystal-click-wide-merge-cursor")
    Dir.mkdir(parent)
    part = write_cursor_test_part(parent, "stage_10_20_1")

    begin
      CrystalClick::WideMergeCursor.inspect_part(part, "pk", "payload").should eq(5_u64)
      cursor = CrystalClick::WideMergeCursor.new(part, "pk", "payload")
      begin
        cursor.rows.should eq(5_u64)
        cursor.done?.should be_false

        keys = [1_u64, 1_u64, 8_u64, 9_u64, UInt64::MAX]
        values = [
          Bytes[0_u8, 255_u8, 65_u8],
          "middle".to_slice,
          Bytes.empty,
          Bytes.empty,
          "last".to_slice,
        ]
        mark_indices = [0, 0, 1, 1, 2]
        mark_offsets = [0_u64, 1_u64, 0_u64, 1_u64, 0_u64]
        mark_rows = [2, 2, 2, 2, 1]

        keys.each_with_index do |key, row|
          cursor.key.should eq(key)
          cursor.value.to_a.should eq(values[row].to_a)
          cursor.mark_index.should eq(mark_indices[row])
          cursor.mark_row_offset.should eq(mark_offsets[row])
          cursor.mark_rows.should eq(mark_rows[row])
          cursor.advance
        end

        cursor.done?.should be_true
      ensure
        cursor.close
      end
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "follows early marks flushed at the 16 MiB String cap" do
    parent = File.tempname("crystal-click-wide-merge-cursor-cap")
    Dir.mkdir(parent)
    part = File.join(parent, "stage")
    Dir.mkdir(part)
    large = Bytes.new(8 * 1024 * 1024, 0x61_u8)

    begin
      CrystalClick::WideMergeSink.open(part, "pk", "payload", 10) do |sink|
        sink.append(4_u64, large)
        sink.append(5_u64, large)
        sink.append(6_u64, Bytes[0x62_u8])
      end

      cursor = CrystalClick::WideMergeCursor.new(part, "pk", "payload")
      begin
        cursor.mark_rows.should eq(2)
        cursor.key.should eq(4_u64)
        cursor.value.size.should eq(large.size)
        cursor.advance
        cursor.mark_row_offset.should eq(1_u64)
        cursor.value.size.should eq(large.size)
        cursor.advance
        cursor.mark_index.should eq(1)
        cursor.mark_row_offset.should eq(0_u64)
        cursor.mark_rows.should eq(1)
        cursor.key.should eq(6_u64)
        cursor.value.should eq(Bytes[0x62_u8])
        cursor.advance
        cursor.done?.should be_true
      ensure
        cursor.close
      end
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "checks frame checksums while streaming and leaves inventory inspection bounded" do
    parent = File.tempname("crystal-click-wide-merge-cursor-corrupt")
    Dir.mkdir(parent)
    part = write_cursor_test_part(parent, "stage_1_2_3")

    begin
      data_path = File.join(part, "#{CrystalClick::StreamName.hash("pk")}.bin")
      File.open(data_path, "r+b") do |io|
        original = io.read_byte.not_nil!
        io.seek(0, IO::Seek::Set)
        io.write_byte(original ^ 1_u8)
      end

      CrystalClick::WideMergeCursor.inspect_part(part, "pk", "payload").should eq(5_u64)
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::WideMergeCursor.new(part, "pk", "payload")
      end
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "rejects mark metadata whose checksummed row grid was changed" do
    parent = File.tempname("crystal-click-wide-merge-cursor-marks")
    Dir.mkdir(parent)
    part = write_cursor_test_part(parent, "all_1_5_1")

    begin
      mark_path = File.join(part, "#{CrystalClick::StreamName.hash("pk")}.mrk2")
      File.open(mark_path, "r+b") do |io|
        io.seek(16, IO::Seek::Set)
        io.write(Bytes[1_u8])
      end

      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::WideMergeCursor.inspect_part(part, "pk", "payload")
      end
    ensure
      FileUtils.rm_rf(parent)
    end
  end
end
