require "./spec_helper"

private NUMERIC_RANGE_BULK_FIXTURE = File.expand_path("../test/fixtures/public/wide_numeric_mixed/part", __DIR__)

private def check_numeric_range_bulk(name : String, type : T.class, expected : Array(T)) forall T
  [false, true].each do |verify|
    reader = CrystalClick::WidePart.open_primitive_numeric_columns(
      NUMERIC_RANGE_BULK_FIXTURE, [name], verify_data_checksums: verify).not_nil!.first
    full = reader.read_numeric_mark_range(name, 0, reader.mark_count, type)
    # Compare representations, including the sign of zero for floating types.
    full.to_unsafe.to_slice(full.size).to_unsafe_bytes.should eq(expected.to_unsafe.to_slice(expected.size).to_unsafe_bytes)

    buffer = Slice(T).new(expected.size + 2, expected.last)
    destination = buffer[1, expected.size]
    reader.read_numeric_mark_range_into(name, 0, reader.mark_count, destination)
    destination.to_unsafe_bytes.should eq(expected.to_unsafe.to_slice(expected.size).to_unsafe_bytes)
    buffer.first.should eq(expected.last)
    buffer.last.should eq(expected.last)

    first = reader.read_numeric_mark_range(name, 0, 1, type)
    last = reader.read_numeric_mark_range(name, 1, 1, type)
    first.concat(last).to_unsafe.to_slice(full.size).to_unsafe_bytes.should eq(full.to_unsafe.to_slice(full.size).to_unsafe_bytes)
    reader.read_numeric_mark_range(name, 0, reader.mark_count, type)
    full.to_unsafe.to_slice(full.size).to_unsafe_bytes.should eq(expected.to_unsafe.to_slice(expected.size).to_unsafe_bytes)
    expect_raises(CrystalClick::BoundsError) { reader.read_numeric_mark_range(name, -1, 1, type) }
    expect_raises(CrystalClick::BoundsError) { reader.read_numeric_mark_range(name, 0, 0, type) }
    expect_raises(CrystalClick::BoundsError) { reader.read_numeric_mark_range(name, reader.mark_count, 1, type) }
  end
end

describe "checked Wide primitive numeric ranges" do
  it "copies all supported primitive representations across mark boundaries" do
    check_numeric_range_bulk("u8", UInt8, [0_u8, 127_u8, 255_u8, 1_u8])
    check_numeric_range_bulk("u16", UInt16, [0_u16, 32767_u16, 65535_u16, 1_u16])
    check_numeric_range_bulk("u32", UInt32, [0_u32, 2_147_483_647_u32, UInt32::MAX, 1_u32])
    check_numeric_range_bulk("u64", UInt64, [0_u64, Int64::MAX.to_u64, UInt64::MAX, 1_u64])
    check_numeric_range_bulk("i8", Int8, [-128_i8, -1_i8, 0_i8, 127_i8])
    check_numeric_range_bulk("i16", Int16, [-32768_i16, -1_i16, 0_i16, 32767_i16])
    check_numeric_range_bulk("i32", Int32, [Int32::MIN, -1_i32, 0_i32, Int32::MAX])
    check_numeric_range_bulk("i64", Int64, [Int64::MIN, -1_i64, 0_i64, Int64::MAX])
    check_numeric_range_bulk("f32", Float32, [0_u32, 0x80000000_u32, 0x3fc00000_u32, 0xc0100000_u32].map(&.unsafe_as(Float32)))
    check_numeric_range_bulk("f64", Float64, [0_u64, 0x8000000000000000_u64, 0x3ff8000000000000_u64, 0xc002000000000000_u64].map(&.unsafe_as(Float64)))
  end

  it "keeps independent arrays alive across mapping close, sink reuse and later reads" do
    reader = CrystalClick::WidePart.open_primitive_numeric_columns(
      NUMERIC_RANGE_BULK_FIXTURE, ["u32"], verify_data_checksums: true).not_nil!.first
    expected = [0_u32, 2_147_483_647_u32, UInt32::MAX, 1_u32]
    image = CrystalClick::WideScanImage.open([reader.parallel_numeric_scan_data_path])
    retained = begin
      Array.new(4) { reader.read_numeric_mark_range("u32", 0, 2, UInt32, image) }
    ensure
      image.close
    end
    retained.map(&.to_unsafe.address).uniq.size.should eq(4)
    retained.first[0] = 99_u32
    sink = IO::Memory.new(expected.size * sizeof(UInt32))
    [2, 1, 2].each do |count|
      current = reader.read_numeric_mark_range("u32", 0, count, UInt32)
      sink.clear
      sink.write(current.to_unsafe.to_slice(current.size).to_unsafe_bytes)
      sink.to_slice.should eq(expected.to_unsafe.to_slice(count * 2).to_unsafe_bytes)
    end
    GC.collect
    retained.first.should eq([99_u32] + expected[1..])
    retained.skip(1).each { |array| array.should eq(expected) }
  end

  it "validates the destination before writing and does not retain mapped storage" do
    reader = CrystalClick::WidePart.open_primitive_numeric_columns(
      NUMERIC_RANGE_BULK_FIXTURE, ["u32"], verify_data_checksums: true).not_nil!.first
    storage = Slice(UInt32).new(5, 7_u32)
    null_slice = Slice.new(Pointer(UInt32).null, 4)
    [storage[0, 3], storage, null_slice, Slice.new(storage.to_unsafe, 4, read_only: true)].each do |bad|
      expect_raises(CrystalClick::BoundsError) { reader.read_numeric_mark_range_into("u32", 0, 2, bad) }
    end
    expect_raises(CrystalClick::UnsupportedFormatError) do
      reader.read_numeric_mark_range_into("u32", 0, 2, Slice(Int32).new(4))
    end
    storage.to_a.should eq([7_u32] * 5)
    path = reader.parallel_numeric_scan_data_path
    image = CrystalClick::WideScanImage.open([path])
    begin
      # Even a caller stripping the read-only flag must not overwrite the source.
      alias_slice = Slice.new(image.bytes_for(path).to_unsafe.as(UInt32*), 4)
      expect_raises(CrystalClick::BoundsError) { reader.read_numeric_mark_range_into("u32", 0, 2, alias_slice, image) }
      reader.read_numeric_mark_range_into("u32", 0, 2, storage[0, 4], image)
    ensure
      image.close
    end
    GC.collect
    storage.to_a.should eq([0_u32, 2_147_483_647_u32, UInt32::MAX, 1_u32, 7_u32])
    reader.read_numeric_mark_range_into("u32", 1, 1, storage[0, 2])
    storage.to_a.should eq([UInt32::MAX, 1_u32, UInt32::MAX, 1_u32, 7_u32])
  end

  it "rechecks a mutable data file on every checked range read" do
    root = File.tempname("crystal-click-numeric-range-bulk-")
    Dir.mkdir(root)
    begin
      part = File.join(root, "part")
      FileUtils.cp_r(NUMERIC_RANGE_BULK_FIXTURE, part)
      checked = CrystalClick::WidePart.open_primitive_numeric_columns(part, ["u32"], verify_data_checksums: true).not_nil!.first
      unchecked = CrystalClick::WidePart.open_primitive_numeric_columns(part, ["u32"]).not_nil!.first
      expected = checked.read_numeric_mark_range("u32", 0, checked.mark_count, UInt32)
      path = checked.parallel_numeric_scan_data_path
      checksum = File.open(path, "rb", &.read_byte).not_nil!
      begin
        File.open(path, "r+b") do |io|
          io.write_byte(checksum ^ 1_u8)
          io.flush
        end
        error = expect_raises(CrystalClick::CorruptPartError) do
          checked.read_numeric_mark_range("u32", 0, checked.mark_count, UInt32)
        end
        error.message.not_nil!.should contain("checksum mismatch")
        unchecked.read_numeric_mark_range("u32", 0, unchecked.mark_count, UInt32).should eq(expected)
        expect_raises(CrystalClick::UnsupportedFormatError) do
          checked.read_numeric_mark_range("u32", 0, 1, Int32)
        end
        expect_raises(CrystalClick::UnsupportedFormatError) do
          checked.read_numeric_mark_range("other", 0, 1, UInt32)
        end
      ensure
        File.open(path, "r+b") { |io| io.write_byte(checksum) }
      end
      checked.read_numeric_mark_range("u32", 0, checked.mark_count, UInt32).should eq(expected)
      CrystalClick::WidePart.open_primitive_numeric_columns(part, ["missing"]).should be_nil
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

{% if flag?(:nested_columnar_profile) %}
  describe "Wide numeric frame destinations" do
    it "only sends complete checked frames to the exact destination decoder" do
      reader = CrystalClick::WidePart.open_primitive_numeric_columns(
        NUMERIC_RANGE_BULK_FIXTURE, ["u64"], verify_data_checksums: true).not_nil!.first
      CrystalClick::NestedColumnarProfile.start
      begin
        profile = CrystalClick::NestedColumnarProfile.current?.not_nil!
        first = reader.read_numeric_mark_range("u64", 0, 1, UInt64)
        last = reader.read_numeric_mark_range("u64", 1, 1, UInt64)
        profile.direct_decode_calls.should eq(0)
        reader.read_numeric_mark_range("u64", 0, 2, UInt64).should eq(first + last)
        profile.direct_decode_calls.should eq(1)
        profile.direct_decode_bytes.should eq(32)
        reader.read_numeric_mark_range_into("u64", 0, 2, Slice(UInt64).new(4))
        profile.direct_decode_calls.should eq(2)
        unchecked = CrystalClick::WidePart.open_primitive_numeric_columns(NUMERIC_RANGE_BULK_FIXTURE, ["u64"]).not_nil!.first
        unchecked.read_numeric_mark_range_into("u64", 0, 2, Slice(UInt64).new(4))
        profile.direct_decode_calls.should eq(2)
      ensure
        CrystalClick::NestedColumnarProfile.finish
      end
    end
  end
{% end %}
