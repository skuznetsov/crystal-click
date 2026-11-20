require "./spec_helper"

private def cjds_value_equal?(left : CrystalClick::BinaryValue, right : CrystalClick::BinaryValue) : Bool
  return false unless left.type == right.type && left.is_null? == right.is_null?
  return true if left.is_null?

  case left.type.tag
  when CrystalClick::BinaryDataType::TAG_STRING
    left.as_string == right.as_string
  when CrystalClick::BinaryDataType::TAG_INT64
    left.as_int64 == right.as_int64
  when CrystalClick::BinaryDataType::TAG_UINT64
    left.as_uint64 == right.as_uint64
  else
    false
  end
end

private def cjds_batch(rows : Int) : CrystalClick::CompactJsonColumnarBatch
  batch = CrystalClick::CompactJsonColumnarBatch.from_layout(
    ["payload"],
    [] of String,
    {} of String => CrystalClick::BinaryDataType,
    rows,
    rows.to_u64,
  )
  batch.begin_mark!(0, "test", "/test", 0, 0_u64, 0_u64, 0_u64, rows.to_u64)
  batch
end

private def cjds_masked_batch(
  rows : Int,
  selected_rows : Slice(Int32),
  workspace_limit : UInt64 = UInt64::MAX,
) : CrystalClick::CompactJsonColumnarBatch
  batch = CrystalClick::CompactJsonColumnarBatch.from_layout(
    ["payload"],
    [] of String,
    {} of String => CrystalClick::BinaryDataType,
    rows,
    selected_rows.size.to_u64,
    workspace_limit: workspace_limit,
  )
  batch.begin_selected_mark!(
    0,
    "test",
    "/test",
    0,
    0_u64,
    0_u64,
    0_u64,
    rows.to_u64,
    selected_rows,
  )
  batch
end

private def cjds_target(
  batch : CrystalClick::CompactJsonColumnarBatch,
) : CrystalClick::DynamicColumnarStringTarget
  CrystalClick::DynamicColumnarStringTarget.new(
    batch,
    batch.column_for("payload").not_nil!,
    0_u64,
  )
end

private def cjds_borrowed_rows(batch : CrystalClick::CompactJsonColumnarBatch) : Array(Tuple(Int32, String))
  column = batch.column_for("payload").not_nil!
  rows = [] of Tuple(Int32, String)
  batch.row_count.times do |row|
    column.with_cell_at(row) do |cell|
      bytes = cell.borrowed_string_bytes? || raise("expected a borrowed ordinary String cell")
      bytes.read_only?.should be_true
      rows << {row, String.new(bytes)}
    end
  end
  rows
end

private def cjds_grid(rows : Int, budget : CrystalClick::BinaryCodecBudget) : CrystalClick::StorageOccurrenceGrid
  counts = [rows.to_u64] of UInt64
  CrystalClick::StorageOccurrenceGrid.new(counts, counts, budget)
end

private def cjds_corrupt_trailing_string_byte(
  streams : CrystalClick::DynamicValueStreams,
  arm_name : String,
) : CrystalClick::DynamicValueStreams
  original = streams.arm(arm_name)
  changed = Hash(String, CrystalClick::BinaryBulkStream).new
  original.roles.each do |role|
    lane = original.stream(role)
    if role.ends_with?(".data")
      bytes = lane.bytes
      extended = Slice(UInt8).new(bytes.size + 1)
      bytes.copy_to(extended)
      extended[bytes.size] = 0_u8
      offsets = lane.offsets
      offsets[-1] = extended.size.to_u64
      changed[role] = CrystalClick::BinaryBulkStream.new(extended, offsets)
    else
      changed[role] = lane
    end
  end
  arms = Hash(String, CrystalClick::BinaryBulkStreams).new
  streams.arm_names.each do |name|
    arms[name] = name == arm_name ? CrystalClick::BinaryBulkStreams.new(original.mark_count, changed) : streams.arm(name)
  end
  CrystalClick::DynamicValueStreams.new(streams.discriminators, arms)
end

describe "Compact JSON columnar Dynamic String borrowing" do
  it "borrows exact ordinary String rows and preserves NULL ranks under both String profiles" do
    string_type = CrystalClick::BinaryDataType.primitive("String")
    structure = CrystalClick::DynamicStructure.new([string_type] of CrystalClick::BinaryDataType)
    values = [
      CrystalClick::BinaryValue.string("z-first"),
      CrystalClick::BinaryValue.null,
      CrystalClick::BinaryValue.string(""),
      CrystalClick::BinaryValue.string("a-last"),
    ] of CrystalClick::BinaryValue

    [CrystalClick::BinaryBulkProfile.single_stream, CrystalClick::BinaryBulkProfile.with_size_stream].each do |profile|
      streams = CrystalClick::DynamicValueCodec.encode(structure, [values] of Array(CrystalClick::BinaryValue), profile: profile)
      generic_budget = CrystalClick::BinaryCodecBudget.new(CrystalClick::DynamicValueCodec::DEFAULT_LIMITS)
      generic = CrystalClick::DynamicValueCodec.decode_child_site_with_budget(
        structure, streams, cjds_grid(values.size, generic_budget), generic_budget, profile: profile)

      columnar_budget = CrystalClick::BinaryCodecBudget.new(CrystalClick::DynamicValueCodec::DEFAULT_LIMITS)
      batch = cjds_batch(values.size)
      target = cjds_target(batch)
      columnar, borrowed_count = CrystalClick::DynamicValueCodec.decode_columnar_child_site_with_budget(
        structure, streams, cjds_grid(values.size, columnar_budget), columnar_budget,
        target, profile: profile)

      borrowed_count.should eq(3_u64)
      columnar.should be_empty
      batch.column_for("payload").not_nil!.row_count.should eq(values.size)
      borrowed_rows = cjds_borrowed_rows(batch)
      borrowed_rows.should eq([{0, "z-first"}, {2, ""}, {3, "a-last"}] of Tuple(Int32, String))
      generic[0].size.should eq(values.size)
      generic[0].each_with_index do |value, row|
        expected = values[row]
        value.type.should eq(expected.type)
        value.is_null?.should eq(expected.is_null?)
        value.as_string.should eq(expected.as_string) unless expected.is_null?
      end
      columnar_budget.node_count.should eq(generic_budget.node_count)
      columnar_budget.element_count.should eq(generic_budget.element_count)
      columnar_budget.wire_byte_count.should eq(generic_budget.wire_byte_count)
    end
  end

  it "falls back for mixed ordinary arms and nonempty SharedVariant while preserving exact values" do
    string_type = CrystalClick::BinaryDataType.primitive("String")
    int64_type = CrystalClick::BinaryDataType.primitive("Int64")
    candidates = [
      {
        CrystalClick::DynamicStructure.new([string_type, int64_type] of CrystalClick::BinaryDataType),
        [
          CrystalClick::BinaryValue.string("first"),
          CrystalClick::BinaryValue.int64(37_i64),
          CrystalClick::BinaryValue.null,
          CrystalClick::BinaryValue.string("last"),
        ] of CrystalClick::BinaryValue,
      },
      {
        CrystalClick::DynamicStructure.new([string_type] of CrystalClick::BinaryDataType),
        [
          CrystalClick::BinaryValue.string("ordinary"),
          CrystalClick::BinaryValue.uint64(99_u64),
          CrystalClick::BinaryValue.null,
          CrystalClick::BinaryValue.string("tail"),
        ] of CrystalClick::BinaryValue,
      },
    ]

    candidates.each do |structure, values|
      streams = CrystalClick::DynamicValueCodec.encode(structure, [values] of Array(CrystalClick::BinaryValue))
      generic_budget = CrystalClick::BinaryCodecBudget.new(CrystalClick::DynamicValueCodec::DEFAULT_LIMITS)
      generic = CrystalClick::DynamicValueCodec.decode_child_site_with_budget(
        structure, streams, cjds_grid(values.size, generic_budget), generic_budget,
      )
      columnar_budget = CrystalClick::BinaryCodecBudget.new(CrystalClick::DynamicValueCodec::DEFAULT_LIMITS)
      batch = cjds_batch(values.size)
      target = cjds_target(batch)
      decoded, borrowed_count = CrystalClick::DynamicValueCodec.decode_columnar_child_site_with_budget(
        structure, streams, cjds_grid(values.size, columnar_budget), columnar_budget, target,
      )

      borrowed_count.should be_nil
      batch.column_for("payload").not_nil!.present_at?(0).should be_false
      decoded.size.should eq(generic.size)
      decoded[0].size.should eq(generic[0].size)
      decoded[0].each_with_index do |value, row|
        cjds_value_equal?(value, generic[0][row]).should be_true
      end
      columnar_budget.node_count.should eq(generic_budget.node_count)
      columnar_budget.element_count.should eq(generic_budget.element_count)
      columnar_budget.wire_byte_count.should eq(generic_budget.wire_byte_count)
    end
  end

  it "accounts for the full String lane before emitting selected rows" do
    string_type = CrystalClick::BinaryDataType.primitive("String")
    structure = CrystalClick::DynamicStructure.new([string_type] of CrystalClick::BinaryDataType)
    values = [
      CrystalClick::BinaryValue.string("rejected"),
      CrystalClick::BinaryValue.null,
      CrystalClick::BinaryValue.string("selected"),
    ] of CrystalClick::BinaryValue
    streams = CrystalClick::DynamicValueCodec.encode(structure, [values] of Array(CrystalClick::BinaryValue))
    selected_rows = Slice[2_i32]
    batch = cjds_masked_batch(values.size, selected_rows)
    lane_bytes = 2_u64 * (sizeof(Bytes) + sizeof(Int32)).to_u64
    limited_batch = cjds_masked_batch(values.size, selected_rows, batch.retained_workspace_bytes + lane_bytes - 1_u64)
    limited_budget = CrystalClick::BinaryCodecBudget.new(CrystalClick::DynamicValueCodec::DEFAULT_LIMITS)
    expect_raises(CrystalClick::CorruptPartError, /aggregate materialization limit/) do
      CrystalClick::DynamicValueCodec.decode_columnar_child_site_with_budget(
        structure, streams, cjds_grid(values.size, limited_budget), limited_budget, cjds_target(limited_batch),
      )
    end
    limited_batch.column_for("payload").not_nil!.present_at?(0).should be_false

    budget = CrystalClick::BinaryCodecBudget.new(CrystalClick::DynamicValueCodec::DEFAULT_LIMITS)
    rows, borrowed = CrystalClick::DynamicValueCodec.decode_columnar_child_site_with_budget(
      structure, streams, cjds_grid(values.size, budget), budget, cjds_target(batch),
    )
    rows.should be_empty
    borrowed.should eq(2_u64)
    cjds_borrowed_rows(batch).should eq([{0, "selected"}] of Tuple(Int32, String))
  end

  it "rejects trailing String bytes before a target emits a masked mark" do
    string_type = CrystalClick::BinaryDataType.primitive("String")
    structure = CrystalClick::DynamicStructure.new([string_type] of CrystalClick::BinaryDataType)
    values = [
      CrystalClick::BinaryValue.string("selected"),
      CrystalClick::BinaryValue.string("rejected"),
    ] of CrystalClick::BinaryValue
    streams = CrystalClick::DynamicValueCodec.encode(structure, [values] of Array(CrystalClick::BinaryValue))
    string_arm = structure.canonical_variant_names[structure.canonical_index_for(string_type)]
    malformed = cjds_corrupt_trailing_string_byte(streams, string_arm)
    budget = CrystalClick::BinaryCodecBudget.new(CrystalClick::DynamicValueCodec::DEFAULT_LIMITS)
    batch = cjds_masked_batch(values.size, Slice[0_i32])
    target = cjds_target(batch)
    grid = cjds_grid(values.size, budget)

    expect_raises(CrystalClick::CorruptPartError) do
      CrystalClick::DynamicValueCodec.decode_columnar_child_site_with_budget(
        structure, malformed, grid, budget, target,
      )
    end
    batch.row_count.should eq(1)
    batch.column_for("payload").not_nil!.present_at?(0).should be_false
  end

  it "validates malformed bytes in the empty SharedVariant lane before borrowing ordinary Strings" do
    string_type = CrystalClick::BinaryDataType.primitive("String")
    structure = CrystalClick::DynamicStructure.new([string_type] of CrystalClick::BinaryDataType)
    values = [CrystalClick::BinaryValue.string("ordinary")] of CrystalClick::BinaryValue
    streams = CrystalClick::DynamicValueCodec.encode(structure, [values] of Array(CrystalClick::BinaryValue))
    shared_arm = structure.canonical_variant_names[structure.shared_index]
    malformed = cjds_corrupt_trailing_string_byte(streams, shared_arm)
    budget = CrystalClick::BinaryCodecBudget.new(CrystalClick::DynamicValueCodec::DEFAULT_LIMITS)
    batch = cjds_batch(values.size)
    target = cjds_target(batch)
    grid = cjds_grid(values.size, budget)

    expect_raises(CrystalClick::CorruptPartError) do
      CrystalClick::DynamicValueCodec.decode_columnar_child_site_with_budget(
        structure, malformed, grid, budget, target,
      )
    end
    batch.column_for("payload").not_nil!.present_at?(0).should be_false
  end
end
