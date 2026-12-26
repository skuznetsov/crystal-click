require "spec"
require "../../src/crystal-click/client"

private def buffered_batch(*values : UInt8, name : String = "id") : CrystalClick::Batch
  CrystalClick::Batch.new([CrystalClick::Column.uint8(name, Bytes.new(values.size) { |i| values[i] })])
end

describe CrystalClick::BufferedInserter do
  it "validates the production client target and block before admission" do
    client = CrystalClick::Client.new
    expect_raises(ArgumentError) { client.inserter("events; DROP TABLE events", ack: CrystalClick::InsertAck::Sync) }
    expect_raises(ArgumentError) { client.inserter("events", ack: CrystalClick::InsertAck::Sync, max_rows: 0) }
    inserter = client.inserter("events", ack: CrystalClick::InsertAck::Sync)
    expect_raises(ArgumentError) { inserter.enqueue(buffered_batch(1_u8, name: "invalid-name")) }
    empty = CrystalClick::Batch.new([CrystalClick::Column.uint8("id", Bytes.empty)])
    expect_raises(ArgumentError) { inserter.enqueue(empty) }
    inserter.close(timeout: Time::Span.zero).timed_out?.should be_false
    client.close
  end

  it "seals groups before crossing the row cap and resolves every ticket" do
    sizes = [] of Int32
    inserter = CrystalClick::BufferedInserter.new("events",
      ack: CrystalClick::InsertAck::Sync, max_rows: 3, max_bytes: 4096_i64,
      max_age: 10.seconds, max_pending_groups: 3,
      charge: ->(batch : CrystalClick::Batch) { batch.row_count.to_i64 }) do |batches|
      sizes << batches.sum(&.row_count)
      CrystalClick::InsertReceipt.new(CrystalClick::InsertStatus::Confirmed,
        CrystalClick::InsertAck::Sync, batches.sum(&.row_count).to_i64, batches.size)
    end

    first = inserter.enqueue(buffered_batch(1_u8, 2_u8))
    first.receipt?.should be_nil
    inserter.inspect.should eq("CrystalClick::BufferedInserter")
    inserter.to_s.should_not contain("@forming")
    second = inserter.enqueue(buffered_batch(3_u8, 4_u8))
    inserter.flush(timeout: 2.seconds).timed_out?.should be_false
    sizes.should eq([2, 2])
    first.await.status.should eq(CrystalClick::InsertStatus::Confirmed)
    second.await.status.should eq(CrystalClick::InsertStatus::Confirmed)
    inserter.close(timeout: 2.seconds).timed_out?.should be_false
  end
end

describe CrystalClick::BufferedInserter do
  it "bounds active work, wakes blocked admission on close, and can rejoin after timeout" do
    entered = Channel(Nil).new(1)
    release = Channel(Nil).new(1)
    inserter = CrystalClick::BufferedInserter.new("events",
      ack: CrystalClick::InsertAck::Sync, max_rows: 2, max_bytes: 4096_i64,
      max_age: 10.seconds, max_pending_groups: 1,
      charge: ->(batch : CrystalClick::Batch) { batch.row_count.to_i64 }) do |batches|
      entered.send(nil)
      release.receive
      CrystalClick::InsertReceipt.new(CrystalClick::InsertStatus::Confirmed,
        CrystalClick::InsertAck::Sync, batches.sum(&.row_count).to_i64, batches.size)
    end

    ticket = inserter.enqueue(buffered_batch(1_u8, 2_u8))
    select
    when entered.receive
    when timeout(2.seconds)
      fail "writer did not start"
    end
    expect_raises(CrystalClick::BufferedInsertTimeoutError) do
      inserter.enqueue(buffered_batch(3_u8), timeout: Time::Span.zero)
    end
    started = Channel(Nil).new(1)
    result = Channel(Bool).new(1)
    spawn do
      started.send(nil)
      begin
        inserter.enqueue(buffered_batch(4_u8), timeout: 5.seconds)
        result.send(false)
      rescue CrystalClick::BufferedInsertClosedError
        result.send(true)
      end
    end
    started.receive
    Fiber.yield
    drain = inserter.close(timeout: Time::Span.zero)
    drain.timed_out?.should be_true
    drain.remaining_groups.should eq(1)
    drain.remaining_batches.should eq(1)
    drain.remaining_rows.should eq(2_i64)
    ticket.receipt?.should be_nil
    select
    when closed = result.receive
      closed.should be_true
    when timeout(2.seconds)
      fail "blocked admission did not wake on close"
    end
    expect_raises(CrystalClick::BufferedInsertClosedError) { inserter.enqueue(buffered_batch(5_u8)) }
    release.send(nil)
    inserter.close(timeout: 2.seconds).timed_out?.should be_false
    ticket.await.status.should eq(CrystalClick::InsertStatus::Confirmed)
    inserter.flush(timeout: Time::Span.zero).remaining_groups.should eq(0)
  end

  it "charges whole blocks, rejects oversized batches and preserves the first schema" do
    sizes = [] of Int32
    inserter = CrystalClick::BufferedInserter.new("events",
      ack: CrystalClick::InsertAck::Sync, max_rows: 10, max_bytes: 5_i64,
      max_age: 10.seconds, max_pending_groups: 3,
      charge: ->(batch : CrystalClick::Batch) { batch.row_count.to_i64 + 2 }) do |batches|
      sizes << batches.size
      CrystalClick::InsertReceipt.new(CrystalClick::InsertStatus::Confirmed,
        CrystalClick::InsertAck::Sync, batches.sum(&.row_count).to_i64, batches.size)
    end

    first = inserter.enqueue(buffered_batch(1_u8))
    expect_raises(CrystalClick::BufferedInsertLimitError) do
      inserter.enqueue(buffered_batch(1_u8, 2_u8, 3_u8, 4_u8))
    end
    expect_raises(ArgumentError) { inserter.enqueue(buffered_batch(2_u8, name: "other")) }
    second = inserter.enqueue(buffered_batch(2_u8))
    inserter.flush(timeout: 2.seconds).timed_out?.should be_false
    sizes.should eq([1, 1])
    first.await.status.should eq(CrystalClick::InsertStatus::Confirmed)
    second.await.status.should eq(CrystalClick::InsertStatus::Confirmed)
    inserter.close(timeout: 2.seconds).timed_out?.should be_false
  end

  it "flushes by age during continuous submissions" do
    writes = Channel(Int32).new(100)
    submitted = Atomic(Int32).new(0)
    inserter = CrystalClick::BufferedInserter.new("events",
      ack: CrystalClick::InsertAck::Sync, max_rows: 1000, max_bytes: 4096_i64,
      max_age: 20.milliseconds, max_pending_groups: 4,
      charge: ->(batch : CrystalClick::Batch) { batch.row_count.to_i64 }) do |batches|
      writes.send(submitted.get)
      CrystalClick::InsertReceipt.new(CrystalClick::InsertStatus::Confirmed,
        CrystalClick::InsertAck::Sync, batches.sum(&.row_count).to_i64, batches.size)
    end

    tickets = [] of CrystalClick::BufferedInsertTicket
    50.times do
      tickets << inserter.enqueue(buffered_batch(1_u8))
      submitted.add(1)
      sleep 2.milliseconds
    end
    select
    when n = writes.receive
      n.should be < 50
    when timeout(1.second)
      fail "age did not flush during sustained traffic"
    end
    inserter.close(timeout: 2.seconds).timed_out?.should be_false
    tickets.each { |ticket| ticket.await.status.should eq(CrystalClick::InsertStatus::Confirmed) }
  end

  it "keeps earlier receipts when a later writer raises and continues with subsequent groups" do
    calls = 0
    inserter = CrystalClick::BufferedInserter.new("events",
      ack: CrystalClick::InsertAck::Sync, max_rows: 1, max_bytes: 4096_i64,
      max_age: 10.seconds, max_pending_groups: 3,
      charge: ->(batch : CrystalClick::Batch) { batch.row_count.to_i64 }) do |batches|
      calls += 1
      raise "lost acknowledgement" if calls == 2
      CrystalClick::InsertReceipt.new(CrystalClick::InsertStatus::Confirmed,
        CrystalClick::InsertAck::Sync, batches.sum(&.row_count).to_i64, batches.size)
    end

    first = inserter.enqueue(buffered_batch(1_u8))
    second = inserter.enqueue(buffered_batch(2_u8))
    third = inserter.enqueue(buffered_batch(3_u8))
    inserter.close(timeout: 2.seconds).timed_out?.should be_false
    first.await.status.should eq(CrystalClick::InsertStatus::Confirmed)
    second.await.status.should eq(CrystalClick::InsertStatus::Unknown)
    third.await.status.should eq(CrystalClick::InsertStatus::Confirmed)
    calls.should eq(3)
  end

  it "joins the flush barrier without waiting for later admissions" do
    entered = Channel(Int32).new(2)
    release = Channel(Nil).new(1)
    calls = 0
    inserter = CrystalClick::BufferedInserter.new("events",
      ack: CrystalClick::InsertAck::Sync, max_rows: 1, max_bytes: 4096_i64,
      max_age: 10.seconds, max_pending_groups: 2,
      charge: ->(batch : CrystalClick::Batch) { batch.row_count.to_i64 }) do |batches|
      calls += 1
      entered.send(calls)
      release.receive
      CrystalClick::InsertReceipt.new(CrystalClick::InsertStatus::Confirmed,
        CrystalClick::InsertAck::Sync, batches.sum(&.row_count).to_i64, batches.size)
    end

    first = inserter.enqueue(buffered_batch(1_u8))
    select
    when n = entered.receive
      n.should eq(1)
    when timeout(2.seconds)
      fail "first writer did not start"
    end
    started = Channel(Nil).new(1)
    drained = Channel(CrystalClick::BufferedInsertDrain).new(1)
    spawn do
      started.send(nil)
      drained.send(inserter.flush(timeout: 2.seconds))
    end
    started.receive
    Fiber.yield
    second = inserter.enqueue(buffered_batch(2_u8))
    release.send(nil)
    select
    when n = entered.receive
      n.should eq(2)
    when timeout(2.seconds)
      fail "second writer did not start"
    end
    select
    when result = drained.receive
      result.timed_out?.should be_false
      result.remaining_groups.should eq(0)
    when timeout(1.second)
      fail "flush waited for a later group"
    end
    first.await.status.should eq(CrystalClick::InsertStatus::Confirmed)
    second.receipt?.should be_nil
    release.send(nil)
    inserter.close(timeout: 2.seconds).timed_out?.should be_false
    second.await.status.should eq(CrystalClick::InsertStatus::Confirmed)
    first.await.status.should eq(CrystalClick::InsertStatus::Confirmed)
  end
end
