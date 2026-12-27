require "spec"
require "../../src/crystal-click/client"
require "../../src/crystal-click/internal/processor_profile"

private def sample(id : UInt64, parents : Array(UInt64), *, node = "a", query_id = "q",
                   elapsed = 10_u64, input_wait = 2_u64, output_wait = 3_u64)
  CrystalClick::ProcessorSample.new(node, query_id, 123_i64, id, parents, "Read", 0_u64,
    elapsed, input_wait, output_wait, 4_u64, 8_u64, 5_u64, 10_u64)
end

describe CrystalClick::ProcessorProfile do
  it "uses typed bound parameters, node scope, time bounds and a result limit" do
    processor = CrystalClick::ProcessorProfile.processor_request("q' OR 1=1", 100_i64, 200_i64, 9_u64)
    metric = CrystalClick::ProcessorProfile.metric_request("q' OR 1=1", 100_i64, 200_i64, 9_u64)
    {processor, metric}.each do |request|
      request.sql.should contain("hostname = FQDN()")
      request.sql.should contain("{query_id:String}")
      request.sql.should contain("{from_us:Int64}")
      request.sql.should contain("{until_us:Int64}")
      request.sql.should contain("{limit:UInt64}")
      request.sql.should_not contain("q' OR")
      request.parameters.size.should eq(4)
    end
    processor.sql.should contain("system.processors_profile_log")
    metric.sql.should contain("system.query_metric_log")
    processor.sql.should contain("CAST(name AS String)")
    {processor, metric}.each { |request| request.sql.should contain("CAST(hostname AS String)") }
  end

  it "rejects empty identity, invalid time ranges and unbounded limits" do
    [{"", 1_i64, 2_i64, 1_u64}, {"q", 2_i64, 2_i64, 1_u64},
     {"q", 3_i64, 2_i64, 1_u64}, {"q", 1_i64, 2_i64, 0_u64},
     {"q", 1_i64, 2_i64, UInt64::MAX}].each do |args|
      expect_raises(ArgumentError) { CrystalClick::ProcessorProfile.processor_request(*args) }
      expect_raises(ArgumentError) { CrystalClick::ProcessorProfile.metric_request(*args) }
    end
  end

  it "keeps missing parent references scoped to node and query" do
    p = CrystalClick::ProcessorProfile.new([
      sample(1_u64, [] of UInt64, node: "a"),
      sample(2_u64, [1_u64, 9_u64], node: "b"),
      sample(9_u64, [] of UInt64, node: "b", query_id: "other"),
    ])
    p.missing_parent_ids.should eq([1_u64, 9_u64])
    p.missing_parents.should eq([{"b", "q", 1_u64}, {"b", "q", 9_u64}])
    p.duplicate_ids.should be_empty
  end

  it "exposes overlapping work and wait sums without claiming wall time or root cause" do
    p = CrystalClick::ProcessorProfile.new([
      sample(1_u64, [] of UInt64, elapsed: UInt64::MAX),
      sample(2_u64, [1_u64], elapsed: 5_u64),
    ])
    p.elapsed_us.should eq(UInt64::MAX.to_u128 + 5_u128)
    p.input_wait_elapsed_us.should eq(4_u128)
    p.output_wait_elapsed_us.should eq(6_u128)
    p.missing_parent_ids.should be_empty
    p.processors.size.should eq(2)
  end

  it "reports duplicate IDs only within the same node and query" do
    p = CrystalClick::ProcessorProfile.new([
      sample(1_u64, [] of UInt64),
      sample(1_u64, [] of UInt64, node: "b"),
      sample(1_u64, [] of UInt64),
    ])
    p.duplicate_ids.should eq([1_u64])
    p.duplicates.should eq([{"a", "q", 1_u64}])
    p.elapsed_us.should be_nil
    p.input_wait_elapsed_us.should be_nil
    p.output_wait_elapsed_us.should be_nil
  end

  it "does not turn absent samples into zero cost" do
    p = CrystalClick::ProcessorProfile.new([] of CrystalClick::ProcessorSample)
    p.elapsed_us.should be_nil
    p.input_wait_elapsed_us.should be_nil
    p.output_wait_elapsed_us.should be_nil
  end

  it "does not aggregate across different nodes or attempts" do
    p = CrystalClick::ProcessorProfile.new([
      sample(1_u64, [] of UInt64),
      sample(1_u64, [] of UInt64, node: "b"),
      sample(1_u64, [] of UInt64, query_id: "another"),
    ])
    p.duplicates.should be_empty
    p.elapsed_us.should be_nil
    p.input_wait_elapsed_us.should be_nil
    p.output_wait_elapsed_us.should be_nil
  end

  it "keeps the summary detached from mutable parent lists and returned arrays" do
    parents = [1_u64]
    p = CrystalClick::ProcessorProfile.new([sample(2_u64, parents)])
    parents.clear
    p.processors.first.parent_ids.clear
    p.processors.clear
    p.missing_parents.clear
    p.processors.first.parent_ids.should eq([1_u64])
    p.missing_parent_ids.should eq([1_u64])
  end

  it "rejects oversized processor graphs instead of silently truncating" do
    sample_row = sample(1_u64, [] of UInt64)
    expect_raises(ArgumentError, /samples/) do
      CrystalClick::ProcessorProfile.new(Array.new(10_001, sample_row))
    end
    expect_raises(ArgumentError, /references/) do
      CrystalClick::ProcessorProfile.new([sample(1_u64, Array.new(100_001, 2_u64))])
    end
  end
end
