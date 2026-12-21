require "./spec_helper"
require "file_utils"
require "../scripts/support/compact_columnar_mark_fixture"

include CompactColumnarMarkFixture

private def immutable_scan_rows(type : CrystalClick::BinaryDataType)
  (1_u64..16_u64).map do |value|
    CrystalClick::BinaryValue.array(type, [CrystalClick::BinaryValue.uint64(value)])
  end.to_a
end

private def immutable_scan_open(path : String, type : CrystalClick::BinaryDataType)
  limits = CrystalClick::CompressedStreamLimits.new
  budget = CrystalClick::CompressedStreamBudget.new(limits)
  reader = CrystalClick::CompactBinaryBulkColumnReader.open(
    path, "items", type, transport_limits: limits, transport_budget: budget, columnar: true)
  {reader, budget}
end

describe "Immutable Compact columnar scans" do
  it "charges geometry once per invocation and keeps nested scans and retained results independent" do
    root = File.tempname("compact-immutable-scan-")
    part = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
      rows = immutable_scan_rows(type)
      ccm_write_part(part, "items", type, rows, frame_bytes: 4096)
      physical = CrystalClick::CompactPartPhysicalContext.open(part)
      physical.frame_index.frames.size.should eq(1)
      frames = physical.frame_index.frames.size
      strict, strict_budget = immutable_scan_open(part, type)
      reader, budget = immutable_scan_open(part, type)
      strict_before = strict_budget.charge_snapshot
      strict.each_columnar_mark(0, 2) { |_| }
      strict_records = strict_budget.record_count - strict_before.records
      explicit, explicit_budget = immutable_scan_open(part, type)
      explicit_before = explicit_budget.charge_snapshot
      explicit.each_columnar_mark(0, 2, immutable: false) { |_| }
      (explicit_budget.record_count - explicit_before.records).should eq(strict_records)
      explicit_budget.charge_snapshot.should eq(strict_budget.charge_snapshot)
      expect_raises(CrystalClick::UnsupportedFormatError) do
        non_columnar = CrystalClick::CompactBinaryBulkColumnReader.open(part, "items", type)
        non_columnar.each_columnar_mark(0, 0, immutable: true) { raise "unexpected yield" }
      end

      before = budget.charge_snapshot
      retained = [] of CrystalClick::CompactColumnarMark
      nested = IO::Memory.new
      reader.each_columnar_mark(0, 2, immutable: true) do |mark|
        if retained.empty?
          inner_before = budget.charge_snapshot
          reader.each_columnar_mark(2, 1, immutable: true) { |inner| inner.write_row_binary(nested) }
          (budget.file_byte_count - inner_before.file_bytes).should eq(File.size(physical.data_path))
        end
        retained << mark
      end
      # Remove the independent nested invocation from the outer counters.
      outer_records = budget.record_count - before.records
      nested_reader, nested_budget = immutable_scan_open(part, type)
      nested_start = nested_budget.charge_snapshot
      nested_reader.each_columnar_mark(2, 1, immutable: true) { |_| }
      nested_records = nested_budget.record_count - nested_start.records
      (strict_records - (outer_records - nested_records)).should eq(frames.to_i64)
      expected = IO::Memory.new
      rows.first(4).each { |row| expected.write(CrystalClick::BinaryValueCodec.encode_value(row)) }
      GC.collect
      actual = IO::Memory.new
      retained.each { |mark| mark.write_row_binary(actual) }
      actual.to_slice.should eq(expected.to_slice)
      expected_nested = IO::Memory.new
      rows[4, 2].each { |row| expected_nested.write(CrystalClick::BinaryValueCodec.encode_value(row)) }
      nested.to_slice.should eq(expected_nested.to_slice)
      empty_before = budget.charge_snapshot
      reader.each_columnar_mark(reader.mark_count, 0, immutable: true) { raise "empty scan yielded" }
      budget.charge_snapshot.should eq(empty_before)
      expect_raises(ArgumentError) { reader.each_columnar_mark(reader.mark_count, 1, immutable: true) { raise "invalid scan yielded" } }
      # Exceptions from the callback must leave a subsequent scan usable.
      expect_raises(Exception, "callback failed") { reader.each_columnar_mark(0, 2, immutable: true) { raise "callback failed" } }
      reader.each_columnar_mark(0, 1, immutable: true) { |mark| mark.write_row_binary(IO::Memory.new) }
      FileUtils.rm_rf(part)
      after_close = IO::Memory.new
      retained.each { |mark| mark.write_row_binary(after_close) }
      after_close.to_slice.should eq(expected.to_slice)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "checks all geometry before the first output" do
    root = File.tempname("compact-immutable-geometry-")
    part = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
      ccm_write_part(part, "items", type, immutable_scan_rows(type))
      physical = CrystalClick::CompactPartPhysicalContext.open(part)
      reader, _ = immutable_scan_open(part, type)
      frame = physical.frame_index.frames.last
      File.open(physical.data_path, "r+") do |file|
        file.seek(frame.compressed_offset + CrystalClick::CompressedBlock::CHECKSUM_SIZE + 1)
        file.write(Bytes[0_u8, 0_u8, 0_u8, 0_u8])
      end
      delivered = 0
      expect_raises(CrystalClick::CorruptPartError) do
        reader.each_columnar_mark(0, 1, immutable: true) { |_| delivered += 1 }
      end
      delivered.should eq(0)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "authenticates a touched shared frame before yielding" do
    root = File.tempname("compact-immutable-shared-")
    part = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
      ccm_write_part(part, "items", type, immutable_scan_rows(type), frame_bytes: 4096)
      physical = CrystalClick::CompactPartPhysicalContext.open(part)
      physical.frame_index.frames.size.should eq(1)
      frame = physical.frame_index.frames.first
      reader, _ = immutable_scan_open(part, type)
      File.open(physical.data_path, "r+") do |file|
        offset = frame.compressed_offset + CrystalClick::CompressedBlock::CHECKSUM_SIZE + 9
        file.seek(offset)
        byte = file.read_byte || raise "missing payload"
        file.seek(offset)
        file.write_byte(byte ^ 0x01_u8)
      end
      retained = [] of CrystalClick::CompactColumnarMark
      expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
        reader.each_columnar_mark(0, 2, immutable: true) do |mark|
          retained << mark
        end
      end
      retained.should be_empty
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "isolates validated descriptors from the public index and rejects reads after close" do
    root = File.tempname("compact-sealed-index-")
    part = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
      ccm_write_part(part, "items", type, immutable_scan_rows(type), frame_bytes: 4096)
      context = CrystalClick::CompactPartPhysicalContext.open(part)
      image = CrystalClick::CompactUInt64ScanImage.new(context, context.transport_budget, detach_index: true)
      begin
        context.frame_index.frames.clear
        key = image.read_immutable_columnar_range(0_i64, 8_i64)
        IO::ByteFormat::LittleEndian.decode(UInt64, key).should eq(100_u64)
        image.read_immutable_columnar_ranges([{0_i64, 8_i64}]).should eq([key])
      ensure
        image.close
      end
      expect_raises(CrystalClick::CorruptPartError, /closed/) { image.read_immutable_columnar_range(0_i64, 8_i64) }
    ensure
      FileUtils.rm_rf(root)
    end
  end

  {false, true}.each do |immutable|
    it "reauthenticates a shared frame after a callback with immutable=#{immutable}" do
      root = File.tempname("compact-immutable-shared-hit-")
      part = File.join(root, "all_1_1_0")
      begin
        Dir.mkdir(root)
        type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
        rows = immutable_scan_rows(type)
        ccm_write_part(part, "items", type, rows, frame_bytes: 4096)
        physical = CrystalClick::CompactPartPhysicalContext.open(part)
        physical.frame_index.frames.size.should eq(1)
        frame = physical.frame_index.frames.first
        reader, _ = immutable_scan_open(part, type)
        retained = [] of CrystalClick::CompactColumnarMark
        expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
          reader.each_columnar_mark(0, 2, immutable: immutable) do |mark|
            retained << mark
            if retained.size == 1
              File.open(physical.data_path, "r+") do |file|
                offset = frame.compressed_offset + CrystalClick::CompressedBlock::CHECKSUM_SIZE + 9
                file.seek(offset)
                byte = file.read_byte || raise "missing payload"
                file.seek(offset)
                file.write_byte(byte ^ 0x01_u8)
              end
            end
          end
        end
        retained.size.should eq(1)
        actual = IO::Memory.new
        retained.first.write_row_binary(actual)
        expected = IO::Memory.new
        rows.first(2).each { |row| expected.write(CrystalClick::BinaryValueCodec.encode_value(row)) }
        actual.to_slice.should eq(expected.to_slice)
      ensure
        FileUtils.rm_rf(root)
      end
    end
  end

  it "leaves unrelated corrupt payloads lazy" do
    root = File.tempname("compact-immutable-lazy-")
    part = File.join(root, "all_1_1_0")
    begin
      Dir.mkdir(root)
      type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
      ccm_write_part(part, "items", type, immutable_scan_rows(type))
      physical = CrystalClick::CompactPartPhysicalContext.open(part)
      reader, _ = immutable_scan_open(part, type)
      frame = physical.frame_index.frames.last
      File.open(physical.data_path, "r+") do |file|
        file.seek(frame.compressed_offset)
        byte = file.read_byte || raise "missing checksum"
        file.seek(frame.compressed_offset)
        file.write_byte(byte ^ 0x01_u8)
      end
      actual = IO::Memory.new
      reader.each_columnar_mark(0, 1, immutable: true) { |mark| mark.write_row_binary(actual) }
      expected = IO::Memory.new
      immutable_scan_rows(type).first(2).each { |row| expected.write(CrystalClick::BinaryValueCodec.encode_value(row)) }
      actual.to_slice.should eq(expected.to_slice)
      expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
        reader.each_columnar_mark(reader.mark_count - 1, 1, immutable: true) { raise "corrupt payload yielded" }
      end
      delivered = 0
      expect_raises(CrystalClick::CorruptPartError, /checksum mismatch/) do
        reader.each_columnar_mark(0, reader.mark_count, immutable: true) { |_| delivered += 1 }
      end
      delivered.should be > 0
      delivered.should be < reader.mark_count
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
