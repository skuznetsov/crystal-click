require "./spec_helper"
require "file_utils"
require "../scripts/support/compact_columnar_mark_fixture"

# Test-only accessors keep the production API opaque.
class CrystalClick::CompactColumnarMark
  def descriptor_test_cleared?
    @node_counts.size == 0 && @array_offset_starts.size == 0 &&
      @array_offsets.size == 0 && @string_offset_starts.size == 0 &&
      @string_offsets.size == 0
  end
end

class CrystalClick::CompactColumnarScanWorkspace
  def descriptor_test_state
    (@lane_rosters || [] of CrystalClick::CompactColumnarLaneRoster).map do |roster|
      mark = roster.@mark
      {roster.object_id, mark.try(&.object_id), roster.payload.nil? &&
        roster.lanes.all?(&.empty?) && (mark.try(&.descriptor_test_cleared?) != false)}
    end
  end
end

class CrystalClick::CompactColumnarMMapSession
  def descriptor_test_state
    @state.reusable_workspace.not_nil!.descriptor_test_state
  end
end

private class DescriptorTestWorkspace < CrystalClick::CompactColumnarScanWorkspace
  def initialize
    super(reusable: true)
  end

  def roster(size : Int32)
    reserve_lanes(size)
  end

  def release
    release_lanes!
  end
end

describe "Scoped Compact descriptor reuse" do
  it "reuses lane rosters and releases their payloads" do
    workspace = DescriptorTestWorkspace.new
    first = workspace.roster(3)
    first.lanes[0] = Bytes.new(1024)
    first.payload = first.lanes[0]
    workspace.release
    second = workspace.roster(3)
    second.same?(first).should be_true
    second.lanes[0].empty?.should be_true
    second.payload.should be_nil
    workspace.release
  end

  it "bounds retained descriptors and lane slots independently" do
    [{CrystalClick::CompactColumnarScanWorkspace::MAX_RETAINED_MARKS, 1}, {2, CrystalClick::CompactColumnarScanWorkspace::MAX_RETAINED_LANES // 2}].each do |count, width|
      workspace = DescriptorTestWorkspace.new
      first = Array.new(count + 1) { workspace.roster(width) }
      workspace.release
      count.times { |i| workspace.roster(width).same?(first[i]).should be_true }
      workspace.roster(width).same?(first.last).should be_false
      workspace.release
    end
  end

  it "clears a cached mark when a later decode fails before delivery" do
    root = File.tempname("compact-descriptor-failure-")
    begin
      Dir.mkdir(root)
      part = File.join(root, "all_1_1_0")
      t = CrystalClick::BinaryDataType
      type = t.array(t.nullable(t.primitive("UInt64")))
      profile = CrystalClick::BinaryBulkProfile.single_stream
      callback = CrystalClick::BinaryBulkPhysicalPlan.new(type, "items", profile).stream_name_for("root.elements.nulls")
      row = CrystalClick::BinaryValue.array(type, [CrystalClick::BinaryValue.nullable(type.child_at(0))])
      CompactColumnarMarkFixture.ccm_write_part(part, "items", type, [row, row, row], profile,
        corrupt_callback_byte: {callback, 0, 2_u8})
      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part, "items", type, columnar: true)
      reader.with_reused_columnar_mmap do |session|
        session.with_reusable_columnar_scan(1, 1) { |scan| scan.row_count.should eq(1) }
        state = session.descriptor_test_state
        state.first[2].should be_true
        expect_raises(CrystalClick::CorruptPartError, /null-map/) do
          session.with_reusable_columnar_scan(0, 1) { |_| raise "invalid null flag escaped" }
        end
        session.descriptor_test_state.should eq(state)
        session.with_reusable_columnar_scan(1, 1) do |scan|
          output = IO::Memory.new
          scan.write_row_binary(output)
          output.to_slice.should eq(CrystalClick::BinaryValueCodec.encode_value(row))
        end
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "preserves absolute marks across repeated overlapping selections" do
    root = File.tempname("compact-descriptor-reuse-")
    begin
      Dir.mkdir(root)
      part = File.join(root, "all_1_1_0")
      scalar = CrystalClick::BinaryDataType.primitive("UInt64")
      type = CrystalClick::BinaryDataType.array(CrystalClick::BinaryDataType.array(scalar))
      rows = (0...11).map do |i|
        inner = type.child_at(0)
        CrystalClick::BinaryValue.array(type, [
          CrystalClick::BinaryValue.array(inner, Array.new(i % 4) { |j| CrystalClick::BinaryValue.uint64((i * 4 + j).to_u64) }),
        ])
      end
      CompactColumnarMarkFixture.ccm_write_part(part, "items", type, rows)
      codec = CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS)
      reference_codec = CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS)
      transport = CrystalClick::CompressedStreamBudget.new
      reference_transport = CrystalClick::CompressedStreamBudget.new
      reader = CrystalClick::CompactBinaryBulkColumnReader.open(part, "items", type, codec_budget: codec, transport_budget: transport, columnar: true)
      reference = CrystalClick::CompactBinaryBulkColumnReader.open(part, "items", type, codec_budget: reference_codec, transport_budget: reference_transport, columnar: true)
      reference.with_reused_columnar_mmap do |owned|
        reader.with_reused_columnar_mmap do |session|
          [{1, 2}, {0, reader.mark_count}, {reader.mark_count - 1, 1}, {1, 1}, {0, 0}, {1, 2}].each do |first, count|
            expected = IO::Memory.new
            owned.each_columnar_mark(first, count) { |mark| mark.write_row_binary(expected) }
            session.with_reusable_columnar_scan(first, count) do |scan|
              scan.mark_count.should eq(count)
              actual = IO::Memory.new
              scan.write_row_binary(actual)
              actual.to_slice.should eq(expected.to_slice)
            end
            {codec.node_count, codec.element_count, codec.wire_byte_count}.should eq(
              {reference_codec.node_count, reference_codec.element_count, reference_codec.wire_byte_count})
            transport.charge_snapshot.should eq(reference_transport.charge_snapshot)
            state = session.descriptor_test_state
            state.all? { |_, _, cleared| cleared }.should be_true
            if count == reader.mark_count
              state.size.should eq(count)
              state.all? { |_, mark_id, _| !mark_id.nil? }.should be_true
              expect_raises(Exception, "consumer failed") do
                session.with_reusable_columnar_scan(first, count) { raise "consumer failed" }
              end
              session.descriptor_test_state.should eq(state)
              session.with_reusable_columnar_scan(first, count) { |scan| scan.row_count }
              session.descriptor_test_state.should eq(state)
              # The extra scans must also be charged on the owned path.
              2.times { owned.each_columnar_mark(first, count) { |_| } }
              {codec.node_count, codec.element_count, codec.wire_byte_count}.should eq(
                {reference_codec.node_count, reference_codec.element_count, reference_codec.wire_byte_count})
              transport.charge_snapshot.should eq(reference_transport.charge_snapshot)
            end
          end
        end
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
