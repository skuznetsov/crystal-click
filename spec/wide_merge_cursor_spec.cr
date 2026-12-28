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

class CrystalClick::WideMergeCursor
  def value_is_borrowed_for_spec? : Bool
    CrystalClick::LZ4.overlapping_buffers?(@compressed, @value_raw)
  end

  def literal_payload_for_spec(frame : Bytes, size : Int32) : Bytes?
    borrow_literal_payload(frame, size)
  end
end

describe CrystalClick::WideMergeCursor do
  it "borrows only exact final literals and switches back to owned storage for matches" do
    parent = File.tempname("crystal-click-merge-literal")
    Dir.mkdir(parent)
    stage = File.join(parent, "part")
    Dir.mkdir(stage)
    random = Random.new(662)
    values = [1, 14, 15, 16, 269, 270, 271, 525, 4095, 8192].map do |size|
      bytes = Bytes.new(size)
      random.random_bytes(bytes)
      bytes
    end
    values << Bytes.new(65_536, 0x21_u8) << Bytes.empty << Bytes[0xfe_u8]
    begin
      CrystalClick::WideMergeSink.open(stage, "pk", "payload", 1) do |sink|
        values.each_with_index { |value, i| sink.append(i.to_u64, value) }
      end
      cursor = CrystalClick::WideMergeCursor.new(stage, "pk", "payload")
      begin
        values.each_with_index do |value, i|
          cursor.value.should eq(value)
          cursor.value_is_borrowed_for_spec?.should eq(!value.empty? && value.size != 65_536)
          unless value.empty?
            frame = CrystalClick::PartWriterInfrastructure::StreamEncoding.encode_lz4_frame(value)
            cursor.literal_payload_for_spec(frame, value.size).should eq(value)
            cursor.literal_payload_for_spec(frame[0, frame.size - 1], value.size).should be_nil
            cursor.literal_payload_for_spec(frame, value.size + 1).should be_nil
            # Each byte of the token and length extension is significant.
            (CrystalClick::CompressedBlock::FRAME_HEADER_SIZE...frame.size - value.size).each do |pos|
              frame[pos] ^= 1_u8
              cursor.literal_payload_for_spec(frame, value.size).should be_nil
              frame[pos] ^= 1_u8
            end
          end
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
end

class CrystalClick::WideMergeCursor
  def self.read_ahead_for_spec(size)
    ReadAhead.new(size)
  end
end

describe CrystalClick::WideMergeCursor do
  it "bounds sequential advice, clips the last request and stops on refusal" do
    size = 32_u64 * 1024 * 1024 + 37
    ahead = CrystalClick::WideMergeCursor.read_ahead_for_spec(size)
    pos = 0_i64
    (1..33).each do |mb|
      finish = {mb.to_u64 * 1024 * 1024, size}.min
      ahead.through(finish) do |offset, length|
        offset.should eq(pos)
        (1..262144).should contain(length)
        pos += length
        0
      end
      pos.should be <= {size, finish + 8_u64 * 1024 * 1024}.min.to_i64
      pos.should be >= finish.to_i64
    end
    pos.should eq(size.to_i64)
    ahead.through(size) { raise "redundant advice" }

    refused = CrystalClick::WideMergeCursor.read_ahead_for_spec(size)
    calls = 0
    3.times do |i|
      refused.through(i.to_u64 + 1) { calls += 1; 22 }
    end
    calls.should eq(1)
    {0_u64, 1024_u64, UInt64::MAX}.each do |bytes|
      CrystalClick::WideMergeCursor.read_ahead_for_spec(bytes).through(1_u64) { raise "unexpected advice" }
    end
  end
end

describe CrystalClick::WideMergeCursor do
  it "detects late corruption past the read-ahead window on a large String lane" do
    parent = File.tempname("wide-merge-ahead-corrupt")
    Dir.mkdir(parent)
    begin
      # Each mark exceeds the match encoder's limit, so even repetitive
      # content produces a physical lane above the advice threshold.
      payload = Bytes.new(7 * 1024 * 1024, 0x61_u8)
      CrystalClick::WideMergeSink.open(parent, "pk", "v", 1) do |sink|
        5.times { |i| sink.append(i.to_u64, payload) }
      end
      lane = File.join(parent, CrystalClick::StreamName.hash("v") + ".bin")
      File.size(lane).should be > 32 * 1024 * 1024
      cursor = CrystalClick::WideMergeCursor.new(parent, "pk", "v")
      begin
        File.open(lane, "r+b") do |io|
          io.seek(-1, IO::Seek::End)
          io.write_byte(0x62_u8)
        end
        3.times do
          cursor.value.should eq(payload)
          cursor.advance
        end
        expect_raises(CrystalClick::CorruptPartError, /compressed frame checksum/) { cursor.advance }
        cursor.done?.should be_false
      ensure
        cursor.close
      end
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "checks the entire mark grid and index on both sides of the small-file limit" do
    parent = File.tempname("crystal-click-wide-merge-index")
    Dir.mkdir(parent)
    begin
      {169, 170, 511, 512}.each do |n|
        part = File.join(parent, n.to_s)
        Dir.mkdir(part)
        CrystalClick::WideMergeSink.open(part, "pk", "payload", 1) do |sink|
          n.times { |i| sink.append(i.to_u64, Bytes.empty) }
        end
        CrystalClick::WideMergeCursor.inspect_part(part, "pk", "payload").should eq(n.to_u64)
        {"primary.idx", "#{CrystalClick::StreamName.hash("pk")}.mrk2"}.each do |name|
          file = File.join(part, name)
          bytes = writable_file_bytes(file)
          bytes[-1] ^= 1_u8
          File.write(file, bytes)
          expect_raises(CrystalClick::CorruptPartError) do
            CrystalClick::WideMergeCursor.inspect_part(part, "pk", "payload")
          end
          bytes[-1] ^= 1_u8
          File.write(file, bytes)
        end
      end
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "rejects replaced, truncated, extended and same-size corrupt metadata on a fresh inspection" do
    parent = File.tempname("crystal-click-wide-merge-metadata")
    Dir.mkdir(parent)
    begin
      part = write_cursor_test_part(parent, "all_1_5_1")
      {"count.txt", "serialization.json", "checksums.txt", "columns.txt", "columns_substreams.txt",
       "default_compression_codec.txt", "metadata_version.txt", "primary.idx",
       "#{CrystalClick::StreamName.hash("pk")}.mrk2"}.each do |name|
        file = File.join(part, name)
        saved = File.join(parent, "saved")
        original = File.read(file)
        CrystalClick::WideMergeCursor.inspect_part(part, "pk", "payload").should eq(5_u64)
        File.rename(file, saved)
        File.symlink(saved, file)
        expect_raises(CrystalClick::CorruptPartError) do
          CrystalClick::WideMergeCursor.inspect_part(part, "pk", "payload")
        end
        File.delete(file)
        File.rename(saved, file)
        {original.byte_slice(0, original.bytesize - 1), original + "0", "7" + original.byte_slice(1)}.each do |changed|
          File.write(file, changed)
          expect_raises(CrystalClick::Error) do
            CrystalClick::WideMergeCursor.inspect_part(part, "pk", "payload")
          end
        end
        File.write(file, original)
      end
      File.write(File.join(part, "checksums.txt"), "a" * (CrystalClick::EmbeddedMergeTreeTable::MAX_CHECKSUMS_BYTES + 1).to_i)
      expect_raises(CrystalClick::CorruptPartError, /embedded limit/) do
        CrystalClick::WideMergeCursor.inspect_part(part, "pk", "payload")
      end
    ensure
      FileUtils.rm_rf(parent)
    end
  end
end

{% if flag?(:unix) %}
  class CrystalClick::WideMergeCursor
    def self.read_observed_metadata_for_spec(file : String, info : File::Info)
      read_observed_metadata(file, info)
    end
  end

  describe CrystalClick::WideMergeCursor do
    it "rejects a different inode with identical contents between inspection and opening" do
      parent = File.tempname("crystal-click-wide-merge-replace")
      Dir.mkdir(parent)
      begin
        file = File.join(parent, "count.txt")
        File.write(file, "5")
        observed = File.info(file, follow_symlinks: false)
        File.rename(file, file + ".old")
        File.write(file, "5")
        expect_raises(CrystalClick::CorruptPartError, /changed/) do
          CrystalClick::WideMergeCursor.read_observed_metadata_for_spec(file, observed)
        end
        File.delete(file)
        File.symlink(file + ".old", file)
        expect_raises(CrystalClick::CorruptPartError) do
          CrystalClick::WideMergeCursor.read_observed_metadata_for_spec(file, observed)
        end
      ensure
        FileUtils.rm_rf(parent)
      end
    end
  end
{% end %}
