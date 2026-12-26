require "spec"
require "../../src/crystal-click/client"

module CrystalClick
  describe QuerySource do
    it "refuses a same-client transfer with a single lease before SELECT" do
      Client.open(host: "127.0.0.1", port: 1) do |db|
        source = QuerySource.new(db, "SELECT 1")
        result = Transfer.run(source, InsertSink.new(db, "rows", ack: :sync))
        result.sink_error.should be_a(TransferError)
        result.source_error.should be_nil
        result.receipts.should be_empty
        source.outcome.should be_nil
      end
    end
  end
end

module CrystalClick
  describe InsertSink do
    it "rejects unsupported acknowledgements, invalid tables and mismatched direct writes before checkout" do
      Client.open(host: "127.0.0.1", port: 1) do |db|
        expect_raises(ArgumentError) { InsertSink.new(db, "t", ack: InsertAck.new(99)) }
        expect_raises(ArgumentError) { InsertSink.new(db, "t SELECT 1", ack: :sync) }
        schema = Schema.new([Field.new("n", ColumnType::UInt64)])
        sink = InsertSink.new(db, "t", ack: :sync, schema: schema)
        receipt = sink.accept(Batch.new([Column.uint8("n", Bytes[1, 2])]))
        receipt.accepted?.should be_false
        receipt.status.not_sent?.should be_true
        receipt.reference.should be_nil
        receipt.error.should be_a(TransferError)
        receipt.insert.error.should be(receipt.error)
        receipt.insert.rows.should eq(2)
        receipt.insert.blocks.should eq(1)
        receipt.insert.attempt?.should be_nil
        sink.schema.should eq(schema)
      end
    end
  end
end
