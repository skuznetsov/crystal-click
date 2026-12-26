require "spec"
require "../../src/crystal-click/core"

private class S7WitnessSource < CrystalClick::BatchSource
  getter visits = 0

  protected def produce(& : CrystalClick::Batch, CrystalClick::BatchPosition -> Nil) : Nil
    3.times do |i|
      @visits += 1
      yield CrystalClick::Batch.new([CrystalClick::Column.uint64("id", [i.to_u64])]), CrystalClick::BatchPosition.new(i.to_u64)
    end
  end
end

private class S7WitnessSink < CrystalClick::BatchSink
  def accept(batch : CrystalClick::Batch) : CrystalClick::BatchReceipt
    raise IO::Error.new("disconnected") if batch[0][0] == 1_u64
    CrystalClick::BatchReceipt.new(:accepted)
  end
end

describe CrystalClick::Transfer do
  it "keeps the accepted prefix, marks an interrupted sink uncertain and never reopens a source" do
    source = S7WitnessSource.new
    result = CrystalClick::Transfer.run(source, S7WitnessSink.new)
    result.success?.should be_false
    result.source_error.should be_nil
    result.sink_error.should be_a(IO::Error)
    result.accepted_rows.should eq(1)
    result.receipts.map(&.receipt.status).should eq([CrystalClick::BatchStatus::Accepted, CrystalClick::BatchStatus::Unknown])
    result.receipts.last.position.source_row_offset.should eq(1)
    source.visits.should eq(2)
    expect_raises(CrystalClick::TransferError) { source.each { } }
  end
end

private class S7DecliningSink < CrystalClick::BatchSink
  def initialize(@result : CrystalClick::BatchReceipt)
  end

  def accept(batch : CrystalClick::Batch) : CrystalClick::BatchReceipt
    @result
  end
end

private class S7ChangingSource < CrystalClick::BatchSource
  protected def produce(& : CrystalClick::Batch, CrystalClick::BatchPosition -> Nil) : Nil
    ["x", "y"].each_with_index do |name, i|
      yield CrystalClick::Batch.new([CrystalClick::Column.uint8(name, Bytes[42])]), CrystalClick::BatchPosition.new(i.to_u64)
    end
  end
end

module CrystalClick
  describe Transfer do
    it "stops before the batch that would exceed the receipt budget" do
      source = S7WitnessSource.new
      sink = S7DecliningSink.new(BatchReceipt.new(:published, "part-1"))
      expect_raises(ArgumentError) { Transfer.run(source, sink, max_receipts: 0) }
      report = Transfer.run(source, sink, max_receipts: 1)
      report.source_error.should be_a(TransferError)
      report.source_complete?.should be_false
      report.sink_error.should be_nil
      report.receipts.first.receipt.reference.should eq("part-1")
      report.receipts.clear
      report.receipts.size.should eq(1)
      report.accepted_rows.should eq(1)
      source.visits.should eq(2)
    end

    it "keeps the exact source error category and avoids submitting schema drift" do
      report = Transfer.run(S7ChangingSource.new, S7DecliningSink.new(BatchReceipt.new(:confirmed)))
      report.source_error.try(&.message).should eq("source schema changed")
      report.schema.not_nil![0].name.should eq("x")
      report.receipts.size.should eq(1)
      report.sink_error.should be_nil
    end

    it "does not promote refusals or uncertain writes without exceptions" do
      [BatchStatus::Rejected, BatchStatus::Unknown, BatchStatus::NotSent].each do |status|
        source = S7WitnessSource.new
        original = BatchReceipt.new(status)
        report = Transfer.run(source, S7DecliningSink.new(original))
        report.success?.should be_false
        report.accepted_rows.should eq(0)
        report.sink_error.should be_a(TransferError)
        report.receipts.first.receipt.should be(original)
        report.receipts.first.rows.should eq(1)
        source.visits.should eq(1)
      end
      expect_raises(ArgumentError) { BatchReceipt.new(:confirmed, error: IO::Error.new("not confirmed")) }
    end

    it "claims a source before the first callback, even on break or application error" do
      source = S7WitnessSource.new
      source.each do |batch, position|
        done = Channel(Exception?).new(1)
        spawn do
          begin
            source.each { fail "second consumer" }
            done.send(nil)
          rescue ex
            done.send(ex)
          end
        end
        done.receive.should be_a(TransferError)
        position.source_row_offset.should eq(0)
        batch.row_count.should eq(1)
        break
      end
      source.visits.should eq(1)
      expect_raises(TransferError) { source.each { } }
      other = S7WitnessSource.new
      expect_raises(IO::Error) { other.each { raise IO::Error.new("application") } }
      expect_raises(TransferError) { other.each { } }
    end

    it "detaches schema declarations and constructs all empty physical lanes" do
      fields = ColumnType.values.map { |type| Field.new("repeated", type) }
      schema = Schema.new(fields)
      fields.clear
      schema.size.should eq(22)
      header = schema.empty_batch
      header.schema.should eq(schema)
      header.row_count.should eq(0)
      expect_raises(KeyError, /ambiguous/) { header["repeated"] }
      expect_raises(ArgumentError) { Schema.new([] of Field) }
    end
  end
end

private class S7TerminalDrift < CrystalClick::BatchSource
  @finished = false

  def schema : CrystalClick::Schema?
    CrystalClick::Schema.new([CrystalClick::Field.new(@finished ? "other" : "id", CrystalClick::ColumnType::UInt64)])
  end

  protected def produce(& : CrystalClick::Batch, CrystalClick::BatchPosition -> Nil) : Nil
    yield CrystalClick::Batch.new([CrystalClick::Column.uint64("id", [7_u64])]), CrystalClick::BatchPosition.new(0_u64)
    @finished = true
  end
end

describe CrystalClick::BatchSource do
  it "retains accepted rows but fails when terminal metadata contradicts the last batch" do
    report = CrystalClick::Transfer.run(S7TerminalDrift.new, S7WitnessSink.new)
    report.accepted_rows.should eq(1)
    report.source_error.should be_a(CrystalClick::TransferError)
    report.source_complete?.should be_false
    report.success?.should be_false
  end
end
