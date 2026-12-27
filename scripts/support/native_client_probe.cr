require "../../src/crystal-click/client"

# This executable is controlled by check_native_client.py. Its stdout contains
# only protocol markers; test failures go to stderr through the normal exception.
def check(condition : Bool, message : String) : Nil
  raise message unless condition
end

class ProbeConsumerError < Exception
end

def one_value(db : CrystalClick::Client, reused : Bool) : Nil
  values = [] of UInt8
  job = db.start("SELECT toUInt8(42) AS value") do |batch|
    batch.row_count.times { |row| values << batch[0][row].as(UInt8) }
  end
  outcome = job.await
  check(outcome.succeeded?, "follow-up SELECT failed")
  check(outcome.reused? == reused, "unexpected follow-up connection reuse")
  check(values == [42_u8], "follow-up SELECT returned unexpected values")
end

def expanded_limit(db : CrystalClick::Client) : Nil
  sql = "SELECT CAST('' AS String) AS s FROM numbers(1000) SETTINGS max_threads=1, max_block_size=1000"
  calls = 0
  job = db.start(sql) { calls += 1 }
  outcome = job.await
  error = outcome.error
  check(outcome.failed? && error.is_a?(CrystalClick::Native::LimitError) &&
        error.message.to_s.includes?("expanded"), "wrong expanded limit outcome: #{error}")
  check(calls == 0 && outcome.delivered_rows == 0, "oversized block delivered")
  check(db.pool_stats.busy == 0 && db.pool_stats.idle == 0, "failed lease retained")
  one_value(db, false)
  check(db.pool_stats.busy == 0 && db.pool_stats.idle == 1, "successor lease not reusable")
end

# Return only the views. The first block must survive later Data packets,
# connection reuse, client shutdown and GC without retaining the Batch.
def retained_views(db : CrystalClick::Client) : Array(Bytes)
  sql = "SELECT number AS id, number + 1 AS next_id, " \
        "CAST(multiIf(number = 2, repeat('x', 65535), number = 3, repeat('y', 65536), " \
        "number % 2 = 0, 'ab', '') AS String) AS tag FROM numbers(16401) " \
        "SETTINGS max_threads=1, max_block_size=8192"
  held = [] of Bytes
  seen = 0
  blocks = 0
  outcome = db.query_columns(sql) do |batch|
    ids = batch.column(0, UInt64)
    successors = batch.column(1, UInt64)
    tags = batch[2]
    blocks += 1
    # Keep only a nested, interior slice of the first 64 KiB numeric lane.
    held << batch[0].values_view[96, 24][8, 8] if seen == 0
    i = 0
    tags.each_string_view do |tag|
      check(ids[i] == seen && successors[i] == seen + 1, "large lane value changed")
      check(tag.read_only? && tag == tags.string_view(i), "sequential string view changed")
      held << tag if seen < 5 || seen == 16_400
      held << tag[1, 1] if seen == 9_000
      i += 1
      seen += 1
    end
    check(i == batch.row_count, "wrong number of string slots")
  end
  check(outcome.reused? && seen == 16_401 && blocks > 1, "missing multi-block delivery on reused connection")
  wide = "SELECT number, CAST(if(number % 2 = 0, 'even', 'odd-value') AS String) AS tag " \
         "FROM numbers(65536) SETTINGS max_threads=1, max_block_size=65536"
  outcome = db.query_columns(wide) do |batch|
    check(batch.row_count == 65_536, "wide lane split")
    held << batch[0].values_view[524_276, 12][4, 8]
    # Retain only interior slices from the sequential walk. Collect
    # between the two windows, then continue with the same cursor.
    tags = batch[1]
    i = 0
    tags.each_string_view do |tag|
      check(tag.read_only? && tag == (i.even? ? "even" : "odd-value").to_slice, "wide scan changed")
      if i == 10_001 || i == 40_000
        check(tag.to_unsafe == tags.string_view(i).to_unsafe, "wide scan copied a tag")
        held << (i == 10_001 ? tag[4, 5] : tag[1, 2])
      end
      GC.collect if i == 32_768
      i += 1
    end
    check(i == batch.row_count, "wide scan lost a slot")
  end
  check(outcome.succeeded? && outcome.delivered_rows == 65_536, "incomplete wide query")
  one_value(db, true)
  held
end

def smoke(db : CrystalClick::Client) : Nil
  sql = "SELECT toUInt8(number) AS id, [toUInt8(number), toUInt8(number + 1)] AS a, " \
        "if(number = 0, CAST(NULL, 'Nullable(UInt8)'), CAST(7, 'Nullable(UInt8)')) AS n " \
        "FROM numbers(2) SETTINGS max_threads=1, max_block_size=1"
  rows = [] of Tuple(UInt8, Array(UInt8), UInt8?)
  job = db.start(sql) do |batch|
    check(batch.column_count == 3, "unexpected column count")
    check({batch[0].name, batch[0].type_name} == {"id", "UInt8"}, "unexpected id schema")
    check({batch[1].name, batch[1].type_name} == {"a", "Array(UInt8)"}, "unexpected array schema")
    check({batch[2].name, batch[2].type_name} == {"n", "Nullable(UInt8)"}, "unexpected nullable schema")
    batch.row_count.times do |row|
      rows << {batch[0][row].as(UInt8), batch[1][row].as(Bytes).to_a, batch[2][row].as(UInt8?)}
    end
  end
  outcome = job.await
  check(outcome.succeeded?, "smoke query failed: #{outcome.error}")
  check(outcome.delivered_rows == 2, "wrong smoke delivery count")
  check(outcome.delivered_bytes == 26, "wrong physical delivery size")
  check(outcome.attempt?.not_nil!.server.revision >= CrystalClick::Native::Protocol::REVISION,
    "missing negotiated server evidence")
  check(rows == [{0_u8, [0_u8, 1_u8], nil}, {1_u8, [1_u8, 2_u8], 7_u8}], "wrong smoke rows")
  one_value(db, true)
end

private record TypedHit, id : UInt64, label : String, maybe : String?, tags : Array(String),
  counts : Array(Tuple(String, UInt64)), payload : Bytes
private record TypedID, id : UInt64

def mapping_failure(&) : Nil
  begin
    yield
    raise "invalid mapping succeeded"
  rescue ex : CrystalClick::QueryError
    check(ex.cause.is_a?(CrystalClick::MappingError), "wrong mapping failure: #{ex.cause}")
    check(ex.outcome.failed?, "mapping failure lost outcome")
  end
end

def parameter_edges(db : CrystalClick::Client) : Nil
  # Exercise every byte through both escaped text and nested quoted strings.
  ["", "\\N", "NULL", "null", "0", String.new(Bytes.new(256) { |i| i.to_u8 })].each do |text|
    q = db.request("SELECT {p:Nullable(String)}", params: {p: text})
    check(db.scalar(q, as: String?) == text, "nullable string parameter changed")
    q = db.request("SELECT {p:Array(String)}", params: {p: [text, text]})
    check(db.scalar(q, as: Array(String)) == [text, text], "array string parameter changed")
  end
  # Minimum subnormal, first value above 1, and largest finite number.
  [1_u64, 0x3ff0000000000001_u64, 0x7fefffffffffffff_u64].each do |bits|
    q = db.request("SELECT {p:Float64}", params: {p: bits.unsafe_as(Float64)})
    check(db.scalar(q, as: Float64).unsafe_as(UInt64) == bits, "Float64 parameter changed")
  end
  [1_u32, 0x3f800001_u32, 0x7f7fffff_u32].each do |bits|
    q = db.request("SELECT {p:Float32}", params: {p: bits.unsafe_as(Float32)})
    check(db.scalar(q, as: Float32).unsafe_as(UInt32) == bits, "Float32 parameter changed")
  end
end

def typed(db : CrystalClick::Client) : Nil
  base = db.query("SELECT 1") { }
  check(base.attempt?.not_nil!.protocol_revision == 54429, "unexpected ordinary revision")
  label = "' OR 1=1 -- \\\\ \t\0\n{other:String}" + String.new(Bytes[255])
  pairs = [{"x'", UInt64::MAX}, {"x'", 7_u64}]
  payload = Bytes[0, 9, 255]
  tags = [label, "", "a,b"]
  sql = "SELECT {label:String} AS label, {id:UInt64} AS id, {maybe:Nullable(String)} AS maybe, " \
        "{tags:Array(String)} AS tags, {counts:Map(String, UInt64)} AS counts, {payload:Array(UInt8)} AS payload"
  q = db.request(sql, params: {id: UInt64::MAX, label: label, maybe: nil, tags: tags, counts: pairs, payload: payload})
  check(q.sql == sql, "request rewrote SQL")
  expected = TypedHit.new(UInt64::MAX, label, nil, tags.dup, pairs.dup, payload.dup)
  tags.clear
  pairs.clear
  payload.fill(42)
  hits = [] of TypedHit
  first = db.query(q, as: TypedHit) { |hit| hits << hit }
  check(first.attempt?.not_nil!.protocol_revision == 54459 && !first.reused?, "missing upgrade")
  check(hits == [expected], "record parameter round trip failed")
  rows = [] of CrystalClick::Row
  second = db.query_rows(q) { |row| rows << row }
  check(second.reused? && second.attempt?.not_nil!.query_id != first.attempt?.not_nil!.query_id, "request identity or reuse")
  columns = [] of CrystalClick::TypedColumn(String)
  third = db.query_columns(q) do |batch|
    columns << batch.column("label", String)
    check(batch.column("counts", Array(Tuple(String, UInt64)))[0] == expected.counts, "map column mismatch")
  end
  check(third.reused? && third.delivered_bytes == first.delivered_bytes, "column delivery mismatch")
  outcome = db.start(q, as: TypedHit) { |hit| hits << hit }.await
  check(outcome.succeeded? && outcome.reused? && hits == [expected, expected], "typed handle mismatch")
  single = db.request("SELECT {id:UInt64} AS id", params: {id: UInt64::MAX})
  check(db.scalar(single, as: UInt64) == expected.id, "scalar precision loss")
  db.query(single, as: TypedID) { |hit| check(hit.id == expected.id, "record mismatch") }
  db.query_rows(single) { |row| check(row[0] == expected.id, "row mismatch") }
  db.query_columns(single) { |batch| check(batch.column(0, UInt64)[0] == expected.id, "column mismatch") }
  nullable = db.request("SELECT {x:Nullable(String)}", params: {x: nil})
  check(db.scalar(nullable, as: String?).nil?, "scalar NULL mismatch")
  more = db.request("SELECT {u:UInt128}, {i:Int128}, {f:Float64}, {b:Bool}, {n:Nullable(UInt64)}, " \
                    "{a:Array(UInt64)}, {m:Map(String,String)}, {s:Nullable(String)}",
    params: {u: UInt128::MAX, i: Int128::MIN, f: -0.0_f64, b: true, n: UInt64::MAX,
             a: [UInt64::MAX], m: [{label, label}, {label, "b"}], s: "\\N"})
  nested = db.query_rows(more) do |row|
    check(row[0] == UInt128::MAX && row[1] == Int128::MIN, "128-bit parameter precision loss")
    check(row.get(2, Float64).unsafe_as(UInt64) == 1_u64 << 63 && row[3] == true, "float or boolean mismatch")
    check(row[4] == UInt64::MAX && row[5] == [UInt64::MAX], "nested numeric mismatch")
    check(row[6] == [{label, label}, {label, "b"}] && row[7] == "\\N", "nested string mismatch")
  end
  check(nested.delivered_rows == 1, "nested parameters produced no row")
  numeric = db.request("SELECT {max_threads:UInt8}, {u16:UInt16}, {u32:UInt32}, {i8:Int8}, " \
                       "{i16:Int16}, {i32:Int32}, {i64:Int64}, {f32:Float32}, {n8:Nullable(UInt8)}",
    params: {max_threads: UInt8::MAX, u16: UInt16::MAX, u32: UInt32::MAX, i8: Int8::MIN,
             i16: Int16::MIN, i32: Int32::MIN, i64: Int64::MIN, f32: 0.1_f32, n8: 9_u8})
  numbers = db.query_rows(numeric) do |row|
    check(row.get(0, UInt8) == UInt8::MAX && row.get(1, UInt16) == UInt16::MAX &&
          row.get(2, UInt32) == UInt32::MAX, "unsigned mismatch or setting name collision")
    check(row.get(3, Int8) == Int8::MIN && row.get(4, Int16) == Int16::MIN &&
          row.get(5, Int32) == Int32::MIN && row.get(6, Int64) == Int64::MIN, "signed mismatch")
    check(row.get(7, Float32) == 0.1_f32 && row.get(8, UInt8?) == 9_u8, "Float32 or nullable mismatch")
  end
  check(numbers.delivered_rows == 1, "numeric parameters produced no row")
  parameter_edges(db)
  duplicate = db.query_rows("SELECT number, number FROM numbers(1)") do |row|
    check(row.get(0, UInt64) == 0 && row.get(1, UInt64) == 0, "duplicate alias ordinals")
    begin
      row["number"]
      raise "accepted ambiguous name"
    rescue KeyError
    end
  end
  check(duplicate.delivered_rows == 1, "duplicate alias row missing")
  one_value(db, true)
  check(rows.size == 1 && rows[0].get("id", UInt64) == expected.id && rows[0][0] == label, "retained row changed")
  check(rows[0]["counts"] == expected.counts && rows[0]["maybe"].nil?, "retained map or NULL changed")
  check(columns.size == 1 && columns[0][0] == label, "retained column changed")

  stream = db.request("SELECT number AS id FROM numbers({num:UInt64}) SETTINGS max_threads=1, max_block_size=1",
    params: {num: 3_u64})
  ids = [] of UInt64
  db.query(stream, as: TypedID) { |hit| ids << hit.id }
  check(ids == [0_u64, 1_u64, 2_u64], "record mapping across blocks")
  db.query_rows(stream) do |row|
    check(row[0] == 0_u64, "unexpected first row")
    break
  end
  one_value(db, false)

  mapping_failure { db.query("SELECT toUInt8(7) AS id WHERE 0", as: TypedID) { raise "empty row" } }
  mapping_failure { db.scalar("SELECT toUInt64(7) WHERE 0", as: UInt64) }
  mapping_failure { db.scalar("SELECT number FROM numbers(2) SETTINGS max_block_size=1, max_threads=1", as: UInt64) }
  mapping_failure { db.scalar("SELECT 1, 2", as: UInt8) }
  mapping_failure { db.scalar(single, as: Float64) }
  failure = ProbeConsumerError.new("third row")
  failed = db.start("SELECT number AS id FROM numbers(5) SETTINGS max_block_size=5, max_threads=1", as: TypedID) do |hit|
    raise failure if hit.id == 2
  end.await
  check(failed.error == failure && failed.delivered_rows == 2 && failed.delivered_bytes == 16, "partial row delivery lost")
  one_value(db, false)
end

def metadata(db : CrystalClick::Client) : Nil
  empty = db.query("SELECT toUInt8(7) AS x WHERE 0") { raise "delivered an empty block" }
  check(empty.schema.not_nil![0].name == "x", "empty result lost its schema")
  check(empty.succeeded? && empty.delivered_rows == 0, "empty result did not finish cleanly")

  rows = [] of UInt8
  result = db.query("SELECT toUInt8(number) AS x FROM numbers(2) GROUP BY x WITH TOTALS " \
                    "ORDER BY x SETTINGS extremes=1, max_threads=1") do |batch|
    batch.row_count.times { |i| rows << batch[0][i].as(UInt8) }
  end
  check(rows == [0_u8, 1_u8], "control blocks leaked into result delivery")
  check(result.totals.not_nil!.row_count == 1, "wrong totals size")
  check(result.extremes.not_nil![0].values == Bytes[0, 1], "wrong extremes values")
  check(result.profile.not_nil!.rows == 2, "incorrect profile row count")

  begin
    db.query("SELECT toDate(7)") { raise "delivered an unsupported column" }
    raise "unsupported query succeeded"
  rescue ex : CrystalClick::QueryError
    check(ex.cause.is_a?(CrystalClick::UnsupportedFormatError), "wrong unsupported type error")
    check(ex.outcome.failed? && ex.outcome.delivered_rows == 0, "wrong unsupported type delivery")
  end
  one_value(db, false)
end

def early(db : CrystalClick::Client) : Nil
  count = 0
  db.query("SELECT toUInt8(number + sleepEachRow(0.01)) AS n FROM numbers(100) " \
           "SETTINGS max_threads=1, max_block_size=1") do |batch|
    next if batch.row_count == 0
    count += 1
    break
  end
  check(count == 1, "early break did not receive a row")
  one_value(db, false)
end

def late(db : CrystalClick::Client) : Nil
  count = 0_u64
  job = db.start("SELECT number AS n, throwIf(number >= 65536) AS boom FROM numbers(131072) " \
                 "SETTINGS max_block_size=1024, max_threads=1") do |batch|
    count += batch.row_count.to_u64
  end
  outcome = job.await
  check(0 < count <= 65_536, "late failure did not follow a valid prefix")
  check(outcome.delivered_rows == count, "late failure lost the partial delivery count")
  check(outcome.failed?, "late server exception was accepted")
  error = outcome.error
  check(error.is_a?(CrystalClick::ServerError), "late failure was not a server exception: #{error}")
  check(error.as(CrystalClick::ServerError).code == 395, "wrong throwIf exception code")
  one_value(db, false)
end

def consumer(db : CrystalClick::Client) : Nil
  failure = ProbeConsumerError.new("consumer probe")
  job = db.start("SELECT toUInt8(number) AS n FROM numbers(5) " \
                 "SETTINGS max_block_size=1, max_threads=1") do |batch|
    raise failure if batch.row_count > 0
  end
  outcome = job.await
  check(outcome.failed?, "consumer exception was accepted")
  check(outcome.error == failure, "consumer exception was not preserved")
  one_value(db, false)
end

def cancel(db : CrystalClick::Client, typed : Bool) : Nil
  source = "SELECT toUInt8(sum(number + sleepEachRow(0.04))) AS value FROM numbers("
  settings = ") SETTINGS max_threads=1, max_block_size=1, interactive_delay=100000"
  request = typed ? db.request(source + "{count:UInt64}" + settings, params: {count: 500_u64}) : source + "500" + settings
  job = db.start(request) do |_batch|
    raise "aggregate produced a result before cancellation"
  end
  deadline = Time.instant + 12.seconds
  snapshot = job.snapshot
  until snapshot.terminal? || Time.instant >= deadline
    if (snapshot.read_rows || 0_u64) > 0 && (attempt = snapshot.attempt?)
      check(snapshot.delivered_rows == 0, "progress followed result delivery")
      check(attempt.protocol_revision == (typed ? 54459 : 54429), "unexpected cancel revision")
      puts "PROGRESS #{attempt.query_id}"
      STDOUT.flush
      check(STDIN.gets.try(&.strip) == "cancel", "missing cancellation control")
      job.cancel
      job.cancel
      outcome = job.await
      check(outcome.same?(job.await), "repeated await returned a different outcome")
      check(outcome.stopped?, "cancel did not stop the query: #{outcome.error}")
      check(outcome.cancel_sent?, "cancel packet was not sent")
      check(outcome.boundary.end_of_stream? || outcome.boundary.server_exception?,
        "cancel did not reach a known server boundary: #{outcome.boundary}")
      check(outcome.delivered_rows == 0, "cancelled aggregate delivered rows")
      one_value(db, false)
      puts "BOUNDARY #{outcome.boundary}"
      return
    end
    snapshot = job.next_snapshot(after: snapshot.sequence, wait: 1.second)
  end
  job.cancel
  job.await
  raise "no progress before aggregate result"
end

def tls_rejection(db : CrystalClick::Client) : Nil
  job = db.start("SELECT toUInt8(42) AS value") { |_batch| raise "unverified TLS delivered data" }
  outcome = job.await
  check(outcome.failed?, "invalid TLS connection was accepted")
  error = outcome.error
  check(error.is_a?(CrystalClick::TLSError), "TLS rejection was not a TLS error: #{error}")
  check(!error.as(CrystalClick::TLSError).cause.nil?, "TLS rejection lost its cause")
  # Check the cause chain for a certificate verification diagnostic.
  cause = error
  rejected = false
  5.times do
    break unless cause
    message = cause.message.to_s.downcase
    rejected ||= message.includes?("certificate") || message.includes?("hostname") || message.includes?("verify")
    cause = cause.cause
  end
  check(rejected, "failure did not identify certificate verification: #{error}")
end

tcp = ARGV[0].to_i
tls = ARGV[1].to_i
ca = ARGV[2]
mode = ARGV[3]
secure = mode.starts_with?("tls") || mode.ends_with?("-tls")
host = secure && mode != "tls-hostname" ? "localhost" : "127.0.0.1"
trust = secure && mode != "tls-untrusted" ? ca : nil
limits = mode == "expanded" ? CrystalClick::Native::Limits.new(max_block_bytes: 4096_i64, max_expanded_bytes: 1100_i64) : CrystalClick::Native::Limits.new
db = CrystalClick::Client.new(limits: limits, host: host, port: secure ? tls : tcp, tls: secure, ca_file: trust,
  user: mode == "tls-auth" ? "missing_test_user" : "default",
  connect_timeout: 3.seconds, io_timeout: 5.seconds, query_timeout: 30.seconds, cleanup_timeout: 2.seconds)
held = nil
begin
  case mode
  when "expanded"
    expanded_limit(db)
  when "smoke", "tls"
    smoke(db)
    held = retained_views(db)
  when "typed", "tls-typed"
    typed(db)
  when "metadata"
    metadata(db)
  when "tls-auth"
    outcome = db.start("SELECT 1") { raise "unauthenticated delivery" }.await
    check(outcome.failed? && outcome.not_sent? && !outcome.attempt?, "query sent after rejected Hello")
    check(outcome.error.is_a?(CrystalClick::ServerError), "missing server handshake exception")
  when "tls-untrusted", "tls-hostname"
    tls_rejection(db)
  when "early"
    early(db)
  when "late"
    late(db)
  when "consumer"
    consumer(db)
  when "cancel", "cancel-tls", "cancel-typed", "cancel-typed-tls"
    cancel(db, mode.includes?("typed"))
  else
    raise "unknown probe mode"
  end
ensure
  db.close
end
if views = held
  expected = ["ab", "", "x" * 65_535, "y" * 65_536, "ab", "b", "ab"].map(&.to_slice)
  expected.unshift(Bytes[13, 0, 0, 0, 0, 0, 0, 0])
  expected << Bytes[255, 255, 0, 0, 0, 0, 0, 0]
  expected << "value".to_slice << "ve".to_slice
  # Use a different client after shutdown. Exceed every idle cache.
  CrystalClick::Client.open(host: host, port: secure ? tls : tcp, tls: secure, ca_file: trust) do |other|
    sql = "SELECT number + 100 AS id, number + 200 AS score, " \
          "CAST(if(number % 2 = 0, 'xxxx', 'zzzz') AS String) AS tag FROM numbers(196608) " \
          "SETTINGS max_threads=1, max_block_size="
    {8192, 65536, 8192, 65536}.each do |block_size|
      GC.collect
      count = 0
      other.query_columns(sql + block_size.to_s) do |batch|
        check(batch[0][0] == count + 100 && batch[2].string_view(0) == "xxxx".to_slice, "pressure data changed")
        count += batch.row_count
      end
      check(count == 196_608, "incomplete pressure query")
      check(views.all?(&.read_only?) && views == expected, "retained TCP/TLS views changed")
    end
  end
end
puts "PASS #{mode}"
STDOUT.flush
