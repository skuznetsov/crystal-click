require "./spec_helper"

private def batch_test_mark(rows : Array(Bytes)) : CrystalClick::WidePart::PackedStringMark
  lengths = IO::Memory.new
  total = 0
  rows.each do |row|
    lengths.write_bytes(row.size.to_u64, IO::ByteFormat::LittleEndian)
    total += row.size
  end

  payload = Bytes.new(total)
  position = 0
  rows.each do |row|
    row.each do |byte|
      payload[position] = byte
      position += 1
    end
  end

  CrystalClick::WidePart::PackedStringMark.read(lengths.to_slice, total) do |checked_total|
    checked_total.should eq(total)
    payload
  end
end

private def batch_test_view(rows : Array(Bytes), offset : Int32 = 0, count : Int32 = rows.size) : CrystalClick::WideStringView
  CrystalClick::WideStringView.new(batch_test_mark(rows), offset, count)
end

private def batch_test_rowwise_equal?(left : CrystalClick::WideStringView, right : CrystalClick::WideStringView) : Bool
  return false unless left.size == right.size

  left.size.times do |index|
    return false unless left[index] == right[index]
  end
  true
end

private def batch_test_pattern(size : Int32, salt : Int32) : Bytes
  bytes = Bytes.new(size)
  size.times do |index|
    bytes[index] = ((index * 37 + salt) % 256).to_u8
  end
  bytes
end

private def batch_test_next_random(state : UInt64) : UInt64
  state ^= state << 13
  state ^= state >> 7
  state ^= state << 17
  state
end

private def batch_test_random_rows(seed : UInt64, count : Int32, max_size : Int32) : Array(Bytes)
  state = seed
  rows = Array(Bytes).new(count)
  count.times do
    state = batch_test_next_random(state)
    size = (state % (max_size + 1).to_u64).to_i
    row = Bytes.new(size)
    size.times do |index|
      state = batch_test_next_random(state)
      row[index] = (state & 0xff_u64).to_u8
    end
    rows << row
  end
  rows
end

describe CrystalClick::WideStringView do
  it "compares row bytes across different payload origins, including empty and binary rows" do
    invalid_and_nul = Bytes[0xff_u8, 0x00_u8, 0x80_u8, 0xc3_u8]
    left_rows = [Bytes[0x10_u8, 0x11_u8], Bytes.empty, Bytes[0x61_u8, 0x00_u8, 0x62_u8], invalid_and_nul, Bytes.empty]
    right_rows = [Bytes[0x20_u8, 0x21_u8, 0x22_u8], Bytes.empty, Bytes[0x61_u8, 0x00_u8, 0x62_u8], Bytes[0xff_u8, 0x00_u8, 0x80_u8, 0xc3_u8], Bytes.empty, Bytes[0x30_u8]]

    left = batch_test_view(left_rows, 1, 4)
    right = batch_test_view(right_rows, 1, 4)
    left.bytes_equal?(right).should be_true
    batch_test_rowwise_equal?(left, right).should be_true

    batch_test_view([Bytes.empty, Bytes.empty]).bytes_equal?(batch_test_view([Bytes.empty, Bytes.empty])).should be_true
    batch_test_view([] of Bytes).bytes_equal?(batch_test_view([] of Bytes)).should be_true
  end

  it "rejects a boundary-only shift even when the concatenated payload is identical" do
    left = batch_test_view([Bytes[0x61_u8, 0x62_u8], Bytes[0x63_u8]])
    shifted_boundary = batch_test_view([Bytes[0x61_u8], Bytes[0x62_u8, 0x63_u8]])

    left.size.should eq(shifted_boundary.size)
    (left[0].to_bytes.to_a + left[1].to_bytes.to_a).should eq(shifted_boundary[0].to_bytes.to_a + shifted_boundary[1].to_bytes.to_a)
    left.bytes_equal?(shifted_boundary).should be_false
  end

  it "rejects row-count and per-row byte-size differences" do
    two_rows = batch_test_view([Bytes.empty, Bytes[0x61_u8]])
    one_row = batch_test_view([Bytes[0x61_u8]])
    two_rows.bytes_equal?(one_row).should be_false

    batch_test_view([Bytes[0x61_u8, 0x62_u8]]).bytes_equal?(batch_test_view([Bytes[0x61_u8]])).should be_false
    batch_test_view([Bytes.empty]).bytes_equal?(batch_test_view([] of Bytes)).should be_false
  end

  it "checks vector-sized rows and every short or long tail byte" do
    edge_sizes = [0, 1, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127, 128, 129]
    rows = edge_sizes.map_with_index { |size, index| batch_test_pattern(size, index + 5) }
    matching = batch_test_view(rows)
    matching.bytes_equal?(batch_test_view(rows.map(&.dup))).should be_true

    rows.each_with_index do |row, row_index|
      next if row.empty?

      [0, row.size - 1].uniq.each do |byte_index|
        changed = rows.map(&.dup)
        changed[row_index][byte_index] ^= 0xff_u8
        matching.bytes_equal?(batch_test_view(changed)).should be_false
      end
    end
  end

  it "matches a deterministic row-wise ReadOnlyString oracle across shifted windows" do
    80.times do |iteration|
      row_count = iteration % 37
      left_rows = batch_test_random_rows(0x9e3779b97f4a7c15_u64 ^ iteration.to_u64, row_count, 80)
      right_rows = left_rows.map(&.dup)

      case iteration % 4
      when 0
        unless right_rows.empty?
          index = (iteration * 7) % right_rows.size
          if right_rows[index].empty?
            right_rows[index] = Bytes[0x00_u8]
          else
            last = right_rows[index].size - 1
            right_rows[index][last] ^= 0x80_u8
          end
        end
      when 1
        right_rows << batch_test_random_rows(iteration.to_u64 + 1_u64, 1, 80).first
      when 2
        unless right_rows.empty?
          right_rows.delete_at((iteration * 3) % right_rows.size)
        end
      end

      left_prefix = batch_test_random_rows(iteration.to_u64 + 101_u64, iteration % 4, 12)
      right_prefix = batch_test_random_rows(iteration.to_u64 + 211_u64, (iteration + 1) % 5, 12)
      left_all = left_prefix + left_rows + [Bytes[0xf1_u8]]
      right_all = right_prefix + right_rows + [Bytes[0x0f_u8, 0x00_u8]]
      left = batch_test_view(left_all, left_prefix.size, left_rows.size)
      right = batch_test_view(right_all, right_prefix.size, right_rows.size)

      left.bytes_equal?(right).should eq(batch_test_rowwise_equal?(left, right))
    end
  end

  it "rejects invalid windows and remains valid after collection" do
    mark = batch_test_mark([Bytes.empty, Bytes[0xff_u8, 0x00_u8], Bytes[0x61_u8]])
    [{-1, 0}, {0, -1}, {mark.size + 1, 0}, {mark.size, 1}, {Int32::MAX, 1}, {0, Int32::MAX}].each do |offset, count|
      expect_raises(CrystalClick::BoundsError) { CrystalClick::WideStringView.new(mark, offset, count) }
    end

    left = batch_test_view([Bytes[0x11_u8], Bytes.empty, Bytes[0xff_u8, 0x00_u8, 0x80_u8]])
    retained_left = left
    retained_right = CrystalClick::WideStringView.new(batch_test_mark([Bytes[0x21_u8, 0x22_u8], Bytes[0x11_u8], Bytes.empty, Bytes[0xff_u8, 0x00_u8, 0x80_u8]]), 1, 3)
    retained_row = retained_left[2]
    GC.collect

    retained_left.bytes_equal?(retained_right).should be_true
    retained_row.to_bytes.should eq(Bytes[0xff_u8, 0x00_u8, 0x80_u8])
  end
end
