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
    db.query("SELECT toUInt64(7)") { raise "delivered an unsupported column" }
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
  job = db.start("SELECT toUInt8(number) AS n, throwIf(number = 3) AS boom FROM numbers(6) " \
                 "SETTINGS max_block_size=1, max_threads=1") do |batch|
    count += batch.row_count.to_u64
  end
  outcome = job.await
  check(count > 0, "late failure did not follow delivered rows")
  check(outcome.delivered_rows == count, "late failure lost the partial delivery count")
  check(outcome.failed?, "late server exception was accepted")
  error = outcome.error
  check(error.is_a?(CrystalClick::ServerError), "late failure was not a server exception: #{error}")
  check(error.as(CrystalClick::ServerError).code > 0, "late server exception lost its code")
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

def cancel(db : CrystalClick::Client) : Nil
  job = db.start("SELECT toUInt8(sum(number + sleepEachRow(0.04))) AS value FROM numbers(500) " \
                 "SETTINGS max_threads=1, max_block_size=1, interactive_delay=100000") do |_batch|
    raise "aggregate produced a result before cancellation"
  end
  deadline = Time.instant + 12.seconds
  snapshot = job.snapshot
  until snapshot.terminal? || Time.instant >= deadline
    if (snapshot.read_rows || 0_u64) > 0 && (attempt = snapshot.attempt?)
      check(snapshot.delivered_rows == 0, "progress followed result delivery")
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
secure = mode.starts_with?("tls") || mode == "cancel-tls"
host = secure && mode != "tls-hostname" ? "localhost" : "127.0.0.1"
trust = secure && mode != "tls-untrusted" ? ca : nil
db = CrystalClick::Client.new(host: host, port: secure ? tls : tcp, tls: secure, ca_file: trust,
  user: mode == "tls-auth" ? "missing_test_user" : "default",
  connect_timeout: 3.seconds, io_timeout: 5.seconds, query_timeout: 30.seconds, cleanup_timeout: 2.seconds)
begin
  case mode
  when "smoke", "tls"
    smoke(db)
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
  when "cancel", "cancel-tls"
    cancel(db)
  else
    raise "unknown probe mode"
  end
ensure
  db.close
end
puts "PASS #{mode}"
STDOUT.flush
