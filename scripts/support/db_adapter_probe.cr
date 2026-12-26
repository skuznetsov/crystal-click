require "crystal-click/db"

private def check(value : Bool, message : String) : Nil
  raise message unless value
end

port = ARGV[0].to_i
mode = ARGV[1]
DB.open("crystalclick://127.0.0.1:#{port}/default?initial_pool_size=0&max_pool_size=1") do |db|
  if mode == "normal"
    check(db.query_one("SELECT toUInt64(42)", as: Int64) == 42_i64, "select")
    db.query("SELECT number, toString(number) FROM numbers(3) ORDER BY number") do |rs|
      n = 0
      rs.each do
        check(rs.next_column_index == 0, "column reset")
        check(rs.read(Int64) == n && rs.read(String) == n.to_s, "row")
        check(rs.next_column_index == 2, "column advance")
        n += 1
      end
      check(n == 3, "row count")
    end
    db.query("SELECT toUInt64(1) AS id WHERE 0") do |rs|
      check(rs.column_count == 1 && rs.column_name(0) == "id" && !rs.move_next, "empty schema")
    end
    db.query("SELECT CAST(NULL AS Nullable(String))") do |rs|
      check(rs.move_next && rs.read.nil? && !rs.move_next, "nullable scalar")
    end
    begin
      db.query("SELECT number FROM numbers(100001)") { |_| raise "oversized result exposed" }
      raise "result limit was ignored"
    rescue ex : CrystalClick::QueryError
      check(ex.cause.is_a?(CrystalClick::DBResultLimitError), "result limit cause lost")
    end
    # The server fails after earlier blocks. No buffered row may escape.
    exposed = false
    begin
      db.query("SELECT number, throwIf(number >= 65536) FROM numbers(131072) SETTINGS max_block_size=1024, max_threads=1") do |rs|
        exposed = true
      end
      raise "late server error was accepted"
    rescue ex : CrystalClick::QueryError
      check(!exposed, "partial result exposed")
      check(ex.outcome.boundary.server_exception?, "late error lost server boundary")
      check(ex.outcome.delivered_rows > 0, "late error did not follow any Native rows")
      puts "LATE #{ex.outcome.attempt?.not_nil!.query_id}"
    end
    check(db.query_one("SELECT toUInt64(9)", as: Int64) == 9_i64, "recovery")
    begin
      db.query("SELECT [toUInt64(1)]") { |_| raise "array was exposed" }
      raise "array result was accepted"
    rescue ex : CrystalClick::QueryError
      check(ex.cause.is_a?(CrystalClick::DBUnsupportedError), "array error lost")
    end
    begin
      db.query("SELECT toUInt64(1)", 1) { |_| raise "argument was accepted" }
      raise "argument was accepted"
    rescue ex : CrystalClick::DBUnsupportedError
    end
    begin
      db.transaction { |_| raise "transaction was accepted" }
    rescue ex : CrystalClick::DBUnsupportedError
    end
    begin
      db.prepared.query("SELECT 1")
      raise "prepared was accepted"
    rescue ex : CrystalClick::DBUnsupportedError
    end
    begin
      db.exec("INSERT INTO nowhere VALUES (1)")
      raise "SQL exec was accepted"
    rescue ex : CrystalClick::DBUnsupportedError
    end
  else
    db.using_connection do |conn|
      adapter = conn.as(CrystalClick::DBConnection)
      batch = CrystalClick::Batch.new([CrystalClick::Column.uint64("s5_fault_value", [22_u64])])
      receipt = adapter.insert("s5_fault_after", batch, ack: :sync)
      if mode == "fault"
        check(receipt.unknown?, "lost response must be unknown")
      else
        check(receipt.confirmed?, "insert must be confirmed")
      end
      ref = receipt.attempt? || raise "missing attempt"
      puts "ATTEMPT #{ref.query_id}"
      STDOUT.flush
    end
  end
end
puts "PASS #{mode}"
