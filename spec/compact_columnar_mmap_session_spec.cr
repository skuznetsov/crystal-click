require "./spec_helper"
require "file_utils"
require "../scripts/support/compact_columnar_mark_fixture"

include CompactColumnarMarkFixture

private def first_reused_mark(session : CrystalClick::CompactColumnarMMapSession) : Int32
  session.each_columnar_mark(0, 2) do |mark|
    return mark.row_count
  end
  0_i32
end

private def with_reused_mmap_fixture(frame_bytes = 4096, &)
  root = File.tempname("compact-reused-mmap-")
  begin
    Dir.mkdir(root)
    part = File.join(root, "all_1_1_0")
    type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("UInt64"))
    rows = (1_u64..8_u64).map { |v| CrystalClick::BinaryValue.array(type, [CrystalClick::BinaryValue.uint64(v)]) }.to_a
    ccm_write_part(part, "items", type, rows, frame_bytes: frame_bytes)
    budget = CrystalClick::CompressedStreamBudget.new
    reader = CrystalClick::CompactBinaryBulkColumnReader.open(part, "items", type, transport_budget: budget, columnar: true)
    yield reader, budget, part, type, rows
  ensure
    FileUtils.rm_rf(root)
  end
end

describe "Compact columnar mmap sessions" do
  it "owns one mapping across serial scans and detaches marks" do
    with_reused_mmap_fixture do |reader, budget, part, type, rows|
      retained = [] of CrystalClick::CompactColumnarMark
      escaped = nil.as(CrystalClick::CompactColumnarMMapSession?)
      result = reader.with_reused_columnar_mmap do |session|
        escaped = session.dup
        before = budget.file_byte_count
        session.each_columnar_mark(0, 2) do |mark|
          retained << mark
          expect_raises(ArgumentError, /already scanning/) { session.each_columnar_mark(0, 1) { |_| } }
          expect_raises(ArgumentError, /already scanning/) { session.dup.each_columnar_mark(0, 1) { |_| } }
        end
        (budget.file_byte_count - before).should eq(File.size(File.join(part, "data.bin")))
        before = budget.file_byte_count
        expect_raises(Exception, "callback failed") { session.each_columnar_mark(0, 1) { raise "callback failed" } }
        (budget.file_byte_count - before).should eq(File.size(File.join(part, "data.bin")))
        session.each_columnar_mark(1, 1) { |mark| retained << mark }
        expect_raises(ArgumentError) { session.each_columnar_mark(UInt64::MAX, 0) { |_| } }
        done = Channel(Bool).new
        spawn do
          begin
            session.each_columnar_mark(0, 1) { |_| }
            done.send(false)
          rescue ArgumentError
            done.send(true)
          end
        end
        done.receive.should be_true
        yielded = 0
        session.each_columnar_mark(0, 2) do |_|
          yielded += 1
          break
        end
        yielded.should eq(1)
        first_reused_mark(session).should eq(2_i32)
        session.each_columnar_mark(0, 1) { |_| }
        budget.reserve_file_bytes(budget.limits.max_file_bytes - budget.file_byte_count)
        expect_raises(CrystalClick::CorruptPartError, /file-byte limit/) do
          session.each_columnar_mark(0, 1) { raise "over-budget scan yielded" }
        end
        42
      end
      result.should eq(42)
      expect_raises(ArgumentError, /closed/) { escaped.not_nil!.each_columnar_mark(0, 1) { |_| } }
      GC.collect
      actual = IO::Memory.new
      retained.first.write_row_binary(actual)
      retained[1].write_row_binary(actual)
      expected = IO::Memory.new
      rows.first(4).each { |row| expected.write(CrystalClick::BinaryValueCodec.encode_value(row)) }
      actual.to_slice.should eq(expected.to_slice)
    end
  end

  it "charges the same budget as one-shot scans for each range, including shared frames" do
    with_reused_mmap_fixture do |reader, budget, part, type|
      reference_budget = CrystalClick::CompressedStreamBudget.new
      reference = CrystalClick::CompactBinaryBulkColumnReader.open(part, "items", type, transport_budget: reference_budget, columnar: true)
      CrystalClick::CompactPartPhysicalContext.open(part).frame_index.frames.size.should eq(1)
      reader.with_reused_columnar_mmap do |session|
        [{reader.mark_count, 0}, {1, 2}, {0, 3}, {1, 2}].each do |first, count|
          reference.each_columnar_mark(first, count, immutable: true) { |_| }
          session.each_columnar_mark(first, count) { |_| }
          budget.charge_snapshot.should eq(reference_budget.charge_snapshot)
        end
        expect_raises(ArgumentError) { session.each_columnar_mark(1, UInt128::MAX) { |_| } }
        budget.charge_snapshot.should eq(reference_budget.charge_snapshot)
      end
    end
  end

  it "validates a retained context without copying its private path per mark" do
    with_reused_mmap_fixture do |_, budget, part|
      context = CrystalClick::CompactPartPhysicalContext.open(part, budget)
      # The public accessor must continue to return detached strings.
      context.data_path.same?(context.data_path).should be_false
      mapping = CrystalClick::CompactRetainedDataMapping.new(
        context.data_path, context.data_size, budget, without_following: true)
      begin
        image = CrystalClick::CompactUInt64ScanImage.new(
          context, budget, expected_source_info: mapping.source_info,
          retained_mapping: mapping, detach_index: true,
        )
        begin
          other_context = CrystalClick::CompactPartPhysicalContext.open(part, budget)
          expect_raises(CrystalClick::CorruptPartError, /admitted part context/) do
            image.validate_context!(other_context)
          end
          image.validate_context!(context)
          {% unless flag?(:gc_none) || flag?(:wasm32) %}
            # Compare against the same number of public path copies. This avoids
            # tying the test to Boehm's allocation size classes.
            GC.collect
            before = GC.stats.total_bytes
            1000.times { image.validate_context!(context) }
            validation_bytes = GC.stats.total_bytes - before
            GC.collect
            before = GC.stats.total_bytes
            path_bytes = 0
            1000.times { path_bytes += context.data_path.bytesize }
            copy_bytes = GC.stats.total_bytes - before
            path_bytes.should be > 0
            copy_bytes.should be > 0
            validation_bytes.should be < copy_bytes // 4
          {% end %}
          mapping.close
          expect_raises(CrystalClick::CorruptPartError, /closed/) { image.validate_context!(context) }
        ensure
          image.close
        end
      ensure
        mapping.close
      end
    end
  end

  it "checks geometry beyond the requested range before delivering a mark" do
    with_reused_mmap_fixture(frame_bytes: 32) do |reader, _, part|
      physical = CrystalClick::CompactPartPhysicalContext.open(part)
      physical.frame_index.frames.size.should be > 1
      last = physical.frame_index.frames.last
      File.open(physical.data_path, "r+") do |file|
        file.seek(last.compressed_offset + CrystalClick::CompressedBlock::CHECKSUM_SIZE + 1)
        file.write(Bytes[0_u8, 0_u8, 0_u8, 0_u8])
      end
      reader.with_reused_columnar_mmap do |session|
        expect_raises(CrystalClick::CorruptPartError) do
          session.each_columnar_mark(0, 1) { |_| raise "bad geometry yielded" }
        end
      end
    end
  end

  it "rejects changed data before a later scan" do
    with_reused_mmap_fixture do |reader, _, part|
      reader.with_reused_columnar_mmap do |session|
        session.each_columnar_mark(0, 1) { |_| }
        File.open(File.join(part, "data.bin"), "r+") do |file|
          byte = file.read_byte || raise "missing checksum"
          file.rewind
          file.write_byte(byte ^ 1_u8)
        end
        expect_raises(CrystalClick::CorruptPartError, /changed/) do
          session.each_columnar_mark(0, 1) { raise "changed source yielded" }
        end
        path = File.join(part, "data.bin")
        File.rename(path, path + ".old")
        File.symlink(path + ".old", path)
        expect_raises(CrystalClick::CorruptPartError, /regular file/) do
          session.each_columnar_mark(0, 1) { raise "symlink source yielded" }
        end
      end
    end
  end

  it "rechecks the path after the last callback even for a byte-identical replacement" do
    with_reused_mmap_fixture do |reader, _, part|
      path = File.join(part, "data.bin")
      replacement = path + ".replacement"
      File.copy(path, replacement)
      reader.with_reused_columnar_mmap do |session|
        expect_raises(CrystalClick::CorruptPartError, /changed during mmap session/) do
          session.each_columnar_mark(0, 1) { |_| File.rename(replacement, path) }
        end
        expect_raises(CrystalClick::CorruptPartError, /changed/) do
          session.each_columnar_mark(0, 1) { |_| raise "replacement yielded" }
        end
      end
    end
  end

  {% if flag?(:read_rows_profile) %}
    it "maps and unmaps once even when the scope raises" do
      with_reused_mmap_fixture do |reader|
        worker = CrystalClick::ReadRowsProfile::Worker.new(0)
        CrystalClick::ReadRowsProfile.with_worker(worker) do
          expect_raises(Exception, "scope failed") do
            reader.with_reused_columnar_mmap do |session|
              worker.mmap_calls.should eq(1_u64)
              session.each_columnar_mark(0, 1) { |_| }
              session.each_columnar_mark(1, 1) { |_| }
              worker.mmap_calls.should eq(1_u64)
              worker.munmap_calls.should eq(0_u64)
              raise "scope failed"
            end
          end
          worker.munmap_calls.should eq(1_u64)
          reader.each_columnar_mark(0, 2) { |_| }
          worker.mmap_calls.should eq(2_u64)
          worker.munmap_calls.should eq(2_u64)
          reader.each_columnar_mark(0, 2, immutable: true) { |_| }
          worker.mmap_calls.should eq(3_u64)
          worker.munmap_calls.should eq(3_u64)
        end
      end
    end
  {% end %}
end
