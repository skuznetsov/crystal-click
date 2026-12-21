require "./spec_helper"

private def cursor_word(io : IO, value : UInt64) : Nil
  8.times { |i| io.write_byte(((value >> (8 * i)) & 255_u64).to_u8) }
end

# Independent literal-only LZ4 frames with authenticated headers.
private def cursor_frames(chunks : Array(Bytes)) : Bytes
  output = IO::Memory.new
  chunks.each do |chunk|
    raise "literal size" unless 0 < chunk.size < 15
    payload = IO::Memory.new
    payload.write_byte(CrystalClick::CompressedBlock::METHOD_LZ4)
    payload.write_bytes((10 + chunk.size).to_u32, IO::ByteFormat::LittleEndian)
    payload.write_bytes(chunk.size.to_u32, IO::ByteFormat::LittleEndian)
    payload.write_byte((chunk.size << 4).to_u8)
    payload.write(chunk)
    hash = CrystalClick::CityHashV1.hash128(payload.to_slice)
    cursor_word(output, hash[0])
    cursor_word(output, hash[1])
    output.write(payload.to_slice)
  end
  output.to_slice
end

private def cursor_counts(budget : CrystalClick::CompressedStreamBudget)
  {budget.record_count, budget.decoded_byte_count, budget.result_byte_count}
end

describe "Compact scan frame cursor geometry changes" do
  it "refreshes a mutated seed without charging phantom frames or altering the admitted index" do
    data = cursor_frames([Bytes[1, 2, 3], Bytes[4, 5, 6]])
    limits = CrystalClick::CompressedStreamLimits.new(max_records: 2)
    {true, false}.each do |extra|
      seed = CrystalClick::CompressedFrameIndex.new(data, limits, CrystalClick::CompressedStreamBudget.new(limits))
      if extra
        seed.frames << seed.frames.last
      else
        seed.frames.pop
      end
      original = seed.frames.dup
      budget = CrystalClick::CompressedStreamBudget.new(limits)
      cursor = CrystalClick::CompactScanFrameCursor.new(budget, seed)
      cursor.read(data, 2_i64, 5_i64, budget).should eq(Bytes[3, 4, 5])
      budget.record_count.should eq(2)
      seed.frames.should eq(original)
    end
  end

  it "rejects an unsupported method even if the seed and live byte agree outside the selection" do
    data = cursor_frames([Bytes[1, 2, 3], Bytes[4, 5, 6]])
    budget = CrystalClick::CompressedStreamBudget.read_default
    seed = CrystalClick::CompressedFrameIndex.new(data, budget.limits, CrystalClick::CompressedStreamBudget.read_default)
    last = seed.frames.last
    data[last.compressed_offset.to_i + CrystalClick::CompressedBlock::CHECKSUM_SIZE] = 0xff_u8
    seed.frames[1] = CrystalClick::CompressedFrameDescriptor.new(
      last.compressed_offset, last.end_offset, last.logical_start, last.logical_end, 0xff_u8)
    cursor = CrystalClick::CompactScanFrameCursor.new(budget, seed)
    expect_raises(CrystalClick::UnsupportedFormatError, /unsupported ClickHouse compression method/) do
      cursor.read(data, 0_i64, 2_i64, budget)
    end
    cursor_counts(budget).should eq({2_i64, 0_i64, 0_i64})
  end

  it "reads a valid replacement with changed frame boundaries like a fresh cursor" do
    original = cursor_frames([Bytes[1, 2, 3, 4, 5], Bytes[6, 7, 8, 9, 10], Bytes[11, 12, 13, 14, 15]])
    replacement = cursor_frames([Bytes[1, 2, 3, 4], Bytes[5, 6, 7, 8, 9, 10], Bytes[11, 12, 13, 14, 15]])
    limits = CrystalClick::CompressedStreamLimits.new
    budget = CrystalClick::CompressedStreamBudget.new(limits)
    cursor = CrystalClick::CompactScanFrameCursor.new(budget)
    cursor.read(original, 0_i64, 3_i64, budget).should eq(Bytes[1, 2, 3])
    fresh_budget = CrystalClick::CompressedStreamBudget.with_initial_charges(limits, budget.charge_snapshot)
    fresh = CrystalClick::CompactScanFrameCursor.new(fresh_budget)
    cursor.read(replacement, 3_i64, 12_i64, budget).should eq(Bytes[4, 5, 6, 7, 8, 9, 10, 11, 12])
    fresh.read(replacement, 3_i64, 12_i64, fresh_budget).should eq(Bytes[4, 5, 6, 7, 8, 9, 10, 11, 12])
    budget.record_count.should eq(fresh_budget.record_count)
    budget.result_byte_count.should eq(fresh_budget.result_byte_count)
    budget.decoded_byte_count.should eq(fresh_budget.decoded_byte_count)
  end

  it "charges only the fresh scan prefix when a later valid boundary changes" do
    original = cursor_frames([Bytes[1, 2, 3, 4, 5], Bytes[6, 7, 8, 9, 10], Bytes[11, 12, 13, 14, 15]])
    replacement = cursor_frames([Bytes[1, 2, 3, 4, 5], Bytes[6, 7, 8, 9], Bytes[10, 11, 12, 13, 14, 15]])
    [5, 6].each do |capacity|
      limits = CrystalClick::CompressedStreamLimits.new(max_records: capacity)
      budget = CrystalClick::CompressedStreamBudget.new(limits)
      cursor = CrystalClick::CompactScanFrameCursor.new(budget)
      cursor.read(original, 0_i64, 3_i64, budget)
      fresh_budget = CrystalClick::CompressedStreamBudget.with_initial_charges(limits, budget.charge_snapshot)
      fresh = CrystalClick::CompactScanFrameCursor.new(fresh_budget)
      if capacity == 5
        error = expect_raises(CrystalClick::CorruptPartError) { cursor.read(replacement, 5_i64, 12_i64, budget) }
        fresh_error = expect_raises(CrystalClick::CorruptPartError) { fresh.read(replacement, 5_i64, 12_i64, fresh_budget) }
        error.message.should eq("compressed stream header-record limit exceeded")
        error.message.should eq(fresh_error.message)
      else
        cursor.read(replacement, 5_i64, 12_i64, budget).should eq(Bytes[6, 7, 8, 9, 10, 11, 12])
        fresh.read(replacement, 5_i64, 12_i64, fresh_budget).should eq(Bytes[6, 7, 8, 9, 10, 11, 12])
      end
      budget.record_count.should eq(capacity)
      cursor_counts(budget).should eq(cursor_counts(fresh_budget))
    end
  end

  it "preserves the charged prefix and error precedence for a malformed later header" do
    original = cursor_frames([Bytes[1, 2, 3], Bytes[4, 5, 6], Bytes[7, 8, 9]])
    malformed = original.dup
    second_offset = CrystalClick::CompressedBlock::FRAME_HEADER_SIZE + 4
    size_offset = second_offset + CrystalClick::CompressedBlock::CHECKSUM_SIZE + 5
    4.times { |i| malformed[size_offset + i] = 0_u8 }
    [4, 5, 6].each do |capacity|
      limits = CrystalClick::CompressedStreamLimits.new(max_records: capacity)
      budget = CrystalClick::CompressedStreamBudget.new(limits)
      cursor = CrystalClick::CompactScanFrameCursor.new(budget)
      cursor.read(original, 0_i64, 1_i64, budget)
      fresh_budget = CrystalClick::CompressedStreamBudget.with_initial_charges(limits, budget.charge_snapshot)
      fresh = CrystalClick::CompactScanFrameCursor.new(fresh_budget)
      error = expect_raises(CrystalClick::CorruptPartError) { cursor.read(malformed, 1_i64, 2_i64, budget) }
      fresh_error = expect_raises(CrystalClick::CorruptPartError) { fresh.read(malformed, 1_i64, 2_i64, fresh_budget) }
      expected = capacity == 4 ? "compressed stream header-record limit exceeded" : "decompressed frame size is invalid"
      error.message.should eq(expected)
      error.message.should eq(fresh_error.message)
      cursor_counts(budget).should eq(cursor_counts(fresh_budget))
      budget.record_count.should eq(capacity == 4 ? 4 : 5)
    end
  end
end
