require "../../src/crystal-click/client"

include CrystalClick

private record InsertRow, id : UInt64, label : String
private record NestedRow, id : UInt64, note : String?, nums : Array(UInt64), flag : Bool,
  attrs : Array(Tuple(String, UInt64)), payload : String

private def check(condition : Bool, message : String) : Nil
  raise message unless condition
end

private def batch(ids : Array(UInt64), labels : Array(String)) : Batch
  Batch.new([Column.uint64("id", ids), Column.string("label", labels)])
end

private def receipt(name : String, result : InsertReceipt, expected : Symbol) : Nil
  good = case expected
         when :confirmed then result.status.confirmed?
         when :rejected  then result.status.rejected?
         when :unknown   then result.status.unknown?
         else                 false
         end
  check(good, "#{name}: unexpected receipt #{result.status}, error #{result.error.try(&.class)}")
  ref = result.attempt? || raise "#{name}: missing dispatched attempt"
  check(result.ack == InsertAck::Sync, "#{name}: wrong acknowledgement policy")
  puts "ATTEMPT #{name} #{ref.query_id}"
  STDOUT.flush
end

private def select_ok(db : Client) : Nil
  check(db.scalar("SELECT toUInt8(7)", as: UInt8) == 7, "SELECT after insert failed")
end

# Eight fibers share two pending slots. Validate the group boundary without
# assuming which producer reaches it first. The CLI verifies all 256 IDs.
private def concurrent_inserts(db : Client, mode : String) : Nil
  buffer = db.inserter("s5_#{mode}_many", ack: :sync, max_rows: 17, max_age: 30.seconds, max_pending_groups: 2)
  reports = Channel(Array(BufferedInsertTicket) | Exception).new(8)
  8.times do |worker|
    spawn do
      begin
        tickets = Array(BufferedInsertTicket).new(32) do |offset|
          Fiber.yield
          buffer.enqueue(Batch.from_rows([{id: (worker * 32 + offset).to_u64}]), timeout: 15.seconds)
        end
        reports.send(tickets)
      rescue ex
        reports.send(ex)
      end
    end
  end
  tickets = [] of BufferedInsertTicket
  8.times do
    report = reports.receive
    raise report if report.is_a?(Exception)
    tickets.concat(report)
  end
  check(!buffer.close(timeout: 15.seconds).timed_out?, "concurrent groups did not drain")
  receipts = tickets.uniq.map(&.await)
  check(tickets.size == 256 && receipts.size == 16 && receipts.sum(&.rows) == 256, "concurrent receipt count")
  receipts.each_with_index do |result, index|
    check(result.rows == result.blocks && result.rows.in?(1, 17), "unexpected concurrent group size")
    receipt("#{mode}_many_#{index}", result, :confirmed)
  end
end

private def exercise(db : Client, mode : String) : Nil
  table = "s5_#{mode}_main"
  # A valid first block must stay local if any later block fails preflight.
  invalid = db.insert_batches(table, [batch([90_u64], ["never"]),
                                      Batch.new([Column.uint64("id", [91_u64])])], ack: :sync)
  check(invalid.not_sent? && invalid.attempt?.nil?, "schema drift dispatched an insert")
  unsupported = db.insert("#{table} RETURNING id", batch([92_u64], ["never"]), ack: :sync)
  check(unsupported.not_sent? && unsupported.attempt?.nil?, "RETURNING dispatched an insert")

  direct = db.insert_columns(table, [Column.uint64("id", [1_u64, 2_u64]),
                                     Column.string("label", ["one", "two"])], ack: :sync)
  receipt("#{mode}_direct", direct, :confirmed)
  check(direct.rows == 2 && direct.blocks == 1, "direct counts")

  multiple = db.insert_batches(table, [batch([3_u64], ["three"]), batch([4_u64], ["four"])], ack: :sync)
  receipt("#{mode}_multiple", multiple, :confirmed)
  check(multiple.rows == 2 && multiple.blocks == 2, "multiple-block counts")

  records = db.insert_rows(table, [InsertRow.new(5_u64, "five"), InsertRow.new(6_u64, "six")], ack: :sync)
  receipt("#{mode}_records", records, :confirmed)
  check(records.rows == 2, "record count")

  # An owned String larger than several upload buffers and duplicate Map
  # keys exercise record conversion and streamed block encoding together.
  payload = String.build { |io| 16000.times { io << "crystal-s5-" } }
  nested = db.insert_rows("s5_#{mode}_nested", [
    NestedRow.new(31_u64, nil, [0_u64, UInt64::MAX], true,
      [{"dup", 1_u64}, {"dup", 2_u64}], payload),
    NestedRow.new(32_u64, "present", [] of UInt64, false,
      [] of Tuple(String, UInt64), "short"),
  ], ack: :sync)
  receipt("#{mode}_nested", nested, :confirmed)
  check(nested.rows == 2, "nested count")

  # The selected column is absent from the INSERT list. ClickHouse must
  # evaluate the table's DEFAULT expression.
  default = db.insert("s5_#{mode}_default", Batch.new([Column.uint64("id", [9_u64])]), ack: :sync)
  receipt("#{mode}_default", default, :confirmed)

  bad_schema = db.insert(table, Batch.new([Column.uint8("id", Bytes[7])]), ack: :sync)
  receipt("#{mode}_schema", bad_schema, :rejected)
  check(bad_schema.error.is_a?(MappingError), "schema mismatch lost mapping error")
  select_ok(db)

  missing = db.insert("s5_#{mode}_missing", batch([8_u64], ["missing"]), ack: :sync)
  receipt("#{mode}_missing", missing, :rejected)
  check(missing.error.try(&.as?(ServerError)).try(&.code) == 60, "missing table lost server error")
  select_ok(db)

  # A prior confirmed group remains visible if a subsequent group violates
  # a constraint. Both futures from the first flush share one receipt.
  buffer = db.inserter("s5_#{mode}_buffer", ack: :sync, max_rows: 2, max_age: 30.seconds)
  a = buffer.enqueue(batch([11_u64], ["eleven"]))
  b = buffer.enqueue(batch([12_u64], ["twelve"]))
  c = buffer.enqueue(batch([1001_u64], ["invalid"]))
  closed = buffer.close(timeout: 10.seconds)
  check(!closed.timed_out?, "buffer close timed out")
  first = a.await
  check(first.same?(b.await), "buffer group did not share receipt")
  receipt("#{mode}_buffer_good", first, :confirmed)
  failed = c.await
  receipt("#{mode}_buffer_bad", failed, :unknown)
  check(failed.error.try(&.as?(ServerError)).try(&.code) == 469, "buffer failure lost constraint error")
  select_ok(db)

  # A parameterized query upgrades the Native connection to revision 54459.
  # The subsequent insert must keep that negotiated revision usable.
  request = db.request("SELECT {v:UInt64}", params: {v: 77_u64})
  outcome = db.query(request) { |result| check(result[0][0] == 77_u64, "parameter value") }
  check(outcome.attempt?.try(&.protocol_revision) == 54459, "parameter revision")
  upgraded = db.insert(table, batch([7_u64], ["seven"]), ack: :sync)
  receipt("#{mode}_upgraded", upgraded, :confirmed)
  check(upgraded.attempt?.try(&.protocol_revision) == 54459, "insert lost upgraded revision")
  concurrent_inserts(db, mode)
  select_ok(db)
end

private def fault(db : Client, mode : String) : Nil
  if mode == "fault-before"
    result = db.insert("s5_fault_before", Batch.new([Column.uint64("s5_fault_value", [21_u64])]), ack: :sync)
    receipt("fault_before", result, :unknown)
  else
    # One admitted group fills the entire queue. The proxy withholds the
    # terminal response until the independent CLI observes the applied row.
    buffer = db.inserter("s5_fault_after", ack: :sync, max_rows: 1,
      max_pending_groups: 1, max_age: 30.seconds)
    ticket = buffer.enqueue(Batch.new([Column.uint64("s5_fault_value", [22_u64])]))
    begin
      buffer.enqueue(Batch.new([Column.uint64("s5_fault_value", [23_u64])]), timeout: Time::Span.zero)
      raise "saturated buffer admitted a second group"
    rescue BufferedInsertTimeoutError
    end
    expired = buffer.close(timeout: Time::Span.zero)
    check(expired.timed_out? && expired.remaining_groups == 1 && expired.remaining_batches == 1 &&
          expired.remaining_rows == 1 && ticket.receipt?.nil?, "expired close lost pending work")
    puts "SYNC after"
    STDOUT.flush
    drained = buffer.close(timeout: 10.seconds)
    check(!drained.timed_out? && drained.remaining_groups == 0 && drained.remaining_batches == 0 &&
          drained.remaining_rows == 0, "rejoined close did not drain")
    result = ticket.await
    receipt("fault_after", result, :unknown)
  end
  check(!result.error.nil?, "fault lost error")
  select_ok(db)
end

tcp, tls, ca, mode = ARGV
secure = mode == "tls"
Client.open(host: secure ? "localhost" : "127.0.0.1", port: (secure ? tls : tcp).to_i,
  tls: secure, ca_file: secure ? ca : nil, connect_timeout: 3.seconds,
  io_timeout: 12.seconds, query_timeout: 15.seconds) do |db|
  if mode.starts_with?("fault-")
    fault(db, mode)
  else
    exercise(db, mode)
  end
end
puts "PASS #{mode}"
