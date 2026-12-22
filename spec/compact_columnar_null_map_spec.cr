require "./spec_helper"

class CrystalClick::CompactColumnarMark
  def null_map_valid_for_spec?(lane : Bytes) : Bool
    valid_null_map?(lane)
  end
end

class CrystalClick::CompactColumnarPlan
  def null_map_decode_for_spec(streams : CrystalClick::BinaryBulkStreams, count : UInt64)
    decode_mark(streams, count, CrystalClick::BinaryCodecBudget.new(CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS))
  end
end

describe "Compact columnar nullable map validation" do
  it "checks every flag in detached lanes and unaligned slices" do
    number = CrystalClick::BinaryDataType.primitive("Int32")
    nullable = CrystalClick::BinaryDataType.nullable(number)
    value = CrystalClick::BinaryValue.nullable(nullable)
    rows = Array(CrystalClick::BinaryValue).new(129, value)
    streams = CrystalClick::BinaryBulkCodec.encode(nullable, [rows])
    limits = CrystalClick::BinaryBulkCodec::DEFAULT_LIMITS
    plan = CrystalClick::CompactColumnarPlan.new(nullable, CrystalClick::BinaryBulkProfile.single_stream, limits)
    mark = plan.null_map_decode_for_spec(streams, rows.size.to_u64)
    mark.null_map_valid_for_spec?(Bytes.empty).should be_true
    storage = Bytes.new(131, 0xff_u8)
    lane = storage[1, 129]
    lane.size.times { |i| lane[i] = (i & 1).to_u8 }
    mark.null_map_valid_for_spec?(lane).should be_true
    role = streams.roles.find { |name| name.ends_with?(".nulls") } || raise "NULL lane missing"
    [0, 7, 8, 15, 16, 31, 32, 63, 64, 127, 128].each do |position|
      [2_u8, 0x80_u8, 0xff_u8].each do |invalid|
        saved = lane[position]
        lane[position] = invalid
        mark.null_map_valid_for_spec?(lane).should be_false
        lanes = Hash(String, CrystalClick::BinaryBulkStream).new
        streams.roles.each do |name|
          original = streams.stream(name)
          lanes[name] = if name == role
                          CrystalClick::BinaryBulkStream.new(lane, original.offsets)
                        else
                          original
                        end
        end
        malformed = CrystalClick::BinaryBulkStreams.new(1, lanes)
        expect_raises(CrystalClick::CorruptPartError, /null-map flag/) do
          plan.null_map_decode_for_spec(malformed, rows.size.to_u64)
        end
        lane[position] = saved
      end
    end
    storage[0].should eq(0xff_u8)
    storage[130].should eq(0xff_u8)
  end
end
