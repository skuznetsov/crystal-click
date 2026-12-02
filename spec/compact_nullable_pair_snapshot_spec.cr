require "./spec_helper"
require "./support/compact_part_writer_w264_fixture"
require "./support/compact_part_writer_w265_fixture"

private COMPACT_SNAPSHOT_EXPECTED_ROWS = [
  {0_u64, [] of UInt64?},
  {1_u64, [nil] of UInt64?},
  {UInt64::MAX, [0_u64, nil, 5_u64] of UInt64?},
  {42_u64, [] of UInt64?},
  {9_007_199_254_740_993_u64, [50_u64] of UInt64?},
  {7_u64, [nil, 0_u64] of UInt64?},
  {123_456_789_u64, [42_u64, 42_u64, 42_u64] of UInt64?},
  {108_u64, [1_u64] of UInt64?},
]

private COMPACT_SNAPSHOT_WORKERS = {% if flag?(:without_mt) || (flag?(:preview_mt) && !flag?(:execution_context)) %}[1]{% else %}[1, 4]{% end %}

private def with_grouped_nullable_pair_snapshot_parts(&)
  root = File.tempname("crystal-click-grouped-nullable-pair-snapshot-")
  Dir.mkdir(root)
  begin
    first = CompactPartWriterW265Fixture.write(File.join(root, "part_1_1_0"))
    second = CompactPartWriterW265Fixture.write(File.join(root, "part_2_2_0"))
    yield first, second
  ensure
    FileUtils.rm_rf(root)
  end
end

describe "Compact nullable-pair snapshot session" do
  it "delivers ordered hard-limited batches across marks and reports source coordinates" do
    with_grouped_nullable_pair_snapshot_parts do |first, second|
      table = CrystalClick::TypedPartTable.open_selected_typed([first, second], ["u", "arr"])
      expected_rows = COMPACT_SNAPSHOT_EXPECTED_ROWS + COMPACT_SNAPSHOT_EXPECTED_ROWS
      expected_batches_w1 = [
        {0_i32, 0_u64, 0_u64, 3_i32},
        {0_i32, 3_u64, 3_u64, 3_i32},
        {0_i32, 6_u64, 6_u64, 2_i32},
        {1_i32, 0_u64, 8_u64, 3_i32},
        {1_i32, 3_u64, 11_u64, 3_i32},
        {1_i32, 6_u64, 14_u64, 2_i32},
      ]
      expected_batches_w4 = [
        {0_i32, 0_u64, 0_u64, 3_i32},
        {0_i32, 3_u64, 3_u64, 1_i32},
        {0_i32, 4_u64, 4_u64, 3_i32},
        {0_i32, 7_u64, 7_u64, 1_i32},
        {1_i32, 0_u64, 8_u64, 3_i32},
        {1_i32, 3_u64, 11_u64, 1_i32},
        {1_i32, 4_u64, 12_u64, 3_i32},
        {1_i32, 7_u64, 15_u64, 1_i32},
      ]

      COMPACT_SNAPSHOT_WORKERS.each do |workers|
        rows = [] of {UInt64, Array(UInt64?)}
        batches = [] of {Int32, UInt64, UInt64, Int32}
        retained_row = nil.as(CrystalClick::CompactArrayNullableUInt64View::Row?)

        table.with_compact_nullable_pair_snapshot do |session|
          session.scan(workers, batch_rows: 3) do |batch|
            batch.row_count.should be <= 3
            batch.keys.size.should eq(batch.row_count)
            batches << {batch.part_index, batch.part_row_offset, batch.source_row_offset, batch.row_count}

            batch_rows = [] of {UInt64, Array(UInt64?)}
            batch.each do |key, payload_row|
              batch_rows << {key, payload_row.to_a}
              retained_row ||= payload_row if payload_row.size > 1
            end
            batch.payload_at(0).to_a.should eq(batch_rows.first[1])
            rows.concat(batch_rows)
          end
        end

        rows.should eq(expected_rows)
        batches.should eq(workers == 1 ? expected_batches_w1 : expected_batches_w4)
        # A Row copied from a callback keeps its detached owner after the
        # session releases its captured image references.
        retained_row.not_nil!.to_a.should eq(COMPACT_SNAPSHOT_EXPECTED_ROWS[2][1])
      end
    end
  end

  it "recovers after a rejected reentrant scan and closes the owner-fiber scope" do
    with_grouped_nullable_pair_snapshot_parts do |first, _second|
      table = CrystalClick::TypedPartTable.open_selected_typed([first], ["u", "arr"])
      retained_session = nil.as(CrystalClick::CompactNullablePairSnapshotSession?)
      abort = ArgumentError.new("callback abort")

      COMPACT_SNAPSHOT_WORKERS.each do |workers|
        table.with_compact_nullable_pair_snapshot do |session|
          retained_session = session
          expect_raises(ArgumentError, /owner fiber/) do
            errors = Channel(Exception?).new(1)
            spawn do
              error = nil.as(Exception?)
              begin
                session.scan(1) { |_batch| }
              rescue ex : Exception
                error = ex
              ensure
                errors.send(error)
              end
            end
            if error = errors.receive
              raise error
            end
          end

          observed = expect_raises(ArgumentError) do
            session.scan(workers) do |_batch|
              expect_raises(ArgumentError, /already scanning/) do
                session.scan(1) { |_nested_batch| }
              end
              raise abort
            end
          end
          observed.should be(abort)

          recovered_rows = 0
          session.scan(workers) do |batch|
            batch.each { |_key, _row| recovered_rows += 1 }
          end
          recovered_rows.should eq(CompactPartWriterW264Fixture::ROW_COUNT)
        end
      end

      expect_raises(ArgumentError, /closed/) do
        retained_session.not_nil!.scan(1) { |_batch| }
      end
    end
  end
end
