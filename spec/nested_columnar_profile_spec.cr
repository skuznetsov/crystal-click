require "./spec_helper"

{% if flag?(:nested_columnar_profile) %}
  require "file_utils"
  require "../scripts/support/compact_columnar_mark_fixture"

  # Exercise the same indexed decoder used by the immutable scan.
  private class ProfileScanDecoder
    include CrystalClick::CompactScanFrameDecoder

    @fingerprint : CrystalClick::CompressedFrameFingerprint? = nil
    @decoded : Bytes? = nil

    def read(data : Bytes, index : CrystalClick::CompressedFrameIndex, start : Int64, finish : Int64, budget : CrystalClick::CompressedStreamBudget) : Bytes
      read_bound(data, index, start, finish, budget)
    end
  end

  private def profile_literal_frame(raw : Bytes) : Bytes
    raise "literal frame size" unless raw.size > 0 && raw.size < 15
    payload = IO::Memory.new
    payload.write_byte(CrystalClick::CompressedBlock::METHOD_LZ4)
    payload.write_bytes((10 + raw.size).to_u32, IO::ByteFormat::LittleEndian)
    payload.write_bytes(raw.size.to_u32, IO::ByteFormat::LittleEndian)
    payload.write_byte((raw.size << 4).to_u8)
    payload.write(raw)
    hash = CrystalClick::CityHashV1.hash128(payload.to_slice)
    frame = IO::Memory.new
    hash.each { |word| frame.write_bytes(word, IO::ByteFormat::LittleEndian) }
    frame.write(payload.to_slice)
    frame.to_slice
  end

  describe "nested columnar profile" do
    it "counts one immutable mapping and a separate output allocation per mark" do
      root = File.tempname("compact-profile-")
      begin
        Dir.mkdir(root)
        path = File.join(root, "all_1_1_0")
        type = CrystalClick::BinaryDataType.primitive("UInt64")
        rows = (1_u64..8_u64).map { |i| CrystalClick::BinaryValue.uint64(i) }.to_a
        CompactColumnarMarkFixture.ccm_write_part(path, "items", type, rows, frame_bytes: 4096)
        reader = CrystalClick::CompactBinaryBulkColumnReader.open(path, "items", type, columnar: true)
        CrystalClick::NestedColumnarProfile.start
        begin
          reader.each_columnar_mark(0, 4, immutable: true) { |_| }
          counters = CrystalClick::NestedColumnarProfile.current?.not_nil!
          counters.mapping_calls.should eq(1)
          counters.storage_calls.should eq(4)
          counters.checksum_calls.should eq(4)
        ensure
          CrystalClick::NestedColumnarProfile.finish
        end
      ensure
        FileUtils.rm_rf(root)
      end
    end

    it "counts copies for disjoint ranges in the same frame" do
      data = profile_literal_frame("abcdef".to_slice)
      budget = CrystalClick::CompressedStreamBudget.read_default
      index = CrystalClick::CompressedFrameIndex.new(data, budget.limits, budget)
      CrystalClick::NestedColumnarProfile.start
      result = CrystalClick::CompressedMarkReader.read_ranges_indexed(data, index, [{0_i64, 2_i64}, {4_i64, 6_i64}], budget)
      result.should eq(["ab".to_slice, "ef".to_slice])
      counters = CrystalClick::NestedColumnarProfile.current?.not_nil!
      counters.slice_copy_calls.should eq(2)
      counters.slice_copy_bytes.should eq(4)
      counters.direct_decode_calls.should eq(0)
      CrystalClick::NestedColumnarProfile.finish
    end

    it "counts partial interval copies and aligned direct decodes separately" do
      data = profile_literal_frame("abcdef".to_slice)
      budget = CrystalClick::CompressedStreamBudget.read_default
      index = CrystalClick::CompressedFrameIndex.new(data, budget.limits, budget)

      CrystalClick::NestedColumnarProfile.start
      ProfileScanDecoder.new.read(data, index, 1_i64, 4_i64, budget).should eq("bcd".to_slice)
      partial = CrystalClick::NestedColumnarProfile.current?.not_nil!
      partial.storage_calls.should eq(1)
      partial.mapping_calls.should eq(0)
      partial.slice_copy_calls.should eq(1)
      partial.slice_copy_bytes.should eq(3)
      partial.direct_decode_calls.should eq(0)
      partial.lz4_calls.should eq(1)
      partial.lz4_bytes.should eq(6)
      partial.checksum_calls.should eq(1)
      CrystalClick::NestedColumnarProfile.finish

      CrystalClick::NestedColumnarProfile.start
      ProfileScanDecoder.new.read(data, index, 0_i64, 6_i64, budget).should eq("abcdef".to_slice)
      aligned = CrystalClick::NestedColumnarProfile.current?.not_nil!
      aligned.storage_calls.should eq(1)
      aligned.mapping_calls.should eq(0)
      aligned.slice_copy_calls.should eq(0)
      aligned.slice_copy_bytes.should eq(0)
      aligned.direct_decode_calls.should eq(1)
      aligned.direct_decode_bytes.should eq(6)
      CrystalClick::NestedColumnarProfile.finish
    end
  end
{% end %}
