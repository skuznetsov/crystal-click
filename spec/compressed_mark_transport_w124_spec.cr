require "./spec_helper"

# These controls author the ClickHouse frame and mark bytes directly. The
# production writer/index never supplies its own expected transport bytes.
private def w124_oracle_write_u64(io : IO, value : UInt64) : Nil
  8.times { |index| io.write_byte(((value >> (index * 8)) & 0xff_u64).to_u8) }
end

private def w124_oracle_write_u32(bytes : Bytes, offset : Int32, value : UInt32) : Nil
  4.times { |index| bytes[offset + index] = ((value >> (index * 8)) & 0xff_u32).to_u8 }
end

private def w124_oracle_write_hash(bytes : Bytes, offset : Int32, hash : {UInt64, UInt64}) : Nil
  w124_oracle_write_u64_at(bytes, offset, hash[0])
  w124_oracle_write_u64_at(bytes, offset + 8, hash[1])
end

private def w124_oracle_write_u64_at(bytes : Bytes, offset : Int32, value : UInt64) : Nil
  8.times { |index| bytes[offset + index] = ((value >> (index * 8)) & 0xff_u64).to_u8 }
end

private def w124_oracle_frame(raw : Bytes) : Bytes
  raise "W124 literal frame needs 1..14 raw bytes" unless 1 <= raw.size < 15
  compressed_size = 10 + raw.size
  frame = Bytes.new(CrystalClick::CompressedBlock::FRAME_HEADER_SIZE + 1 + raw.size, 0_u8)
  header = CrystalClick::CompressedBlock::CHECKSUM_SIZE
  frame[header] = CrystalClick::CompressedBlock::METHOD_LZ4
  w124_oracle_write_u32(frame, header + 1, compressed_size.to_u32)
  w124_oracle_write_u32(frame, header + 5, raw.size.to_u32)
  frame[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE] = (raw.size << 4).to_u8
  raw.copy_to(frame[CrystalClick::CompressedBlock::FRAME_HEADER_SIZE + 1, raw.size])
  w124_oracle_write_hash(frame, 0, CrystalClick::CityHashV1.hash128(frame[header, compressed_size]))
  frame
end

private def w124_oracle_multiple_frame(decompressed_size : UInt32 = 4_u32) : Bytes
  body = IO::Memory.new
  body.write_byte(CrystalClick::CompressedBlock::METHOD_MULTIPLE)
  body.write_bytes(21_u32, IO::ByteFormat::LittleEndian)
  body.write_bytes(decompressed_size, IO::ByteFormat::LittleEndian)
  body.write(Bytes[
    2_u8,
    CrystalClick::CompressedBlock::METHOD_DELTA,
    CrystalClick::CompressedBlock::METHOD_ZSTD,
    CrystalClick::CompressedBlock::METHOD_ZSTD,
  ])
  body.write_bytes(9_u32, IO::ByteFormat::LittleEndian)
  body.write_bytes(decompressed_size, IO::ByteFormat::LittleEndian)
  body_bytes = body.to_slice

  frame = Bytes.new(CrystalClick::CompressedBlock::CHECKSUM_SIZE + body_bytes.size)
  body_bytes.copy_to(frame[CrystalClick::CompressedBlock::CHECKSUM_SIZE, body_bytes.size])
  w124_oracle_write_hash(frame, 0, CrystalClick::CityHashV1.hash128(body_bytes))
  frame
end

private def w124_oracle_many_frames(count : Int32) : {Bytes, Array(Bytes)}
  stream = IO::Memory.new
  raw_frames = Array(Bytes).new(count)
  count.times do |index|
    raw = Bytes[index.to_u8!, (index >> 8).to_u8!, 0xa5_u8, 0x5a_u8]
    raw_frames << raw
    stream.write(w124_oracle_frame(raw))
  end
  {stream.to_slice, raw_frames}
end

private def w124_oracle_marks(grid : Array(Tuple(UInt64, UInt64, UInt64))) : Bytes
  io = IO::Memory.new
  grid.each { |record| record.each { |word| w124_oracle_write_u64(io, word) } }
  io.to_slice
end

private def w124_oracle_files(data : Bytes, marks : Bytes, &) : Nil
  data_path = File.tempname("crystal-click-w124-oracle-data")
  marks_path = File.tempname("crystal-click-w124-oracle-marks")
  begin
    File.open(data_path, "wb") { |io| io.write(data) }
    File.open(marks_path, "wb") { |io| io.write(marks) }
    yield data_path, marks_path
  ensure
    File.delete(data_path) if File.exists?(data_path)
    File.delete(marks_path) if File.exists?(marks_path)
  end
end

private def w124_oracle_read_budget(limits : CrystalClick::CompressedStreamLimits = CrystalClick::CompressedStreamLimits.new) : CrystalClick::CompressedStreamBudget
  CrystalClick::CompressedStreamBudget.new(limits)
end

describe "CompressedMarkReader retained scalar range" do
  it "charges an opted-in mapping once only for its exact owner budget" do
    data = w124_oracle_frame(Bytes[0x11_u8, 0x22_u8, 0x33_u8, 0x44_u8])
    limits = CrystalClick::CompressedStreamLimits.new
    index = CrystalClick::CompressedFrameIndex.new(data, limits, w124_oracle_read_budget)

    w124_oracle_files(data, Bytes.empty) do |data_path, _|
      owner_budget = w124_oracle_read_budget(limits)
      foreign_budget = w124_oracle_read_budget(limits)
      mapping = CrystalClick::CompactRetainedDataMapping.new(
        data_path,
        data.size.to_i64,
        owner_budget,
        charge_once_per_scan: true,
      )
      begin
        scalar = CrystalClick::CompressedMarkReader.read_retained_range(
          data_path, data.size.to_i64, 0_i64, 4_i64, owner_budget, index, mapping,
        )
        scalar.should eq(Bytes[0x11_u8, 0x22_u8, 0x33_u8, 0x44_u8])
        owner_budget.file_byte_count.should eq(data.size.to_i64)
        owner_records_after_first = owner_budget.record_count

        ranged = CrystalClick::CompressedMarkReader.read_ranges(
          data_path,
          data.size.to_i64,
          [{0_i64, 4_i64}],
          owner_budget,
          expected_frame_index: index,
          reuse_expected_frame_index: true,
          retained_mapping: mapping,
        )
        ranged[0].should eq(scalar)
        owner_budget.file_byte_count.should eq(data.size.to_i64)
        (owner_budget.record_count - owner_records_after_first).should eq(2_i64)

        foreign_scalar = CrystalClick::CompressedMarkReader.read_retained_range(
          data_path, data.size.to_i64, 0_i64, 4_i64, foreign_budget, index, mapping,
        )
        foreign_scalar.should eq(scalar)
        foreign_budget.file_byte_count.should eq(data.size.to_i64)
        foreign_records_after_first = foreign_budget.record_count

        foreign_ranged = CrystalClick::CompressedMarkReader.read_ranges(
          data_path,
          data.size.to_i64,
          [{0_i64, 4_i64}],
          foreign_budget,
          expected_frame_index: index,
          reuse_expected_frame_index: true,
          retained_mapping: mapping,
        )
        foreign_ranged[0].should eq(scalar)
        foreign_budget.file_byte_count.should eq(2_i64 * data.size.to_i64)
        (foreign_budget.record_count - foreign_records_after_first).should eq(2_i64)
      ensure
        mapping.close
      end

      default_budget = w124_oracle_read_budget(limits)
      default_mapping = CrystalClick::CompactRetainedDataMapping.new(
        data_path,
        data.size.to_i64,
        default_budget,
      )
      begin
        CrystalClick::CompressedMarkReader.read_retained_range(
          data_path, data.size.to_i64, 0_i64, 4_i64, default_budget, index, default_mapping,
        ).should eq(Bytes[0x11_u8, 0x22_u8, 0x33_u8, 0x44_u8])
        default_budget.file_byte_count.should eq(data.size.to_i64)
        CrystalClick::CompressedMarkReader.read_ranges(
          data_path,
          data.size.to_i64,
          [{0_i64, 4_i64}],
          default_budget,
          expected_frame_index: index,
          reuse_expected_frame_index: true,
          retained_mapping: default_mapping,
        )[0].should eq(Bytes[0x11_u8, 0x22_u8, 0x33_u8, 0x44_u8])
        default_budget.file_byte_count.should eq(2_i64 * data.size.to_i64)
      ensure
        default_mapping.close
      end
    end
  end

  it "matches one ranged interval's result and transport charges" do
    first = w124_oracle_frame(Bytes[1_u8, 2_u8, 3_u8, 4_u8])
    second = w124_oracle_frame(Bytes[5_u8, 6_u8, 7_u8, 8_u8])
    data = Bytes.new(first.size + second.size)
    first.copy_to(data[0, first.size])
    second.copy_to(data[first.size, second.size])
    limits = CrystalClick::CompressedStreamLimits.new
    index = CrystalClick::CompressedFrameIndex.new(data, limits, w124_oracle_read_budget)

    w124_oracle_files(data, Bytes.empty) do |data_path, _|
      mapping = CrystalClick::CompactRetainedDataMapping.new(data_path, data.size.to_i64, w124_oracle_read_budget)
      begin
        ranged_budget = w124_oracle_read_budget
        scalar_budget = w124_oracle_read_budget
        ranged = CrystalClick::CompressedMarkReader.read_ranges(
          data_path,
          data.size.to_i64,
          [{1_i64, 7_i64}],
          ranged_budget,
          expected_frame_index: index,
          reuse_expected_frame_index: true,
          retained_mapping: mapping,
        )
        scalar = CrystalClick::CompressedMarkReader.read_retained_range(
          data_path,
          data.size.to_i64,
          1_i64,
          7_i64,
          scalar_budget,
          index,
          mapping,
        )

        scalar.should eq(ranged[0])
        scalar.should eq(Bytes[2_u8, 3_u8, 4_u8, 5_u8, 6_u8, 7_u8])
        scalar_budget.file_byte_count.should eq(ranged_budget.file_byte_count)
        scalar_budget.record_count.should eq(ranged_budget.record_count)
        scalar_budget.decoded_byte_count.should eq(ranged_budget.decoded_byte_count)
        scalar_budget.result_byte_count.should eq(ranged_budget.result_byte_count)

        empty_ranged_budget = w124_oracle_read_budget
        empty_scalar_budget = w124_oracle_read_budget
        empty_ranged = CrystalClick::CompressedMarkReader.read_ranges(
          data_path,
          data.size.to_i64,
          [{4_i64, 4_i64}],
          empty_ranged_budget,
          expected_frame_index: index,
          reuse_expected_frame_index: true,
          retained_mapping: mapping,
        )
        empty_scalar = CrystalClick::CompressedMarkReader.read_retained_range(
          data_path,
          data.size.to_i64,
          4_i64,
          4_i64,
          empty_scalar_budget,
          index,
          mapping,
        )
        empty_scalar.should eq(empty_ranged[0])
        empty_scalar.should be_empty
        empty_scalar_budget.file_byte_count.should eq(empty_ranged_budget.file_byte_count)
        empty_scalar_budget.record_count.should eq(empty_ranged_budget.record_count)
        empty_scalar_budget.decoded_byte_count.should eq(empty_ranged_budget.decoded_byte_count)
        empty_scalar_budget.result_byte_count.should eq(empty_ranged_budget.result_byte_count)
      ensure
        mapping.close
      end
    end
  end

  it "preserves the record-limit error before an out-of-stream range" do
    frame = w124_oracle_frame(Bytes[0x41_u8, 0x42_u8, 0x43_u8, 0x44_u8])
    limits = CrystalClick::CompressedStreamLimits.new(max_records: 1)
    index = CrystalClick::CompressedFrameIndex.new(frame, CrystalClick::CompressedStreamLimits.new, w124_oracle_read_budget)

    w124_oracle_files(frame, Bytes.empty) do |data_path, _|
      mapping = CrystalClick::CompactRetainedDataMapping.new(data_path, frame.size.to_i64, w124_oracle_read_budget(limits))
      begin
        ranged_budget = w124_oracle_read_budget(limits)
        scalar_budget = w124_oracle_read_budget(limits)
        ranged_error = expect_raises(CrystalClick::CorruptPartError) do
          CrystalClick::CompressedMarkReader.read_ranges(
            data_path,
            frame.size.to_i64,
            [{0_i64, 5_i64}],
            ranged_budget,
            expected_frame_index: index,
            reuse_expected_frame_index: true,
            retained_mapping: mapping,
          )
        end
        scalar_error = expect_raises(CrystalClick::CorruptPartError) do
          CrystalClick::CompressedMarkReader.read_retained_range(
            data_path,
            frame.size.to_i64,
            0_i64,
            5_i64,
            scalar_budget,
            index,
            mapping,
          )
        end

        scalar_error.message.should eq(ranged_error.message)
        scalar_error.message.not_nil!.should contain("record limit")
        scalar_budget.file_byte_count.should eq(ranged_budget.file_byte_count)
        scalar_budget.record_count.should eq(ranged_budget.record_count)
        scalar_budget.decoded_byte_count.should eq(ranged_budget.decoded_byte_count)
        scalar_budget.result_byte_count.should eq(ranged_budget.result_byte_count)
      ensure
        mapping.close
      end
    end
  end
end

describe "CompressedMarkReader live scalar range" do
  it "matches singleton range bytes and charges with fresh and retained geometry" do
    stream = IO::Memory.new
    stream.write(w124_oracle_frame(Bytes[1_u8, 2_u8, 3_u8, 4_u8]))
    stream.write(w124_oracle_frame(Bytes[5_u8, 6_u8, 7_u8, 8_u8]))
    data = stream.to_slice
    limits = CrystalClick::CompressedStreamLimits.new
    index = CrystalClick::CompressedFrameIndex.new(data, limits, w124_oracle_read_budget(limits))

    w124_oracle_files(data, Bytes.empty) do |path, _|
      cache = CrystalClick::CompactRetainedDataMappingCache.new(path, data.size.to_i64)
      begin
        {nil, index}.each do |expected_index|
          { {1_i64, 7_i64, Bytes[2_u8, 3_u8, 4_u8, 5_u8, 6_u8, 7_u8]},
           {4_i64, 4_i64, Bytes.empty} }.each do |start, finish, expected|
            vector_budget = w124_oracle_read_budget(limits)
            scalar_budget = w124_oracle_read_budget(limits)
            vector = CrystalClick::CompressedMarkReader.read_ranges(
              path, data.size.to_i64, [{start, finish}], vector_budget,
              expected_frame_index: expected_index,
              reuse_expected_frame_index: !expected_index.nil?,
            )
            scalar = CrystalClick::CompressedMarkReader.read_single_range(
              path, data.size.to_i64, start, finish, scalar_budget,
              expected_frame_index: expected_index,
              reuse_expected_frame_index: !expected_index.nil?,
              retained_mapping_cache: cache,
            )
            scalar.should eq(expected)
            scalar.should eq(vector[0])
            scalar_budget.charge_snapshot.should eq(vector_budget.charge_snapshot)
          end
        end
      ensure
        cache.close
      end
    end
  end

  it "checks a live cached frame checksum after charging the same work as a vector read" do
    data = w124_oracle_frame(Bytes[0x41_u8, 0x42_u8, 0x43_u8, 0x44_u8])
    w124_oracle_files(data, Bytes.empty) do |path, _|
      stamp = Time.unix(1_700_000_000)
      File.utime(stamp, stamp, path)
      original_info = File.info(path)
      cache = CrystalClick::CompactRetainedDataMappingCache.new(path, data.size.to_i64)
      begin
        CrystalClick::CompressedMarkReader.read_single_range(
          path, data.size.to_i64, 0_i64, 4_i64, w124_oracle_read_budget,
          retained_mapping_cache: cache,
        ).should eq(Bytes[0x41_u8, 0x42_u8, 0x43_u8, 0x44_u8])
        File.open(path, "r+b") { |file| file.write_byte(data[0] ^ 0x01_u8) }
        File.utime(stamp, stamp, path)
        changed_info = File.info(path)
        changed_info.same_file?(original_info).should be_true
        changed_info.size.should eq(original_info.size)
        changed_info.modification_time.should eq(original_info.modification_time)

        vector_budget = w124_oracle_read_budget
        scalar_budget = w124_oracle_read_budget
        vector_error = expect_raises(CrystalClick::CorruptPartError, /checksum/) do
          CrystalClick::CompressedMarkReader.read_ranges(path, data.size.to_i64, [{0_i64, 4_i64}], vector_budget)
        end
        expect_raises(CrystalClick::CorruptPartError, vector_error.message) do
          CrystalClick::CompressedMarkReader.read_single_range(
            path, data.size.to_i64, 0_i64, 4_i64, scalar_budget,
            retained_mapping_cache: cache,
          )
        end
        scalar_budget.charge_snapshot.should eq(vector_budget.charge_snapshot)
      ensure
        cache.close
      end
    end
  end
end

describe "CompressedMarkReader fresh whole-frame scalar range" do
  it "selects only the exact first or last frame after scanning all 128 headers" do
    data, raw_frames = w124_oracle_many_frames(128)
    limits = CrystalClick::CompressedStreamLimits.new

    { {0_i64, 4_i64}, {508_i64, 512_i64} }.each do |start, finish|
      admission_budget = w124_oracle_read_budget(limits)
      admission = CrystalClick::CompressedFrameIndex.admit_single_range(
        data, limits, admission_budget, {start, finish},
      )
      admission.should be_a(CrystalClick::CompressedFrameDescriptor)
      admission_budget.record_count.should eq(128_i64)
    end

    w124_oracle_files(data, Bytes.empty) do |path, _|
      { {0_i64, 4_i64, raw_frames[0]}, {508_i64, 512_i64, raw_frames[127]} }.each do |start, finish, expected|
        vector_budget = w124_oracle_read_budget(limits)
        scalar_budget = w124_oracle_read_budget(limits)
        vector = CrystalClick::CompressedMarkReader.read_ranges(
          path, data.size.to_i64, [{start, finish}], vector_budget,
        )
        scalar = CrystalClick::CompressedMarkReader.read_single_range(
          path, data.size.to_i64, start, finish, scalar_budget,
        )

        scalar.should eq(expected)
        scalar.should eq(vector[0])
        scalar_budget.charge_snapshot.should eq(vector_budget.charge_snapshot)
        scalar_budget.record_count.should eq(129_i64)
      end
    end
  end

  it "uses the whole-frame path for a stock ZSTD frame" do
    data_path = Dir.glob(File.expand_path("../test/fixtures/public/wide_u64_zstd_cmrk2/part/*.bin", __DIR__)).first.not_nil!
    data = File.read(data_path).to_slice
    limits = CrystalClick::CompressedStreamLimits.new
    initial_index = CrystalClick::CompressedFrameIndex.new(data, limits, w124_oracle_read_budget(limits))
    frame = initial_index.frames.first
    frame.method.should eq(CrystalClick::CompressedBlock::METHOD_ZSTD)

    admission_budget = w124_oracle_read_budget(limits)
    admission = CrystalClick::CompressedFrameIndex.admit_single_range(
      data, limits, admission_budget, {frame.logical_start, frame.logical_end},
    )
    admission.should be_a(CrystalClick::CompressedFrameDescriptor)
    admission_budget.record_count.should eq(initial_index.frames.size.to_i64)

    vector_budget = w124_oracle_read_budget(limits)
    scalar_budget = w124_oracle_read_budget(limits)
    vector = CrystalClick::CompressedMarkReader.read_ranges(
      data_path, data.size.to_i64, [{frame.logical_start, frame.logical_end}], vector_budget,
    )
    scalar = CrystalClick::CompressedMarkReader.read_single_range(
      data_path, data.size.to_i64, frame.logical_start, frame.logical_end, scalar_budget,
    )
    scalar.should eq(vector[0])
    scalar_budget.charge_snapshot.should eq(vector_budget.charge_snapshot)
  end

  it "keeps partial, empty, multiframe, and MULTIPLE ranges on the full-index path" do
    first = w124_oracle_frame(Bytes[1_u8, 2_u8, 3_u8, 4_u8])
    second = w124_oracle_frame(Bytes[5_u8, 6_u8, 7_u8, 8_u8])
    stream = IO::Memory.new
    stream.write(first)
    stream.write(second)
    data = stream.to_slice
    limits = CrystalClick::CompressedStreamLimits.new

    {
      {1_i64, 3_i64, 2_i64},
      {4_i64, 4_i64, 2_i64},
      {0_i64, 8_i64, 2_i64},
    }.each do |start, finish, expected_records|
      admission_budget = w124_oracle_read_budget(limits)
      admission = CrystalClick::CompressedFrameIndex.admit_single_range(
        data, limits, admission_budget, {start, finish},
      )
      admission.should be_a(CrystalClick::CompressedFrameIndex)
      admission_budget.record_count.should eq(expected_records)
    end

    w124_oracle_files(data, Bytes.empty) do |path, _|
      { {1_i64, 3_i64, Bytes[2_u8, 3_u8]},
       {4_i64, 4_i64, Bytes.empty},
       {0_i64, 8_i64, Bytes[1_u8, 2_u8, 3_u8, 4_u8, 5_u8, 6_u8, 7_u8, 8_u8]} }.each do |start, finish, expected|
        vector_budget = w124_oracle_read_budget(limits)
        scalar_budget = w124_oracle_read_budget(limits)
        vector = CrystalClick::CompressedMarkReader.read_ranges(
          path, data.size.to_i64, [{start, finish}], vector_budget,
        )
        scalar = CrystalClick::CompressedMarkReader.read_single_range(
          path, data.size.to_i64, start, finish, scalar_budget,
        )
        scalar.should eq(expected)
        scalar.should eq(vector[0])
        scalar_budget.charge_snapshot.should eq(vector_budget.charge_snapshot)
      end
    end

    multiple = w124_oracle_multiple_frame
    multiple_admission_budget = w124_oracle_read_budget(limits)
    multiple_admission = CrystalClick::CompressedFrameIndex.admit_single_range(
      multiple, limits, multiple_admission_budget, {0_i64, 4_i64},
    )
    multiple_admission.should be_a(CrystalClick::CompressedFrameIndex)
    multiple_admission_budget.record_count.should eq(1_i64)

    w124_oracle_files(multiple, Bytes.empty) do |path, _|
      vector_budget = w124_oracle_read_budget(limits)
      scalar_budget = w124_oracle_read_budget(limits)
      vector_error = expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read_ranges(
          path, multiple.size.to_i64, [{0_i64, 4_i64}], vector_budget,
        )
      end
      scalar_error = expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read_single_range(
          path, multiple.size.to_i64, 0_i64, 4_i64, scalar_budget,
        )
      end
      scalar_error.message.should eq(vector_error.message)
      scalar_budget.charge_snapshot.should eq(vector_budget.charge_snapshot)
    end
  end

  it "reports a late malformed header before the touched checksum or result cap" do
    first = w124_oracle_frame(Bytes[0x41_u8, 0x42_u8, 0x43_u8, 0x44_u8])
    second = w124_oracle_frame(Bytes[0x51_u8, 0x52_u8, 0x53_u8, 0x54_u8])
    stream = IO::Memory.new
    stream.write(first)
    stream.write(second)
    data = stream.to_slice
    data[0] ^= 0x01_u8
    second_header = first.size + CrystalClick::CompressedBlock::CHECKSUM_SIZE
    w124_oracle_write_u32(data, second_header + 1, 1_u32)
    limits = CrystalClick::CompressedStreamLimits.new(max_result_bytes: 0)

    w124_oracle_files(data, Bytes.empty) do |path, _|
      vector_budget = w124_oracle_read_budget(limits)
      scalar_budget = w124_oracle_read_budget(limits)
      vector_error = expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read_ranges(
          path, data.size.to_i64, [{0_i64, 4_i64}], vector_budget,
        )
      end
      scalar_error = expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read_single_range(
          path, data.size.to_i64, 0_i64, 4_i64, scalar_budget,
        )
      end
      scalar_error.message.should eq(vector_error.message)
      scalar_error.message.not_nil!.should contain("compressed frame size is invalid")
      scalar_budget.charge_snapshot.should eq(vector_budget.charge_snapshot)
      scalar_budget.decoded_byte_count.should eq(0_i64)
      scalar_budget.result_byte_count.should eq(0_i64)
      scalar_budget.record_count.should eq(3_i64)
    end
  end

  it "preserves the consumed record prefix when the second header exceeds budget" do
    data = w124_oracle_many_frames(3)[0]
    limits = CrystalClick::CompressedStreamLimits.new(max_records: 2)

    w124_oracle_files(data, Bytes.empty) do |path, _|
      vector_budget = w124_oracle_read_budget(limits)
      scalar_budget = w124_oracle_read_budget(limits)
      vector_error = expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read_ranges(
          path, data.size.to_i64, [{0_i64, 4_i64}], vector_budget,
        )
      end
      scalar_error = expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read_single_range(
          path, data.size.to_i64, 0_i64, 4_i64, scalar_budget,
        )
      end
      scalar_error.message.should eq(vector_error.message)
      scalar_error.message.not_nil!.should contain("header-record limit exceeded")
      scalar_budget.charge_snapshot.should eq(vector_budget.charge_snapshot)
      scalar_budget.record_count.should eq(2_i64)
      scalar_budget.decoded_byte_count.should eq(0_i64)
      scalar_budget.result_byte_count.should eq(0_i64)
    end
  end

  it "accepts same-size changed geometry through a retained mmap cache" do
    original_first = w124_oracle_frame(Bytes[0xa1_u8])
    original_second = w124_oracle_frame(Bytes[0xb1_u8, 0xb2_u8])
    changed_first = w124_oracle_frame(Bytes[0xc1_u8, 0xc2_u8])
    changed_second = w124_oracle_frame(Bytes[0xd1_u8])
    original = IO::Memory.new
    original.write(original_first)
    original.write(original_second)
    changed = IO::Memory.new
    changed.write(changed_first)
    changed.write(changed_second)
    original_data = original.to_slice
    changed_data = changed.to_slice
    changed_data.size.should eq(original_data.size)

    w124_oracle_files(original_data, Bytes.empty) do |path, _|
      stamp = Time.unix(1_700_000_000)
      File.utime(stamp, stamp, path)
      original_info = File.info(path)
      cache = CrystalClick::CompactRetainedDataMappingCache.new(path, original_data.size.to_i64)
      begin
        CrystalClick::CompressedMarkReader.read_single_range(
          path, original_data.size.to_i64, 0_i64, 1_i64, w124_oracle_read_budget,
          retained_mapping_cache: cache,
        ).should eq(Bytes[0xa1_u8])

        File.open(path, "wb") { |file| file.write(changed_data) }
        File.utime(stamp, stamp, path)
        changed_info = File.info(path)
        changed_info.same_file?(original_info).should be_true
        changed_info.size.should eq(original_info.size)
        changed_info.modification_time.should eq(original_info.modification_time)

        limits = CrystalClick::CompressedStreamLimits.new
        vector_budget = w124_oracle_read_budget(limits)
        scalar_budget = w124_oracle_read_budget(limits)
        vector = CrystalClick::CompressedMarkReader.read_ranges(
          path, changed_data.size.to_i64, [{0_i64, 2_i64}], vector_budget,
          retained_mapping_cache: cache,
        )
        scalar = CrystalClick::CompressedMarkReader.read_single_range(
          path, changed_data.size.to_i64, 0_i64, 2_i64, scalar_budget,
          retained_mapping_cache: cache,
        )
        scalar.should eq(Bytes[0xc1_u8, 0xc2_u8])
        scalar.should eq(vector[0])
        scalar_budget.charge_snapshot.should eq(vector_budget.charge_snapshot)
      ensure
        cache.close
      end
    end
  end
end

describe "CompressedMarkReader caller-owned ranges" do
  it "charges an indexed singleton before validating its coordinates" do
    data = w124_oracle_frame(Bytes[1_u8, 2_u8, 3_u8, 4_u8])
    limits = CrystalClick::CompressedStreamLimits.new(max_records: 1, max_decoded_bytes: 4, max_result_bytes: 2)
    scalar_budget = w124_oracle_read_budget(limits)
    vector_budget = w124_oracle_read_budget(limits)
    index = CrystalClick::CompressedFrameIndex.new(data, limits, w124_oracle_read_budget(limits))

    scalar = CrystalClick::CompressedMarkReader.read_single_range_indexed(data, index, 1_i64, 3_i64, scalar_budget)
    vector = CrystalClick::CompressedMarkReader.read_ranges_indexed(data, index, [{1_i64, 3_i64}], vector_budget)
    scalar.should eq(Bytes[2_u8, 3_u8])
    scalar.should eq(vector[0])
    scalar_budget.charge_snapshot.should eq(vector_budget.charge_snapshot)

    expect_raises(CrystalClick::CorruptPartError, "compressed stream header-record limit exceeded") do
      CrystalClick::CompressedMarkReader.read_single_range_indexed(data, index, -1_i64, 3_i64, scalar_budget)
    end
    scalar_budget.charge_snapshot.should eq(vector_budget.charge_snapshot)
  end

  it "reads the full enclosing interval when a later range is nested inside it" do
    first = Bytes[1_u8, 2_u8, 3_u8, 4_u8]
    second = Bytes[5_u8, 6_u8, 7_u8, 8_u8]
    stream = IO::Memory.new
    stream.write(w124_oracle_frame(first))
    stream.write(w124_oracle_frame(second))
    data = stream.to_slice
    ranges = [{1_i64, 3_i64}, {0_i64, 8_i64}, {4_i64, 4_i64}]
    expected = [Bytes[2_u8, 3_u8], Bytes[1_u8, 2_u8, 3_u8, 4_u8, 5_u8, 6_u8, 7_u8, 8_u8], Bytes.empty]

    ordinary_budget = w124_oracle_read_budget
    w124_oracle_files(data, Bytes.empty) do |data_path, _|
      CrystalClick::CompressedMarkReader.read_ranges(data_path, data.size.to_i64, ranges, ordinary_budget).should eq(expected)
    end

    indexed_budget = w124_oracle_read_budget
    index = CrystalClick::CompressedFrameIndex.new(data, indexed_budget.limits, w124_oracle_read_budget)
    CrystalClick::CompressedMarkReader.read_ranges_indexed(data, index, ranges, indexed_budget).should eq(expected)
    indexed_budget.decoded_byte_count.should eq(ordinary_budget.decoded_byte_count)
    indexed_budget.decoded_byte_count.should eq(8_i64)
    indexed_budget.result_byte_count.should eq(ordinary_budget.result_byte_count)
    indexed_budget.result_byte_count.should eq(10_i64)
  end

  it "fills only the destination slice and bypasses scratch for a complete frame" do
    raw = Bytes[1_u8, 2_u8, 3_u8, 4_u8]
    frame = w124_oracle_frame(raw)
    destination = Bytes.new(6, 0xff_u8)
    workspace = CrystalClick::CompressedBlock::DecodeWorkspace.new
    scratch = workspace.buffer_for(4)
    scratch.fill(0xfe_u8)
    budget = w124_oracle_read_budget

    w124_oracle_files(frame, Bytes.empty) do |data_path, _|
      CrystalClick::CompressedMarkReader.read_range_into(
        data_path, frame.size.to_i64, 0_i64, 4_i64, destination[1, 4], workspace, budget,
      )
    end

    destination.should eq(Bytes[0xff_u8, 1_u8, 2_u8, 3_u8, 4_u8, 0xff_u8])
    scratch.should eq(Bytes.new(4, 0xfe_u8))
    budget.decoded_byte_count.should eq(4_i64)
    budget.result_byte_count.should eq(4_i64)
  end

  it "checks the full touched work and frame checksum before writing into the caller's storage" do
    frame = w124_oracle_frame(Bytes[1_u8, 2_u8, 3_u8, 4_u8])
    destination = Bytes.new(4, 0xff_u8)
    workspace = CrystalClick::CompressedBlock::DecodeWorkspace.new
    limits = CrystalClick::CompressedStreamLimits.new(max_decoded_bytes: 3)
    w124_oracle_files(frame, Bytes.empty) do |data_path, _|
      expect_raises(CrystalClick::CorruptPartError, /decoded.*limit/) do
        CrystalClick::CompressedMarkReader.read_range_into(
          data_path, frame.size.to_i64, 1_i64, 3_i64, destination[1, 2], workspace, w124_oracle_read_budget(limits),
        )
      end
      destination.should eq(Bytes.new(4, 0xff_u8))
    end

    frame[0] ^= 1_u8
    w124_oracle_files(frame, Bytes.empty) do |data_path, _|
      expect_raises(CrystalClick::CorruptPartError, /checksum/) do
        CrystalClick::CompressedMarkReader.read_range_into(
          data_path, frame.size.to_i64, 0_i64, 4_i64, destination, workspace, w124_oracle_read_budget,
        )
      end
      destination.should eq(Bytes.new(4, 0xff_u8))
    end
  end

  it "charges no decoded work for an empty interval inside a frame" do
    frame = w124_oracle_frame(Bytes[1_u8, 2_u8, 3_u8, 4_u8])
    frame[0] ^= 1_u8
    budget = w124_oracle_read_budget(CrystalClick::CompressedStreamLimits.new(max_decoded_bytes: 0))
    w124_oracle_files(frame, Bytes.empty) do |data_path, _|
      CrystalClick::CompressedMarkReader.read_range_into(
        data_path, frame.size.to_i64, 2_i64, 2_i64, Bytes.empty,
        CrystalClick::CompressedBlock::DecodeWorkspace.new, budget,
      )
    end
    budget.record_count.should eq(2_i64)
    budget.file_byte_count.should eq(frame.size.to_i64)
    budget.decoded_byte_count.should eq(0_i64)
    budget.result_byte_count.should eq(0_i64)
  end
end

describe "W124 transport preflight and file-boundary controls" do
  it "preflights the aggregate mark/header record limit before validating a late malformed row count" do
    first = w124_oracle_frame(Bytes[0x41_u8])
    marks = w124_oracle_marks([
      {0_u64, 0_u64, 1_u64}, {0_u64, 0_u64, 1_u64},
      {0_u64, 0_u64, 1_u64}, {0_u64, 0_u64, UInt64::MAX},
      {first.size.to_u64, 0_u64, 0_u64},
    ])
    limits = CrystalClick::CompressedStreamLimits.new(max_records: 2)
    budget = w124_oracle_read_budget(limits)
    w124_oracle_files(first, marks) do |data_path, marks_path|
      error = expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read(data_path, marks_path,
          expected_data_size: first.size.to_i64, expected_mark_size: marks.size.to_i64,
          first_mark: 0, mark_count: 0, budget: budget)
      end
      error.message.not_nil!.should match(/record.*limit/i)
      budget.record_count.should be <= limits.max_records
    end
  end

  it "preflights retained window bytes against the result limit" do
    data = w124_oracle_frame(Bytes[0x41_u8, 0x42_u8, 0x43_u8])
    marks = w124_oracle_marks([
      {0_u64, 0_u64, 2_u64}, {data.size.to_u64, 0_u64, 0_u64},
    ])
    budget = w124_oracle_read_budget(CrystalClick::CompressedStreamLimits.new(max_result_bytes: 2))
    w124_oracle_files(data, marks) do |data_path, marks_path|
      error = expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read(data_path, marks_path,
          expected_data_size: data.size.to_i64, expected_mark_size: marks.size.to_i64,
          first_mark: 0, mark_count: 1, budget: budget)
      end
      error.message.not_nil!.should match(/result.*limit/i)
    end
  end

  it "uses read_all for the full metadata suffix and verifies every frame checksum" do
    first = w124_oracle_frame(Bytes[0x41_u8, 0x42_u8])
    suffix = w124_oracle_frame(Bytes[0x53_u8, 0x55_u8, 0x46_u8])
    data = Bytes.new(first.size + suffix.size)
    first.copy_to(data[0, first.size])
    suffix.copy_to(data[first.size, suffix.size])
    w124_oracle_files(data, w124_oracle_marks([{0_u64, 0_u64, 0_u64}])) do |data_path, _|
      CrystalClick::CompressedMarkReader.read_all(data_path, expected_size: data.size.to_i64).should eq(
        Bytes[0x41_u8, 0x42_u8, 0x53_u8, 0x55_u8, 0x46_u8]
      )
    end
    expect_raises(ArgumentError) do
      CrystalClick::CompressedMarkWriter.encode_all(Bytes.empty)
    end
    w124_oracle_files(Bytes.empty, Bytes.empty) do |data_path, _|
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read_all(data_path, expected_size: 0_i64)
      end
    end

    corrupted_suffix = data.dup
    corrupted_suffix[first.size] ^= 1_u8
    w124_oracle_files(corrupted_suffix, w124_oracle_marks([{0_u64, 0_u64, 0_u64}])) do |data_path, _|
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read_all(data_path, expected_size: corrupted_suffix.size.to_i64)
      end
    end
  end

  it "admits the paired empty lane only with the canonical zero terminal and zero prefix" do
    files = CrystalClick::CompressedMarkWriter.encode(Bytes.empty, [0_u64], [] of UInt64)
    files.data.should be_empty
    files.marks.should eq(w124_oracle_marks([{0_u64, 0_u64, 0_u64}]))
    w124_oracle_files(files.data, files.marks) do |data_path, marks_path|
      window = CrystalClick::CompressedMarkReader.read(data_path, marks_path,
        expected_data_size: 0_i64, expected_mark_size: 24_i64)
      window.bytes.should be_empty
      window.offsets.should eq([0_u64])
      window.rows_per_mark.should be_empty
      window.prefix_size.should eq(0)
    end

    invalid = w124_oracle_marks([{0_u64, 1_u64, 0_u64}])
    w124_oracle_files(Bytes.empty, invalid) do |data_path, marks_path|
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read(data_path, marks_path,
          expected_data_size: 0_i64, expected_mark_size: invalid.size.to_i64)
      end
    end

    nonempty = w124_oracle_frame(Bytes[0x41_u8])
    nonempty_terminal = w124_oracle_marks([{nonempty.size.to_u64, 0_u64, 0_u64}])
    w124_oracle_files(nonempty, nonempty_terminal) do |data_path, marks_path|
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read(data_path, marks_path,
          expected_data_size: nonempty.size.to_i64, expected_mark_size: nonempty_terminal.size.to_i64,
          first_mark: 0, mark_count: 0)
      end
    end
    expect_raises(ArgumentError) do
      CrystalClick::CompressedMarkWriter.encode(Bytes[0x41_u8], [0_u64], [] of UInt64)
    end
  end

  it "retains positive outer-row marks for an all-empty lane" do
    files = CrystalClick::CompressedMarkWriter.encode(Bytes.empty,
      [0_u64, 0_u64, 0_u64], [2_u64, 2_u64])
    files.data.should be_empty
    files.marks.should eq(w124_oracle_marks([
      {0_u64, 0_u64, 2_u64}, {0_u64, 0_u64, 2_u64}, {0_u64, 0_u64, 0_u64},
    ]))
    w124_oracle_files(files.data, files.marks) do |data_path, marks_path|
      window = CrystalClick::CompressedMarkReader.read(data_path, marks_path,
        expected_data_size: 0_i64, expected_mark_size: 72_i64,
        first_mark: 0, mark_count: 2)
      window.bytes.should be_empty
      window.offsets.should eq([0_u64, 0_u64, 0_u64])
      window.rows_per_mark.should eq([2_u64, 2_u64])
    end
  end

  it "returns detached selected bytes after the mapped source file changes" do
    raw = Bytes[0x41_u8, 0x42_u8]
    data = w124_oracle_frame(raw)
    marks = w124_oracle_marks([
      {0_u64, 0_u64, 1_u64}, {data.size.to_u64, 0_u64, 0_u64},
    ])
    w124_oracle_files(data, marks) do |data_path, marks_path|
      window = CrystalClick::CompressedMarkReader.read(data_path, marks_path,
        expected_data_size: data.size.to_i64, expected_mark_size: marks.size.to_i64,
        first_mark: 0, mark_count: 1)
      window.bytes.should eq(raw)

      File.open(data_path, "r+") do |io|
        io.seek(CrystalClick::CompressedBlock::FRAME_HEADER_SIZE + 1)
        io.write_byte(0x5a_u8)
      end
      window.bytes.should eq(raw)
    end
  end

  it "rejects symlinked inputs, mismatched path sizes, invalid windows and a write budget on a read" do
    data = w124_oracle_frame(Bytes[0x41_u8])
    marks = w124_oracle_marks([
      {0_u64, 0_u64, 1_u64}, {data.size.to_u64, 0_u64, 0_u64},
    ])
    w124_oracle_files(data, marks) do |data_path, marks_path|
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read(data_path, marks_path,
          expected_data_size: data.size.to_i64 + 1, expected_mark_size: marks.size.to_i64)
      end
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read(data_path, marks_path,
          expected_data_size: data.size.to_i64, expected_mark_size: marks.size.to_i64 - 1)
      end
      {-1, 2}.each do |first_mark|
        expect_raises(ArgumentError) do
          CrystalClick::CompressedMarkReader.read(data_path, marks_path,
            expected_data_size: data.size.to_i64, expected_mark_size: marks.size.to_i64,
            first_mark: first_mark, mark_count: 0)
        end
      end
      expect_raises(ArgumentError) do
        CrystalClick::CompressedMarkReader.read(data_path, marks_path,
          expected_data_size: data.size.to_i64, expected_mark_size: marks.size.to_i64,
          first_mark: 0, mark_count: -1)
      end
      expect_raises(ArgumentError) do
        CrystalClick::CompressedMarkReader.read(data_path, marks_path,
          expected_data_size: data.size.to_i64, expected_mark_size: marks.size.to_i64,
          budget: CrystalClick::CompressedStreamBudget.new(CrystalClick::CompressedStreamLimits.new, writing: true))
      end
      expect_raises(ArgumentError) do
        CrystalClick::CompressedMarkReader.read_all(data_path,
          expected_size: data.size.to_i64,
          budget: CrystalClick::CompressedStreamBudget.new(CrystalClick::CompressedStreamLimits.new, writing: true))
      end

      link_path = File.tempname("crystal-click-w124-oracle-link")
      begin
        File.symlink(data_path, link_path)
        expect_raises(CrystalClick::CorruptPartError) do
          CrystalClick::CompressedMarkReader.read(link_path, marks_path,
            expected_data_size: data.size.to_i64, expected_mark_size: marks.size.to_i64)
        end
      ensure
        File.delete(link_path) if File.exists?(link_path)
      end

      marks_link_path = File.tempname("crystal-click-w124-oracle-marks-link")
      begin
        File.symlink(marks_path, marks_link_path)
        expect_raises(CrystalClick::CorruptPartError) do
          CrystalClick::CompressedMarkReader.read(data_path, marks_link_path,
            expected_data_size: data.size.to_i64, expected_mark_size: marks.size.to_i64)
        end
      ensure
        File.delete(marks_link_path) if File.exists?(marks_link_path)
      end
    end
  end

  it "classifies truncated frame headers as corrupt and unknown checksummed codecs as unsupported" do
    complete = w124_oracle_frame(Bytes[0x41_u8])
    truncated = complete[0, CrystalClick::CompressedBlock::FRAME_HEADER_SIZE - 1]
    truncated_marks = w124_oracle_marks([
      {0_u64, 0_u64, 1_u64}, {truncated.size.to_u64, 0_u64, 0_u64},
    ])
    w124_oracle_files(truncated, truncated_marks) do |data_path, marks_path|
      expect_raises(CrystalClick::CorruptPartError) do
        CrystalClick::CompressedMarkReader.read(data_path, marks_path,
          expected_data_size: truncated.size.to_i64, expected_mark_size: truncated_marks.size.to_i64)
      end
    end

    unknown = w124_oracle_frame(Bytes[0x41_u8])
    unknown[CrystalClick::CompressedBlock::CHECKSUM_SIZE] = 0x83_u8
    payload_size = unknown.size - CrystalClick::CompressedBlock::CHECKSUM_SIZE
    w124_oracle_write_hash(unknown, 0,
      CrystalClick::CityHashV1.hash128(unknown[CrystalClick::CompressedBlock::CHECKSUM_SIZE, payload_size]))
    unknown_marks = w124_oracle_marks([
      {0_u64, 0_u64, 1_u64}, {unknown.size.to_u64, 0_u64, 0_u64},
    ])
    w124_oracle_files(unknown, unknown_marks) do |data_path, marks_path|
      expect_raises(CrystalClick::UnsupportedFormatError) do
        CrystalClick::CompressedMarkReader.read(data_path, marks_path,
          expected_data_size: unknown.size.to_i64, expected_mark_size: unknown_marks.size.to_i64)
      end
    end
  end

  it "rejects invalid writer domains and resource limits before returning framed files" do
    bytes = Bytes[0x41_u8, 0x42_u8, 0x43_u8]
    expect_raises(ArgumentError) do
      CrystalClick::CompressedMarkWriter.encode(bytes, [0_u64, 3_u64], [] of UInt64)
    end
    expect_raises(ArgumentError) do
      CrystalClick::CompressedMarkWriter.encode(bytes, [1_u64, 3_u64], [1_u64])
    end
    expect_raises(ArgumentError) do
      CrystalClick::CompressedMarkWriter.encode(bytes, [0_u64, 2_u64, 1_u64], [1_u64, 1_u64])
    end
    expect_raises(ArgumentError) do
      CrystalClick::CompressedMarkWriter.encode(bytes, [0_u64, 2_u64], [1_u64], prefix_size: 2, frame_bytes: 1)
    end
    expect_raises(ArgumentError) do
      CrystalClick::CompressedMarkWriter.encode(bytes, [0_u64, 3_u64], [1_u64], frame_bytes: 0)
    end

    write_budget = CrystalClick::CompressedStreamBudget.new(
      CrystalClick::CompressedStreamLimits.new(max_result_bytes: 1), writing: true
    )
    expect_raises(CrystalClick::UnsupportedFormatError) do
      CrystalClick::CompressedMarkWriter.encode(bytes, [0_u64, 3_u64], [1_u64], budget: write_budget)
    end
    expect_raises(ArgumentError) do
      CrystalClick::CompressedMarkWriter.encode(bytes, [0_u64, 3_u64], [1_u64], budget: w124_oracle_read_budget)
    end
  end
end
