require "./spec_helper"
require "file_utils"
require "../scripts/support/compact_columnar_mark_fixture"

include CompactColumnarMarkFixture

private class RetainingCompactLaneIO < IO
  getter chunks = [] of Bytes

  def read(slice : Bytes) : Int32
    raise IO::Error.new("write-only")
  end

  def write(slice : Bytes) : Nil
    # Skip the synchronous serializer's 4 KiB stack buffer.
    @chunks << slice if slice.size > 4096
  end
end

private class ReentrantCompactScanSink < IO
  getter bytes = IO::Memory.new
  getter entered = false

  def initialize(@scan : CrystalClick::CompactReusableColumnarScan)
  end

  def read(slice : Bytes) : Int32
    raise IO::Error.new("write-only")
  end

  def write(slice : Bytes) : Nil
    unless @entered
      @entered = true
      expect_raises(ArgumentError, /already writing/) { @scan.dup.write_row_binary(Bytes.new(32)) }
      expect_raises(ArgumentError, /already writing/) { @scan.write_row_binary(IO::Memory.new) }
    end
    @bytes.write(slice)
  end
end

private class TestReusableBytes < CrystalClick::CompactColumnarReusableBytes
  def take(size : Int32) : Bytes
    reserve(size)
  end

  def rewind : Nil
    reset!
  end
end

private class TestReusableInts < CrystalClick::CompactColumnarIntSlab
  def initialize
    super(reusable: true)
  end

  def rewind : Nil
    reset!
  end
end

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
  it "writes the actual row bytes into a bounded destination across marks" do
    root = File.tempname("compact-reusable-destination-")
    begin
      Dir.mkdir(root)
      part = File.join(root, "all_1_1_0")
      t = CrystalClick::BinaryDataType
      v = CrystalClick::BinaryValue
      wide = t.primitive("UInt64")
      nullable = t.nullable(wide)
      array = t.array(nullable)
      one = v.nullable(nullable, v.fixed(wide, Bytes[1, 2, 3, 4, 5, 6, 7, 8]))
      two = v.nullable(nullable, v.fixed(wide, Bytes[9, 10, 11, 12, 13, 14, 15, 16]))
      missing = v.nullable(nullable)
      rows = [
        v.array(array, [] of CrystalClick::BinaryValue),
        v.array(array, [one, missing]),
        v.array(array, [missing]),
        v.array(array, [two, one]),
        v.array(array, [missing, missing]),
      ]
      ccm_write_part(part, "items", array, rows, rows_per_mark: 2, profile: CrystalClick::BinaryBulkProfile.with_size_stream)
      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part, "items", array, columnar: true)
      # The final NULLs have no payload; the result is shorter than the maximum reservation.
      expected = Bytes[
        0, 2, 0, 1, 2, 3, 4, 5, 6, 7, 8, 1,
        1, 1, 2, 0, 9, 10, 11, 12, 13, 14, 15, 16, 0, 1, 2, 3, 4, 5, 6, 7, 8,
        2, 1, 1,
      ]
      escaped = nil.as(CrystalClick::CompactReusableColumnarScan?)
      reader.with_reused_columnar_mmap do |session|
        session.with_reusable_columnar_scan(0, reader.mark_count) do |scan|
          escaped = scan.dup
          scan.mark_count.should eq(3)
          exact = Bytes.new(expected.size, 0xa5_u8)
          scan.write_row_binary(exact).should eq(expected.size)
          exact.should eq(expected)

          guarded = Bytes.new(expected.size + 17, 0xa5_u8)
          scan.write_row_binary(guarded[3, expected.size + 9]).should eq(expected.size)
          guarded[0, 3].should eq(Bytes.new(3, 0xa5_u8))
          guarded[3, expected.size].should eq(expected)
          guarded[3 + expected.size, 14].should eq(Bytes.new(14, 0xa5_u8))

          expect_raises(ArgumentError, /too short/) { scan.write_row_binary(Bytes.new(expected.size - 1)) }
          read_only = Bytes.new(exact.to_unsafe, exact.size, read_only: true)
          expect_raises(ArgumentError, /read only/) { scan.write_row_binary(read_only) }
          retry = Bytes.new(expected.size)
          scan.write_row_binary(retry).should eq(expected.size)
          retry.should eq(expected)

          sink = ReentrantCompactScanSink.new(scan)
          scan.write_row_binary(sink)
          sink.entered.should be_true
          sink.bytes.to_slice.should eq(expected)
          done = Channel(Bool).new
          spawn do
            begin
              scan.write_row_binary(Bytes.new(expected.size))
              done.send(false)
            rescue ArgumentError
              done.send(true)
            end
          end
          done.receive.should be_true
        end
        expect_raises(ArgumentError, /closed/) { escaped.not_nil!.write_row_binary(Bytes.new(expected.size)) }
        session.with_reusable_columnar_scan(reader.mark_count, 0) do |scan|
          empty = Bytes.new(5, 0xa5_u8)
          scan.write_row_binary(empty).should eq(0)
          empty.should eq(Bytes.new(5, 0xa5_u8))
          scan.write_row_binary(Bytes.new(0)).should eq(0)
        end
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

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

  it "reuses private scan storage without exposing marks or extending its lifetime" do
    with_reused_mmap_fixture do |reader, budget, part, type, rows|
      reference_budget = CrystalClick::CompressedStreamBudget.new
      reference = CrystalClick::CompactBinaryBulkColumnReader.open(part, "items", type, transport_budget: reference_budget, columnar: true)
      escaped = nil.as(CrystalClick::CompactReusableColumnarScan?)
      expected = IO::Memory.new
      rows.each { |row| expected.write(CrystalClick::BinaryValueCodec.encode_value(row)) }
      reader.with_reused_columnar_mmap do |session|
        3.times do
          reference.each_columnar_mark(0, reader.mark_count, immutable: true) { |_| }
          session.with_reusable_columnar_scan(0, reader.mark_count) do |scan|
            escaped = scan.dup
            scan.mark_count.should eq(reader.mark_count)
            scan.mark_row_count(0).should eq(2)
            expect_raises(IndexError) { scan.mark_row_count(reader.mark_count) }
            scan.row_count.should eq(rows.size.to_u64)
            output = IO::Memory.new
            scan.write_row_binary(output)
            output.to_slice.should eq(expected.to_slice)
            expect_raises(ArgumentError, /already scanning/) { session.each_columnar_mark(0, 1) { |_| } }
            done = Channel(Bool).new
            spawn do
              begin
                scan.row_count
                done.send(false)
              rescue ArgumentError
                done.send(true)
              end
            end
            done.receive.should be_true
          end
          budget.charge_snapshot.should eq(reference_budget.charge_snapshot)
          expect_raises(ArgumentError, /closed/) { escaped.not_nil!.write_row_binary(IO::Memory.new) }
        end
        expect_raises(Exception, "callback failed") do
          session.with_reusable_columnar_scan(0, 1) { |_| raise "callback failed" }
        end
        session.with_reusable_columnar_scan(reader.mark_count, 0) do |scan|
          scan.mark_count.should eq(0)
          scan.row_count.should eq(0_u64)
        end
        budget.reserve_result_bytes(budget.limits.max_result_bytes - budget.result_byte_count)
        expect_raises(CrystalClick::CorruptPartError, /result-byte limit/) do
          session.with_reusable_columnar_scan(0, 1) { |_| raise "over-budget scan yielded" }
        end
      end
      expect_raises(ArgumentError, /closed/) { escaped.not_nil!.row_count }
    end
  end

  {% unless flag?(:gc_none) || flag?(:wasm32) %}
    it "stops allocating whole decoded lanes on warm scoped scans" do
      root = File.tempname("compact-warm-slab-")
      begin
        Dir.mkdir(root)
        part = File.join(root, "all_1_1_0")
        type = CrystalClick::BinaryDataType.primitive("UInt64")
        rows = Array.new(4096) { |i| CrystalClick::BinaryValue.uint64(i.to_u64) }
        # Each pk and items lane fills a frame. No boundary copy is needed.
        ccm_write_part(part, "items", type, rows, rows_per_mark: 2048, frame_bytes: 16384)
        reader = CrystalClick::CompactBinaryBulkColumnReader.open(part, "items", type, columnar: true)
        reader.with_reused_columnar_mmap do |session|
          session.with_reusable_columnar_scan(0, 2) { |scan| scan.row_count.should eq(4096) }
          GC.collect
          before = GC.stats.total_bytes
          16.times { session.with_reusable_columnar_scan(0, 2) { |scan| scan.row_count } }
          warm_bytes = GC.stats.total_bytes - before
          GC.collect
          before = GC.stats.total_bytes
          16.times { session.each_columnar_mark(0, 2) { |mark| mark.row_count } }
          owned_bytes = GC.stats.total_bytes - before
          warm_bytes.should be < owned_bytes // 2
        end
      ensure
        FileUtils.rm_rf(root)
      end
    end
  {% end %}

  it "reuses retained blocks after oversized requests" do
    bytes = TestReusableBytes.new
    first = bytes.take(32)
    first[0] = 42_u8
    bytes.rewind
    bytes.take(CrystalClick::CompactColumnarReusableBytes::MAX_RETAINED + 1)
    second = bytes.take(32)
    second.to_unsafe.should eq(first.to_unsafe)
    second[0].should eq(42_u8)

    ints = TestReusableInts.new
    span = ints.reserve(32)
    span[0] = 42
    ints.rewind
    ints.reserve(CrystalClick::CompactColumnarIntSlab::MAX_RETAINED_INTS + 1)
    ints.reserve(32)[0].should eq(42)
  end

  it "keeps large serialized lane writes detached from reused slabs" do
    root = File.tempname("compact-reusable-string-")
    begin
      Dir.mkdir(root)
      part = File.join(root, "all_1_1_0")
      type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.primitive("String"))
      rows = (0...8).map do |i|
        CrystalClick::BinaryValue.array(type, [CrystalClick::BinaryValue.string((65 + i).chr.to_s * 5000)])
      end.to_a
      ccm_write_part(part, "items", type, rows, profile: CrystalClick::BinaryBulkProfile.with_size_stream)
      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part, "items", type, columnar: true)
      retained = RetainingCompactLaneIO.new
      reader.with_reused_columnar_mmap do |session|
        expected = IO::Memory.new
        ["A", "B"].each do |char|
          expected.write(Bytes[1, 0x88, 0x27]) # One string of 5000 bytes.
          expected << char * 5000
        end
        session.with_reusable_columnar_scan(0, 1) do |scan|
          scan.write_row_binary(retained)
          direct = Bytes.new(expected.size + 1, 0xa5_u8)
          expect_raises(ArgumentError, /too short/) { scan.write_row_binary(direct[0, expected.size - 1]) }
          direct[expected.size - 1].should eq(0xa5_u8)
          scan.write_row_binary(direct[0, expected.size]).should eq(expected.size)
          direct[0, expected.size].should eq(expected.to_slice)
          direct.last.should eq(0xa5_u8)
        end
        retained.chunks.size.should be > 0
        snapshots = retained.chunks.map(&.dup)
        session.with_reusable_columnar_scan(1, 1) { |scan| scan.write_row_binary(IO::Memory.new) }
        retained.chunks.should eq(snapshots)
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "isolates numeric lane writes and recovers from a failed sink" do
    root = File.tempname("compact-reusable-numeric-")
    begin
      Dir.mkdir(root)
      part = File.join(root, "all_1_1_0")
      type = CrystalClick::BinaryDataType.primitive("UInt64")
      rows = Array.new(1026) { |i| CrystalClick::BinaryValue.uint64(i.to_u64) }
      ccm_write_part(part, "items", type, rows, rows_per_mark: 513, frame_bytes: 8192)
      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part, "items", type, columnar: true)
      retained = RetainingCompactLaneIO.new
      expected = IO::Memory.new
      513.times { |i| expected.write_bytes(i.to_u64, IO::ByteFormat::LittleEndian) }
      reader.with_reused_columnar_mmap do |session|
        session.with_reusable_columnar_scan(0, 1) do |scan|
          broken = IO::Memory.new
          broken.close
          expect_raises(IO::Error) { scan.write_row_binary(broken) }
          direct = Bytes.new(expected.size)
          expect_raises(ArgumentError, /too short/) { scan.write_row_binary(direct[0, expected.size - 1]) }
          scan.write_row_binary(direct).should eq(expected.size)
          direct.should eq(expected.to_slice)
          scan.write_row_binary(retained)
          retained.chunks.should eq([expected.to_slice])
          expect_raises(IndexError) { scan.mark_row_count(-1) }
          expect_raises(IndexError) { scan.mark_row_count(1) }
        end
        session.with_reusable_columnar_scan(1, 1) { |scan| scan.write_row_binary(IO::Memory.new) }
        retained.chunks.should eq([expected.to_slice])
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "checks the source on nonlocal exit from a scoped callback" do
    with_reused_mmap_fixture do |reader, _, part|
      reader.with_reused_columnar_mmap do |session|
        expect_raises(CrystalClick::CorruptPartError, /changed/) do
          session.with_reusable_columnar_scan(0, 1) do |_|
            File.open(File.join(part, "data.bin"), "r+") do |file|
              byte = file.read_byte || raise "missing checksum"
              file.rewind
              file.write_byte(byte ^ 1_u8)
            end
            break
          end
        end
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
