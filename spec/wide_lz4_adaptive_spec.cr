require "./spec_helper"

describe "Adaptive String LZ4 probing" do
  it "alternates dense and sparse spans after a match and restarts with a fresh frame" do
    encoding = CrystalClick::PartWriterInfrastructure::StreamEncoding
    workspace = CrystalClick::PartWriterInfrastructure::StreamEncoding::LZ4Workspace.new
    table = workspace.reset_positions
    # The first match ends exactly at the history boundary. A 64-byte
    # alphabet then repeats through the final literals without collisions
    # at the probe positions checked below.
    history = 1 << 16
    raw = Bytes.new(2 * history, 0_u8)
    history.times { |i| raw[history + i] = (1 + i % 64).to_u8 }
    frame = encoding.encode_lz4_record_frame(raw, workspace).dup
    positions = table.reject(-1).map { |entry| (entry & 0x3fffff) - history }
    {1, 15, 16, 18, 30, 32, 33, 47, 48, 50, 62, 64}.each do |position|
      positions.should contain(position)
    end
    {17, 19, 31, 49, 63}.each { |position| positions.should_not contain(position) }
    CrystalClick::CompressedBlock.decode_all(frame).should eq(raw)
    dense = raw[history..]
    encoding.encode_lz4_record_frame(dense, workspace)
    table.any? { |entry| (entry & 0x3fffff) == 17 }.should be_true
    encoding.encode_lz4_record_frame(raw, workspace).should eq(frame)
  end
end
