require "./spec_helper"

private def wide_lengths_encode(values : Array(UInt64), origin : Int32 = 0) : Bytes
  encoded = Bytes.new(origin + values.size * 8 + 1, 0xa5_u8)
  values.each_with_index do |value, row|
    8.times do |byte|
      encoded[origin + row * 8 + byte] = ((value >> (byte * 8)) & 0xff_u64).to_u8
    end
  end
  encoded[origin, values.size * 8]
end

# This oracle intentionally uses byte-at-a-time shifts instead of the
# production little-endian decoder or its vector prefix implementation.
private def wide_lengths_scalar_oracle(bytes : Bytes) : Array(UInt64)
  raise "oracle requires complete UInt64 lanes" unless bytes.size % 8 == 0

  values = Array(UInt64).new(bytes.size // 8)
  row = 0
  while row < bytes.size // 8
    value = 0_u64
    8.times do |byte|
      value |= bytes[row * 8 + byte].to_u64 << (byte * 8)
    end
    values << value
    row += 1
  end
  values
end

private def wide_lengths_pattern(rows : Int32) : Array(UInt64)
  Array(UInt64).new(rows) do |row|
    if (row + rows) % 7 == 0
      0_u64
    else
      ((row * 29 + rows * 11) % 23).to_u64
    end
  end
end

private def wide_lengths_assert_decodes(bytes : Bytes) : Nil
  expected = wide_lengths_scalar_oracle(bytes)
  total = 0_u64
  expected.each { |length| total += length }
  total_i32 = total.to_i32

  payload = Bytes.new(total_i32)
  payload.size.times do |index|
    payload[index] = ((index * 37 + 0x5b) & 0xff).to_u8
  end

  mark = CrystalClick::WidePart::PackedStringMark.read(bytes, total_i32) do |checked_total|
    checked_total.should eq(total_i32)
    payload
  end
  mark.size.should eq(expected.size)

  # Inspect every row, including rows a later callback window might skip.
  start = 0_i32
  expected.each_with_index do |length, row|
    value = mark.read_only_string(row)
    value.bytesize.should eq(length.to_i32)
    length.to_i32.times do |byte|
      value[byte].should eq(payload[start + byte])
    end
    start += length.to_i32
  end

  skip = expected.size // 3
  count = expected.size - skip
  selected = mark.materialize(skip.to_i32, count.to_i32)
  selected.map(&.bytesize).should eq(expected[skip, count].map(&.to_i32))
end

private def wide_lengths_expect_rejection(bytes : Bytes, max_bytes : Int, message : String) : Nil
  yielded = false
  error = expect_raises(CrystalClick::CorruptPartError) do
    CrystalClick::WidePart::PackedStringMark.read(bytes, max_bytes) do |_total|
      yielded = true
      Bytes.empty
    end
  end
  (error.message || "").should contain(message)
  yielded.should be_false
end

describe CrystalClick::WidePart::PackedStringMark do
  it "matches an independent scalar oracle across every short tail, tile boundary, and input alignment" do
    # 0..130 exercises every SIMD tail length and crosses the 32, 64, and 128
    # row boundaries. Slices begin at every byte alignment in repeated cycles.
    0.upto(130) do |rows|
      values = wide_lengths_pattern(rows.to_i32)
      origin = (rows % 16).to_i32
      wide_lengths_assert_decodes(wide_lengths_encode(values, origin))
    end
  end

  it "preserves the 32768 lane threshold and the 65536 row cap" do
    wide_lengths_assert_decodes(wide_lengths_encode(Array(UInt64).new(8, 32767_u64)))

    8.times do |lane|
      values = Array(UInt64).new(8, 1_u64)
      values[lane] = 32768_u64
      wide_lengths_assert_decodes(wide_lengths_encode(values))
    end

    [65535, 65536, 65537].each do |rows|
      values = Array(UInt64).new(rows) do |row|
        row % 11 == 0 ? 0_u64 : (row % 5 + 1).to_u64
      end
      wide_lengths_assert_decodes(wide_lengths_encode(values))
    end
  end

  it "rejects every high input bit without yielding, even when a vector sum could wrap small" do
    15.upto(63) do |bit|
      values = Array(UInt64).new(8, 0_u64)
      lane = (bit - 15) % 8
      values[lane] = 1_u64 << bit
      message = if values[lane] > CrystalClick::WidePart::MAX_DATA_FILE_BYTES.to_u64
                  "String size exceeds selected data limit"
                elsif values[lane] > CrystalClick::WidePart::MAX_STRING_RANGE_BYTES.to_u64
                  "String read range exceeds materialization limit"
                else
                  "selected String mark exceeds aggregate materialization limit"
                end
      wide_lengths_expect_rejection(wide_lengths_encode(values), 0, message)
    end

    poisoned = Array(UInt64).new(8, 0_u64)
    poisoned[6] = UInt64::MAX
    poisoned[7] = 1_u64
    wide_lengths_expect_rejection(
      wide_lengths_encode(poisoned), 8, "String size exceeds selected data limit"
    )

    poisoned = Array(UInt64).new(8, 0_u64)
    poisoned[1] = 1_u64 << 63
    poisoned[6] = 1_u64 << 63
    poisoned[7] = 3_u64
    wide_lengths_expect_rejection(
      wide_lengths_encode(poisoned), 3, "String size exceeds selected data limit"
    )
  end

  it "keeps selected aggregate, per-range, data-limit, and truncation failures distinct" do
    wide_lengths_expect_rejection(
      wide_lengths_encode([3_u64, 5_u64]), 7,
      "selected String mark exceeds aggregate materialization limit"
    )
    wide_lengths_expect_rejection(
      wide_lengths_encode([CrystalClick::WidePart::MAX_STRING_RANGE_BYTES.to_u64, 1_u64]),
      Int32::MAX, "String read range exceeds materialization limit"
    )
    wide_lengths_expect_rejection(
      wide_lengths_encode([CrystalClick::WidePart::MAX_DATA_FILE_BYTES.to_u64 + 1_u64]),
      Int32::MAX, "String size exceeds selected data limit"
    )
    wide_lengths_expect_rejection(Bytes[0x01_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8, 0x00_u8],
      Int32::MAX, "truncated String length")
  end

  it "finds late tail corruption and vector-eligible range overflow before requesting payload" do
    data_overflow = CrystalClick::WidePart::MAX_DATA_FILE_BYTES.to_u64 + 1_u64

    late_tail = Array(UInt64).new(16, 2_u64)
    late_tail << data_overflow
    wide_lengths_expect_rejection(
      wide_lengths_encode(late_tail), 4, "String size exceeds selected data limit"
    )

    # 8 * 1024 valid lanes already exceed the selected budget. The final
    # complete vector group still has to reject its poisoned last lane first.
    long_prefix = Array(UInt64).new(8 * 1024, 2_u64)
    final_group = Array(UInt64).new(8, 0_u64)
    final_group[7] = data_overflow
    wide_lengths_expect_rejection(
      wide_lengths_encode(long_prefix + final_group), 4,
      "String size exceeds selected data limit"
    )

    # Every lane remains below the SIMD threshold, but the cumulative byte
    # range crosses 64 MiB. No payload should be requested on this path either.
    vector_eligible_overflow = Array(UInt64).new(4096, 16385_u64)
    wide_lengths_expect_rejection(
      wide_lengths_encode(vector_eligible_overflow), Int32::MAX,
      "String read range exceeds materialization limit"
    )
  end
end

{% if flag?(:linux) || flag?(:darwin) %}
  require "c/sys/mman"

  private lib WideLengthGuardLib
    fun getpagesize : Int32
  end

  private def with_wide_length_guard(&)
    page = WideLengthGuardLib.getpagesize
    ptr = LibC.mmap(nil, 2 * page, LibC::PROT_READ | LibC::PROT_WRITE,
      LibC::MAP_PRIVATE | LibC::MAP_ANON, -1, 0_i64)
    raise "guard mmap failed" if ptr == LibC::MAP_FAILED
    begin
      boundary = ptr.as(UInt8*) + page
      LibC.mprotect(boundary.as(Void*), page, LibC::PROT_NONE).should eq(0)
      yield boundary
    ensure
      LibC.munmap(ptr, 2 * page).should eq(0)
    end
  end

  describe CrystalClick::WidePart::PackedStringMark do
    it "reads exact input slices ending at an inaccessible page for every SIMD tail" do
      with_wide_length_guard do |boundary|
        0.upto(130) do |rows|
          values = wide_lengths_pattern(rows.to_i32)
          byte_count = rows * 8
          lengths = Slice.new(boundary - byte_count, byte_count)
          values.each_with_index do |value, row|
            8.times do |byte|
              lengths[row * 8 + byte] = ((value >> (byte * 8)) & 0xff_u64).to_u8
            end
          end
          wide_lengths_assert_decodes(lengths)
        end
      end
    end
  end
{% end %}
