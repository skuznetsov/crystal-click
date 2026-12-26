require "spec"
require "file_utils"
require "../../src/crystal-click/storage"

private def storage_fixture(name : String) : String
  File.expand_path("../../test/fixtures/public/#{name}/part", __DIR__)
end

private def with_storage_fixture(name : String, & : String ->) : Nil
  root = File.tempname("part-source-fixture")
  Dir.mkdir(root)
  begin
    path = File.join(root, "all_1_1_0")
    FileUtils.cp_r(storage_fixture(name), path)
    yield path
  ensure
    FileUtils.rm_rf(root)
  end
end

private def storage_compact_part(path : String, keys : Array(UInt64)) : String
  type = CrystalClick::BinaryRecursiveDataTypeNameReader.parse_canonical("UInt64").not_nil!
  values = keys.map { |key| CrystalClick::BinaryValue.uint64(key * 3_u64) }
  granules = [] of Array(CrystalClick::BinaryValue)
  values.each_slice(2) { |slice| granules << slice.to_a }
  CrystalClick::CompactPartWriter.write_uint64_columns(
    path, "pk", keys.to_unsafe.to_slice(keys.size),
    [CrystalClick::CompactPartColumn.binary_bulk("value", type, granules)],
    rows_per_mark: 2, frame_bytes: 32, mark_format: CrystalClick::CompactMarkFormat::Mrk3,
  )
end

private def storage_offline_table(path : String, columns : Array(CrystalClick::OfflineColumn)) : CrystalClick::OfflineTable
  name = File.basename(path)
  info = CrystalClick::MergeTreePartInfo.parse(name).not_nil!
  candidate = CrystalClick::OfflinePartCandidate.new(name, path, info, File.read(File.join(path, "count.txt")).to_u64)
  CrystalClick::OfflineTable.new("example", nil, "MergeTree", columns, [candidate])
end

describe CrystalClick::PartSource do
  it "copies borrowed Wide buffers and retains byte strings and nullable values" do
    keys = [5_u64, 7_u64]
    text = String.new(Bytes[0x61, 0x00, 0xff])
    arrays = [[2_u64, 3_u64], [] of UInt64]
    nums = Hash(String, CrystalClick::WidePartNumericSlice).new
    nums["pk"] = keys.to_unsafe.to_slice(keys.size).as(CrystalClick::WidePartNumericSlice)
    strings = {"text" => [text, ""].to_unsafe.to_slice(2)}
    # Keep the slice owners live throughout conversion.
    text_values = [text, ""]
    strings["text"] = text_values.to_unsafe.to_slice(text_values.size)
    nullable = Hash(String, CrystalClick::WidePartNullableSlice).new
    maybe = [nil, 9_u64] of UInt64?
    nullable["maybe"] = maybe.to_unsafe.to_slice(maybe.size).as(CrystalClick::WidePartNullableSlice)
    nullable_text = [nil, text] of String?
    string_arrays = [[text], [] of String]
    view = CrystalClick::WidePartTableBatch.new(
      0, "all_1_1_0", "/part", 1, 0_u64, 2_u64, 2_u64,
      ["pk", "text", "maybe", "arr", "maybe_text", "texts"],
      ["UInt64", "String", "Nullable(UInt64)", "Array(UInt64)", "Nullable(String)", "Array(String)"],
      nums, strings, nullable,
      nullable_string_values: {"maybe_text" => nullable_text.to_unsafe.to_slice(nullable_text.size)},
      array_uint64_values: {"arr" => arrays.to_unsafe.to_slice(arrays.size)},
      array_string_values: {"texts" => string_arrays.to_unsafe.to_slice(string_arrays.size)}, row_count: 2_u64,
    )
    batch = CrystalClick::PartSource.convert(view)
    position = CrystalClick::PartSource.position(view)
    keys[0] = 99_u64
    text.to_unsafe[0] = 0x78_u8
    arrays[0][0] = 88_u64
    maybe[1] = nil
    batch["pk"][0].should eq(5_u64)
    batch["text"][0].as(String).to_slice.should eq(Bytes[0x61, 0x00, 0xff])
    batch["maybe"][0].should be_nil
    batch["maybe"][1].should eq(9_u64)
    batch["arr"].offsets.should eq([2_u64, 2_u64])
    batch["arr"][0].should eq([2_u64, 3_u64])
    batch["maybe_text"][0].should be_nil
    batch["maybe_text"][1].as(String).to_slice.should eq(Bytes[0x61, 0x00, 0xff])
    batch["texts"][0].as(Array(String))[0].to_slice.should eq(Bytes[0x61, 0x00, 0xff])
    position.should eq(CrystalClick::BatchPosition.new(2_u64, 0, "all_1_1_0", "/part", 1, 0_u64, 2_u64))
  end

  it "preserves caller part order, mark boundaries and row offsets across Wide and Compact" do
    root = File.tempname("part-source")
    Dir.mkdir(root)
    begin
      wide = File.join(root, "all_1_1_0")
      compact = File.join(root, "all_2_2_0")
      FileUtils.cp_r(storage_fixture("wide_u64_pk_cidx"), wide)
      storage_compact_part(compact, [21_u64, 22_u64, 23_u64, 24_u64, 25_u64])
      table = CrystalClick::TypedPartTable.open_selected_typed([wide, compact], ["pk", "value"])
      source = CrystalClick::PartSource.new(table, batch_rows: 1)
      batches = [] of CrystalClick::Batch
      positions = [] of CrystalClick::BatchPosition
      source.each { |batch, position| batches << batch; positions << position }
      keys = batches.map { |batch| batch["pk"][0].as(UInt64) }
      keys.last(5).should eq([21_u64, 22_u64, 23_u64, 24_u64, 25_u64])
      batches.last(5).map { |batch| batch["value"][0].as(UInt64) }.should eq([63_u64, 66_u64, 69_u64, 72_u64, 75_u64])
      positions.map(&.source_row_offset).should eq((0_u64...keys.size.to_u64).to_a)
      positions.last(5).map(&.part_index).should eq([1, 1, 1, 1, 1])
      positions.last(5).map(&.part_row_offset).should eq([0_u64, 1_u64, 2_u64, 3_u64, 4_u64])
      positions.last(5).map(&.mark_index).should eq([0, 0, 1, 1, 2])
      positions.last(5).map(&.mark_row_offset).should eq([0_u64, 1_u64, 0_u64, 1_u64, 0_u64])
      expect_raises(CrystalClick::TransferError) { source.each { |_batch, _position| } }
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "reads exact nullable strings and arrays with physical offsets" do
    with_storage_fixture("wide_nullable_string") do |path|
      nullable = CrystalClick::TypedPartTable.open_selected_typed([path], ["seq", "payload"])
      strings = [] of String?
      source = CrystalClick::PartSource.new(nullable, 3)
      source.checksum_verification.should eq(CrystalClick::ChecksumVerification::SizeChecked)
      source.checksum_verification.should eq(nullable.checksum_verification)
      source.each do |batch, _position|
        batch.row_count.times { |i| strings << batch["payload"][i].as(String?) }
      end
      strings.should eq(["P", nil, "Q", "", "a\0b", "z", nil, "Q\0R"])
    end

    with_storage_fixture("wide_array_numeric") do |path|
      array = CrystalClick::TypedPartTable.open_selected_typed([path], ["pk", "arr_u64"])
      ends = [] of UInt64
      rows = [] of Array(UInt64)
      CrystalClick::PartSource.new(array, 1).each do |batch, _position|
        ends.concat(batch["arr_u64"].offsets.not_nil!)
        rows << batch["arr_u64"][0].as(Array(UInt64))
      end
      rows.should eq([[] of UInt64, [0_u64, UInt64::MAX], [] of UInt64, [1_u64, 1_u64 << 63], [0_u64, 1_u64], [UInt64::MAX], [] of UInt64])
      ends.should eq([0_u64, 2_u64, 0_u64, 2_u64, 2_u64, 1_u64, 0_u64])
    end
  end

  it "rejects unsupported types and invalid batch bounds before scanning" do
    with_storage_fixture("wide_array_numeric") do |path|
      table = CrystalClick::TypedPartTable.open_selected_typed([path], ["arr_i16"])
      expect_raises(CrystalClick::UnsupportedFormatError, /unsupported storage batch type/) do
        CrystalClick::PartSource.new(table)
      end
    end
    with_storage_fixture("wide_u64_pk_cidx") do |path|
      good = CrystalClick::TypedPartTable.open_selected_typed([path], ["pk"])
      expect_raises(CrystalClick::BoundsError) { CrystalClick::PartSource.new(good, 0) }
    end
  end

  it "propagates consumer errors and consumes the source on failure" do
    with_storage_fixture("wide_u64_pk_cidx") do |path|
      table = CrystalClick::TypedPartTable.open_selected_typed([path], ["pk"])
      source = CrystalClick::PartSource.new(table, 1)
      expect_raises(ArgumentError, "consumer") do
        source.each { |_batch, _position| raise ArgumentError.new("consumer") }
      end
      expect_raises(CrystalClick::TransferError) { source.each { |_batch, _position| } }
    end
  end

  it "preserves earlier owned batches when a later part is corrupt" do
    root = File.tempname("part-source-corrupt")
    Dir.mkdir(root)
    begin
      first = File.join(root, "all_1_1_0")
      second = File.join(root, "all_2_2_0")
      FileUtils.cp_r(storage_fixture("wide_u64_pk_cidx"), first)
      FileUtils.cp_r(storage_fixture("wide_u64_pk_cidx"), second)
      table = CrystalClick::TypedPartTable.open_selected_typed([first, second], ["pk"])
      data_path = CrystalClick::WidePart.open_typed(second, "pk").data_path
      source = CrystalClick::PartSource.new(table, 2)
      retained = [] of CrystalClick::Batch
      damaged = false
      expect_raises(CrystalClick::Error) do
        source.each do |batch, position|
          retained << batch
          # Simulate a late storage fault after the first part was delivered.
          if !damaged && position.part_index == 0
            bytes = File.read(data_path).to_slice.dup
            bytes[16] = 0_u8
            File.write(data_path, bytes)
            damaged = true
          end
        end
      end
      damaged.should be_true
      retained.should_not be_empty
      retained.first["pk"][0].as(UInt64).should eq(0_u64)
      expect_raises(CrystalClick::TransferError) { source.each { |_batch, _position| } }
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

describe CrystalClick::OfflineSource do
  it "requires quiescence and validates selected DDL against the part" do
    root = File.tempname("offline-source")
    Dir.mkdir(root)
    begin
      path = File.join(root, "all_1_1_0")
      FileUtils.cp_r(storage_fixture("wide_nullable_string"), path)
      columns = [CrystalClick::OfflineColumn.new("seq", "UInt64"), CrystalClick::OfflineColumn.new("payload", "Nullable(String)")]
      table = storage_offline_table(path, columns)
      expect_raises(CrystalClick::UnsupportedFormatError, /quiescent/) do
        CrystalClick::OfflineSource.new(table, ["seq"], quiescent: false)
      end
      source = CrystalClick::OfflineSource.new(table, ["payload", "seq"], 2, quiescent: true)
      observed = [] of UInt64
      positions = [] of CrystalClick::BatchPosition
      source.each do |batch, position|
        batch.row_count.times { |i| observed << batch["seq"][i].as(UInt64) }
        positions << position
      end
      observed.should eq((1_u64..8_u64).to_a)
      positions.first.part_name.should eq("all_1_1_0")
      positions.map(&.source_row_offset).should eq([0_u64, 2_u64, 4_u64, 6_u64])

      partial = CrystalClick::OfflineSource.new(table, ["seq"], 1, quiescent: true)
      calls = 0
      partial.each do |_batch, _position|
        calls += 1
        break
      end
      calls.should eq(1)
      expect_raises(CrystalClick::TransferError) { partial.each { |_batch, _position| } }

      wrong = storage_offline_table(path, [CrystalClick::OfflineColumn.new("seq", "String")])
      drift = CrystalClick::OfflineSource.new(wrong, ["seq"], quiescent: true)
      expect_raises(CrystalClick::Error) { drift.each { |_batch, _position| fail "unexpected batch" } }
      expect_raises(CrystalClick::UnsupportedFormatError, /exact declared/) do
        CrystalClick::OfflineSource.new(table, ["missing"], quiescent: true)
      end
      aliased = storage_offline_table(path, [CrystalClick::OfflineColumn.new("seq", "UInt64", alias_column: true)])
      expect_raises(CrystalClick::UnsupportedFormatError, /ALIAS/) do
        CrystalClick::OfflineSource.new(aliased, ["seq"], quiescent: true)
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
