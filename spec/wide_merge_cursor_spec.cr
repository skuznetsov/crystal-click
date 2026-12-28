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

class CrystalClick::WideMergeSink
  # Change the length lane before encoding, so the frame and file checksums
  # still cover exactly the bytes the reader sees.
  def set_length_for_spec(row : Int32, size : UInt64) : Nil
    IO::ByteFormat::LittleEndian.encode(size, @size_raw[row * sizeof(UInt64), sizeof(UInt64)])
  end
end

describe CrystalClick::WideMergeCursor do
  it "checks the uniform length product and a single different final length" do
    parent = File.tempname("wide-merge-uniform-length")
    Dir.mkdir(parent)
    begin
      limit = CrystalClick::WideMergeCursor::MAX_VALUE_FRAME_BYTES.to_u64
      # A product of two huge equal lengths can wrap to zero. A product
      # just beyond the mark cap fits UInt64 and must still be rejected.
      [1_u64 << 63, limit // 2 + 1].each_with_index do |size, i|
        part = File.join(parent, "invalid-#{i}")
        Dir.mkdir(part)
        CrystalClick::WideMergeSink.open(part, "pk", "v", 3) do |sink|
          2.times do |row|
            sink.append(row.to_u64, Bytes.empty)
            sink.set_length_for_spec(row, size)
          end
        end
        expect_raises(CrystalClick::CorruptPartError, /String granule exceeds 16 MiB/) do
          CrystalClick::WideMergeCursor.new(part, "pk", "v").close
        end
      end

      part = File.join(parent, "variable")
      Dir.mkdir(part)
      CrystalClick::WideMergeSink.open(part, "pk", "v", 8192) do |sink|
        8191.times { |row| sink.append(row.to_u64, "abc".to_slice) }
        sink.append(8191_u64, "defg".to_slice)
      end
      cursor = CrystalClick::WideMergeCursor.new(part, "pk", "v")
      begin
        8191.times { cursor.advance }
        cursor.value.should eq("defg".to_slice)
        cursor.advance
        cursor.done?.should be_true
      ensure
        cursor.close
      end
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "rejects wrapped and over-limit String totals before reading the value frame" do
    parent = File.tempname("wide-merge-length")
    Dir.mkdir(parent)
    begin
      limit = CrystalClick::WideMergeCursor::MAX_VALUE_FRAME_BYTES.to_u64
      # MAX + 1 wraps to zero. The payload is empty, so a wrapping sum
      # alone would admit the malformed mark. Also test two legal lengths
      # whose sum exceeds the cap without overflowing.
      [{UInt64::MAX, 1_u64}, {1_u64 << 63, 1_u64 << 63}, {limit // 2, limit // 2 + 1}].each_with_index do |sizes, i|
        part = File.join(parent, "stage-#{i}")
        Dir.mkdir(part)
        CrystalClick::WideMergeSink.open(part, "pk", "v", 8192) do |sink|
          8191.times { |row| sink.append(row.to_u64, Bytes.empty) }
          sink.set_length_for_spec(1, sizes[0])
          sink.set_length_for_spec(8190, sizes[1])
        end
        expect_raises(CrystalClick::CorruptPartError, /String granule exceeds 16 MiB/) do
          CrystalClick::WideMergeCursor.new(part, "pk", "v").close
        end
      end
    ensure
      FileUtils.rm_rf(parent)
    end
  end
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
      PartDirectory.open(File.dirname(file)) do |directory, _|
        read_observed_metadata(directory, File.basename(file), info)
      end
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

describe CrystalClick::WideMergeCursor do
  it "checks late mark and index changes when the streaming cursor reaches EOF" do
    parent = File.tempname("crystal-click-wide-merge-stream-metadata")
    Dir.mkdir(parent)
    begin
      # Both targets lie beyond the initial File read buffer, even if the
      # runtime buffers the first mark and index reads during initialization.
      marks = 5000
      CrystalClick::WideMergeSink.open(parent, "pk", "payload", 1) do |sink|
        marks.times { |i| sink.append(i.to_u64, Bytes.empty) }
      end
      mark_name = "#{CrystalClick::StreamName.hash("pk")}.mrk2"
      targets = [
        # The non-sentinel decompressed offset is covered by the mark hash.
        {mark_name, (marks - 1) * CrystalClick::WidePart::MARK_SIZE + 8, /mark hash or record count/},
        {"primary.idx", marks * sizeof(UInt64), /primary index final key/},
      ]

      targets.each do |name, offset, error|
        path = File.join(parent, name)
        original_size = File.size(path)
        offset.should be > IO::DEFAULT_BUFFER_SIZE
        cursor = CrystalClick::WideMergeCursor.new(parent, "pk", "payload")
        begin
          File.open(path, "r+b") do |io|
            io.seek(offset, IO::Seek::Set)
            byte = io.read_byte.not_nil!
            io.seek(offset, IO::Seek::Set)
            io.write_byte(byte ^ 1_u8)
          end
          File.size(path).should eq(original_size)
          (marks - 1).times { cursor.advance }
          cursor.mark_index.should eq(marks - 1)
          cursor.key.should eq((marks - 1).to_u64)
          expect_raises(CrystalClick::CorruptPartError, error) { cursor.advance }
          cursor.done?.should be_false
        ensure
          cursor.close
          # Restore the same inode before testing the next lane.
          File.open(path, "r+b") do |io|
            io.seek(offset, IO::Seek::Set)
            byte = io.read_byte.not_nil!
            io.seek(offset, IO::Seek::Set)
            io.write_byte(byte ^ 1_u8)
          end
        end
      end
    ensure
      FileUtils.rm_rf(parent)
    end
  end
end

{% if flag?(:unix) %}
  describe CrystalClick::WideMergeCursor do
    it "observes same-path replacements across independent inspections and cursors" do
      parent = File.tempname("crystal-click-wide-merge-churn")
      Dir.mkdir(parent)
      begin
        part = write_cursor_test_part(parent, "all_1_5_1")
        files = [
          {"count.txt", 0},
          {"serialization.json", 0},
          {"checksums.txt", -1},
          {"#{CrystalClick::StreamName.hash("pk")}.mrk2", 8},
          {"primary.idx", 0},
        ]
        replacement = File.join(parent, "replacement")
        files.each do |name, offset|
          path = File.join(part, name)
          original = writable_file_bytes(path)
          changed = original.dup
          changed[offset] ^= 1_u8
          2.times do
            CrystalClick::WideMergeCursor.inspect_part(part, "pk", "payload").should eq(5_u64)
            before = File.info(path, follow_symlinks: false)
            File.write(replacement, changed)
            File.rename(replacement, path)
            File.info(path, follow_symlinks: false).same_file?(before).should be_false
            File.size(path).should eq(original.size)
            expect_raises(CrystalClick::Error) do
              CrystalClick::WideMergeCursor.inspect_part(part, "pk", "payload")
            end
            expect_raises(CrystalClick::Error) do
              CrystalClick::WideMergeCursor.new(part, "pk", "payload").close
            end
            File.write(replacement, original)
            File.rename(replacement, path)
            cursor = CrystalClick::WideMergeCursor.new(part, "pk", "payload")
            begin
              5.times { cursor.advance }
              cursor.done?.should be_true
            ensure
              cursor.close
            end
          end
        end
      ensure
        FileUtils.rm_rf(parent)
      end
    end
  end
{% end %}

{% if flag?(:unix) %}
  class CrystalClick::WideMergeCursor
    # Mutate deterministically between layout inspection and cursor binding.
    def self.bind_metadata_for_spec(path : String, &)
      pending = PendingMetadata.new
      size = File.size(path).to_u64
      begin
        PartDirectory.open(File.dirname(path)) do |directory, _|
          inspection_stream(directory, File.basename(path), size, pending).close
        end
        yield
        pending.open(path, size)
      ensure
        pending.close
      end
    end
  end

  describe CrystalClick::WideMergeCursor do
    it "rechecks size, identity and bytes before binding a small inspected stream" do
      dir = File.tempname("wide-merge-rebind")
      Dir.mkdir(dir)
      begin
        path = File.join(dir, "primary.idx")
        original = "a" * 4096
        File.write(path, original)
        io = CrystalClick::WideMergeCursor.bind_metadata_for_spec(path) { }
        begin
          io.should be_a(IO::Memory)
          io.gets_to_end.should eq(original)
        ensure
          io.close
        end
        expect_raises(CrystalClick::CorruptPartError, /changed after inspection/) do
          CrystalClick::WideMergeCursor.bind_metadata_for_spec(path) { File.write(path, "b" * 4096) }
        end
        File.write(path, original)
        expect_raises(CrystalClick::CorruptPartError, /replaced after inspection/) do
          CrystalClick::WideMergeCursor.bind_metadata_for_spec(path) do
            File.rename(path, path + ".old")
            File.write(path, original)
          end
        end
        expect_raises(CrystalClick::CorruptPartError, /replaced after inspection/) do
          CrystalClick::WideMergeCursor.bind_metadata_for_spec(path) { File.write(path, original + "x") }
        end
        large = CrystalClick::WideMergeCursor.bind_metadata_for_spec(path) { }
        begin
          large.should be_a(File)
          large.gets_to_end.should eq(original + "x")
        ensure
          large.close
        end
        File.write(path, original)
        expect_raises(CrystalClick::CorruptPartError, /replaced after inspection/) do
          CrystalClick::WideMergeCursor.bind_metadata_for_spec(path) do
            File.delete(path)
            File.symlink(path + ".old", path)
          end
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end
{% end %}

{% if flag?(:unix) %}
  private class CursorChangingIndexDuringDataOpen < CrystalClick::WideMergeCursor
    private def open_data_files : Nil
      super
      index = File.join(@layout.path, "primary.idx")
      File.open(index, "r+b") { |file| file.write_byte(0xff_u8) }
    end
  end

  describe CrystalClick::WideMergeCursor do
    it "rejects index changes while opening the data lanes" do
      parent = File.tempname("wide-merge-open-change")
      Dir.mkdir(parent)
      begin
        part = write_cursor_test_part(parent, "all_1_5_1")
        expect_raises(CrystalClick::CorruptPartError, /changed after inspection/) do
          CursorChangingIndexDuringDataOpen.new(part, "pk", "payload").close
        end
      ensure
        FileUtils.rm_rf(parent)
      end
    end
  end
{% end %}

{% if flag?(:unix) %}
  private class CursorChangingDataDuringOpen < CrystalClick::WideMergeCursor
    private def open_data_files : Nil
      super
      key = File.join(@layout.path, "#{CrystalClick::StreamName.hash("pk")}.bin")
      File.open(key, "r+b") do |file|
        first = file.read_byte.not_nil!
        file.rewind
        file.write_byte(first ^ 1_u8)
      end
    end
  end

  describe CrystalClick::WideMergeCursor do
    it "does not snapshot data before all lanes have opened" do
      parent = File.tempname("wide-merge-data-change")
      Dir.mkdir(parent)
      begin
        part = File.join(parent, "all_1_1_0")
        CrystalClick::WidePartWriter.write_uint64_string_pair(part, "pk", Slice[1_u64], "payload", Slice["one"])
        expect_raises(CrystalClick::CorruptPartError) do
          CursorChangingDataDuringOpen.new(part, "pk", "payload").close
        end
      ensure
        FileUtils.rm_rf(parent)
      end
    end
  end
{% end %}

class CrystalClick::WideMergeCursor
  def self.inspect_directory_for_spec(path : String, &)
    PartDirectory.open(path) do |directory, names|
      yield
      directory.info("count.txt").size
    end
  end
end

describe CrystalClick::WideMergeCursor do
  it "rejects an identical replacement directory before finishing an inspection" do
    parent = File.tempname("wide-merge-directory-swap")
    Dir.mkdir(parent)
    begin
      path = write_cursor_test_part(parent, "all_1_5_1")
      replacement = write_cursor_test_part(parent, "all_2_6_1")
      CrystalClick::WideMergeCursor.inspect_directory_for_spec(path) { }.should eq(1)
      expect_raises(CrystalClick::CorruptPartError, /directory changed/) do
        CrystalClick::WideMergeCursor.inspect_directory_for_spec(path) do
          File.rename(path, path + ".old")
          File.rename(replacement, path)
        end
      end
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "only shares the expected schema across inspections and cursors" do
    parent = File.tempname("wide-merge-schema")
    Dir.mkdir(parent)
    begin
      path = write_cursor_test_part(parent, "all_1_5_1")
      schema = CrystalClick::WideMergeCursor::Schema.new("pk", "payload")
      CrystalClick::WideMergeCursor.inspect_part(path, schema).should eq(5_u64)
      CrystalClick::WideMergeCursor.new(path, schema).close
      different = CrystalClick::WideMergeCursor::Schema.new("pk", "payload2")
      expect_raises(CrystalClick::CorruptPartError) { CrystalClick::WideMergeCursor.new(path, different).close }
      meta = File.join(path, "columns_substreams.txt")
      original = File.read(meta)
      File.write(meta, original.sub("payload", "payloae"))
      File.size(meta).should eq(original.bytesize)
      expect_raises(CrystalClick::CorruptPartError) { CrystalClick::WideMergeCursor.inspect_part(path, schema) }
      expect_raises(CrystalClick::CorruptPartError) { CrystalClick::WideMergeCursor.new(path, schema).close }
      File.write(meta, original)
      CrystalClick::WideMergeCursor.inspect_part(path, schema).should eq(5_u64)
    ensure
      FileUtils.rm_rf(parent)
    end
  end
end
