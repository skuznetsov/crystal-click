require "./spec_helper"
require "../src/crystal-click/internal/wide_merge_sink"

describe CrystalClick::WideMergeSink do
  it "rejects the last output before touching streams and permits unrelated entries" do
    stage = File.tempname("crystal-click-wide-merge-last-output")
    Dir.mkdir(stage)
    begin
      expect_raises(ArgumentError, /stage/) do
        CrystalClick::WideMergeSink.open(File.join(stage, "missing", ".."), "pk", "payload", 1) { fail "invalid stage" }
      end
      File.write(File.join(stage, "checksums.txt"), "existing checksum")
      File.write(File.join(stage, "unrelated"), "keep")
      expect_raises(ArgumentError, /output already exists/) do
        CrystalClick::WideMergeSink.open(stage, "pk", "payload", 1) { fail "unexpected writer callback" }
      end
      Dir.children(stage).sort.should eq(["checksums.txt", "unrelated"])
      File.read(File.join(stage, "checksums.txt")).should eq("existing checksum")
      File.delete(File.join(stage, "checksums.txt"))
      CrystalClick::WideMergeSink.open(stage, "pk", "payload", 1) do |sink|
        sink.append(1_u64, "value".to_slice)
      end
      File.read(File.join(stage, "unrelated")).should eq("keep")
      File.read(File.join(stage, "count.txt")).should eq("1")
    ensure
      FileUtils.rm_rf(stage)
    end
  end

  it "preserves metadata created during the callback" do
    stage = File.tempname("crystal-click-wide-merge-metadata-race")
    Dir.mkdir(stage)
    begin
      count = File.join(stage, "count.txt")
      expect_raises(ArgumentError, /output already exists/) do
        CrystalClick::WideMergeSink.open(stage, "pk", "payload", 1) do |sink|
          sink.append(1_u64, "value".to_slice)
          File.write(count, "sentinel")
        end
      end
      File.read(count).should eq("sentinel")
    ensure
      FileUtils.rm_rf(stage)
    end
  end

  it "preserves checksum symlinks created during the callback" do
    parent = File.tempname("crystal-click-wide-merge-link-race")
    Dir.mkdir(parent)
    begin
      [false, true].each do |target_exists|
        stage = File.join(parent, target_exists.to_s)
        Dir.mkdir(stage)
        target = File.join(parent, "target-#{target_exists}")
        File.write(target, "victim") if target_exists
        checksum = File.join(stage, "checksums.txt")
        expect_raises(ArgumentError, /output already exists/) do
          CrystalClick::WideMergeSink.open(stage, "pk", "payload", 1) do |sink|
            sink.append(1_u64, "value".to_slice)
            File.symlink(target, checksum)
          end
        end
        File.symlink?(checksum).should be_true
        File.readlink(checksum).should eq(target)
        if target_exists
          File.read(target).should eq("victim")
        else
          File.exists?(target).should be_false
        end
      end
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "rejects a stage directory replaced during the callback" do
    parent = File.tempname("crystal-click-wide-merge-stage-race")
    Dir.mkdir(parent)
    stage = File.join(parent, "stage")
    replacement = File.join(parent, "replacement")
    Dir.mkdir(stage)
    Dir.mkdir(replacement)
    File.write(File.join(replacement, "unrelated"), "keep")
    begin
      expect_raises(ArgumentError, /stage/) do
        CrystalClick::WideMergeSink.open(stage, "pk", "payload", 1) do |sink|
          sink.append(1_u64, "value".to_slice)
          File.rename(stage, File.join(parent, "original"))
          File.rename(replacement, stage)
        end
      end
      Dir.children(stage).should eq(["unrelated"])
      File.read(File.join(stage, "unrelated")).should eq("keep")
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "rejects a dangling output link before creating any streams" do
    stage = File.tempname("crystal-click-wide-merge-dangling")
    Dir.mkdir(stage)
    begin
      File.symlink("absent", File.join(stage, "count.txt"))
      expect_raises(ArgumentError, /output already exists/) do
        CrystalClick::WideMergeSink.open(stage, "pk", "payload", 1) { fail "unexpected writer callback" }
      end
      Dir.children(stage).should eq(["count.txt"])
    ensure
      FileUtils.rm_rf(stage)
    end
  end

  it "streams a reader-compatible String part with binary and all-empty marks" do
    parent = File.tempname("crystal-click-wide-merge-sink")
    Dir.mkdir(parent)
    stage = File.join(parent, "stage")
    Dir.mkdir(stage)
    borrowed = Bytes[0_u8, 255_u8, 0x41_u8]
    expected_binary = Bytes[0_u8, 255_u8, 0x41_u8]

    begin
      CrystalClick::WideMergeSink.open(stage, "pk", "payload", 3) do |sink|
        sink.append(2_u64, "alpha".to_slice)
        sink.append(4_u64, borrowed)
        borrowed[0] = 0x7f_u8
        sink.append(8_u64, "tail".to_slice)
        sink.append(9_u64, Bytes.empty)
        sink.append(12_u64, Bytes.empty)
        sink.rows.should eq(5_u64)
      end

      key_part = CrystalClick::WidePart.open(stage, "pk")
      value_part = CrystalClick::WidePart.open_typed(stage, "payload")
      key_part.row_count.should eq(5_u64)
      value_part.row_count.should eq(5_u64)
      key_part.mark_row_counts.should eq([3_u64, 2_u64])
      value_part.mark_row_counts.should eq([3_u64, 2_u64])
      key_part.read_uint64_mark_range("pk", 0, 2).should eq([2_u64, 4_u64, 8_u64, 9_u64, 12_u64])
      value_part.read_string_mark_range("payload", 0, 2).map(&.to_slice.to_a).should eq([
        "alpha".to_slice.to_a,
        expected_binary.to_a,
        "tail".to_slice.to_a,
        Bytes.empty.to_a,
        Bytes.empty.to_a,
      ])

      checksums = CrystalClick::PartChecksums.open(stage)
      checksums.entries.each_key do |name|
        checksums.validate_selected_entries(stage, name)
      end
      index = CrystalClick::PrimaryKeyIndex.open(stage, 2, checksums)
      index.keys.should eq([2_u64, 9_u64, 12_u64])
      File.read(File.join(stage, "count.txt")).should eq("5")
      File.read(File.join(stage, "columns.txt")).should eq(
        "columns format version: 1\n2 columns:\n`pk` UInt64\n`payload` String\n"
      )
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "flushes before the 16 MiB payload bound and closes files after an error" do
    parent = File.tempname("crystal-click-wide-merge-sink-bounds")
    Dir.mkdir(parent)
    stage = File.join(parent, "stage")
    Dir.mkdir(stage)
    large = Bytes.new(8 * 1024 * 1024, 0x61_u8)
    sink_ref : CrystalClick::WideMergeSink? = nil

    begin
      CrystalClick::WideMergeSink.open(stage, "pk", "payload", 10) do |sink|
        sink_ref = sink
        sink.append(1_u64, large)
        sink.append(2_u64, large)
        sink.append(3_u64, Bytes[0x62_u8])
        sink.rows.should eq(3_u64)
      end

      key_part = CrystalClick::WidePart.open(stage, "pk")
      value_part = CrystalClick::WidePart.open_typed(stage, "payload")
      key_part.mark_row_counts.should eq([2_u64, 1_u64])
      value_part.mark_row_counts.should eq([2_u64, 1_u64])
      large_values = value_part.read_string_mark_range("payload", 0, 1)
      large_values.size.should eq(2)
      large_values[0].to_slice.should eq(large)
      large_values[1].to_slice.should eq(large)
      value_part.read_string_mark_range("payload", 1, 1).should eq(["b"])
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "uses matching LZ4 frames for repeated lengths and payload bytes" do
    parent = File.tempname("crystal-click-wide-merge-sink-compression")
    Dir.mkdir(parent)
    stage = File.join(parent, "stage")
    Dir.mkdir(stage)
    repeated = Bytes.new(1024, 0x61_u8)

    begin
      CrystalClick::WideMergeSink.open(stage, "pk", "payload", 1000) do |sink|
        1000.times do |row|
          sink.append(row.to_u64, repeated)
        end
      end

      size_file = File.join(stage, "#{CrystalClick::StreamName.hash("payload.size")}.bin")
      value_file = File.join(stage, "#{CrystalClick::StreamName.hash("payload")}.bin")
      File.size(size_file).should be < 8_i64 * 1000_i64
      File.size(value_file).should be < 1024_i64 * 1000_i64
      decoded = CrystalClick::WidePart.open_typed(stage, "payload").read_string_mark_range("payload", 0, 1)
      decoded.size.should eq(1000)
      decoded.each { |value| value.to_slice.should eq(repeated) }
    ensure
      FileUtils.rm_rf(parent)
    end
  end

  it "rejects oversized rows and descending keys while closing opened files" do
    parent = File.tempname("crystal-click-wide-merge-sink-errors")
    Dir.mkdir(parent)
    stage = File.join(parent, "stage")
    Dir.mkdir(stage)
    sink_ref : CrystalClick::WideMergeSink? = nil

    begin
      expect_raises(ArgumentError) do
        CrystalClick::WideMergeSink.open(stage, "pk", "payload", 2) do |sink|
          sink_ref = sink
          sink.append(4_u64, "ok".to_slice)
          sink.append(3_u64, "descending".to_slice)
        end
      end
      expect_raises(ArgumentError) { sink_ref.not_nil!.append(5_u64, Bytes.empty) }

      FileUtils.rm_rf(stage)
      Dir.mkdir(stage)
      sink_ref = nil
      oversized = Bytes.new(16 * 1024 * 1024 + 1, 0_u8)
      expect_raises(ArgumentError) do
        CrystalClick::WideMergeSink.open(stage, "pk", "payload", 2) do |sink|
          sink_ref = sink
          sink.append(1_u64, oversized)
        end
      end
      expect_raises(ArgumentError) { sink_ref.not_nil!.append(2_u64, Bytes.empty) }
    ensure
      FileUtils.rm_rf(parent)
    end
  end
end

describe CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace do
  it "isolates writer state and returns exact frame lengths after shrinking or switching lanes" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    scratch = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    second = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    random = Random.new(17)
    noise = Bytes.new(180_013)
    random.random_bytes(noise)
    periodic = Bytes.new(65_536) { |i| (i % 251).to_u8 }
    {noise, periodic, Bytes[1_u8], periodic[0, 4096], noise[0, 4097], noise}.each do |raw|
      expected = encoding.encode_lz4_match_frame(raw)
      borrowed = encoding.encode_lz4_match_frame(raw, scratch)
      encoding.encode_lz4_frame(periodic, second)
      borrowed.should eq(expected)
      CrystalClick::CompressedBlock.decode_all(borrowed).should eq(raw)
      borrowed.fill(0xaa_u8)
      encoding.encode_lz4_frame(raw, scratch).should eq(encoding.encode_lz4_frame(raw))
    end
    earlier = encoding.encode_lz4_frame(periodic, scratch)
    expect_raises(ArgumentError, /overlaps/) do
      encoding.encode_lz4_match_frame(earlier[0, 4096], scratch)
    end
  end
end
